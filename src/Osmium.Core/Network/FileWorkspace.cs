using System.Collections.Concurrent;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;

namespace Osmium.Core.Network;

public sealed record WorkspaceEntry(string Name, bool Directory, long Size, long Modified);
public sealed record WorkspaceFolder(string Path, IReadOnlyList<WorkspaceEntry> Entries, int? Next,
    bool CanUpload, bool CanDownload);

public sealed class FileWorkspaceException(string code) : IOException(code)
{
    public string Code { get; } = code;
}

// Per authenticated remote-control session. Only the controller creates job IDs.
public sealed class FileWorkspace : IDisposable
{
    public const int MaxParallelFiles = 8;
    private const int PageSize = 24;
    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web)
    {
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping
    };

    private sealed record Message(uint Id, string Op, string? Path = null, long Size = 0,
        int Offset = 0, string? Error = null, WorkspaceEntry[]? Entries = null,
        int? Next = null, bool CanUpload = false, bool CanDownload = false);

    private sealed class Grant(string destination, long size, CancellationToken token)
    {
        public readonly string Destination = destination;
        public readonly long Size = size;
        public readonly CancellationToken Token = token;
        public readonly long Created = Environment.TickCount64;
        public readonly TaskCompletionSource<string?> Finished = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public Action<long>? Progress;
        public bool Opened;
    }

    private readonly AuxTransferChannel _channel;
    private readonly string? _sharedRoot;
    private readonly Func<bool> _direct;
    private readonly Func<bool> _canReceive;
    private readonly Func<bool> _canSend;
    private readonly bool _allowFullDiskBrowse;
    private readonly bool _allowRelay;
    private readonly bool _isServiceHostMode;
    private readonly CancellationTokenSource _lifetime = new();
    private readonly CancellationToken _closed;
    private readonly ConcurrentDictionary<uint, TaskCompletionSource<Message>> _requests = new();
    private readonly ConcurrentDictionary<uint, Grant> _grants = new();
    private readonly ConcurrentDictionary<uint, CancellationTokenSource> _hostJobs = new();
    private readonly SemaphoreSlim _hostSlots = new(MaxParallelFiles, MaxParallelFiles);
    private readonly object _destinationLock = new();
    private int _nextId;

    public FileWorkspace(AuxTransferChannel channel, Func<bool> direct, Func<bool> canReceive,
        Func<bool> canSend) : this(channel, null, direct, canReceive, canSend)
    {
    }

    private FileWorkspace(
        AuxTransferChannel channel,
        string? sharedRoot,
        Func<bool> direct,
        Func<bool> canReceive,
        Func<bool> canSend,
        bool allowFullDiskBrowse = false,
        bool allowRelay = true,
        bool isServiceHostMode = false)
    {
        _channel = channel;
        _sharedRoot = sharedRoot;
        _direct = direct;
        _canReceive = canReceive;
        _canSend = canSend;
        _allowFullDiskBrowse = allowFullDiskBrowse;
        _allowRelay = allowRelay;
        _isServiceHostMode = isServiceHostMode;
        _closed = _lifetime.Token;
        channel.WorkspaceControlReceived = HandleMessage;
        channel.OpenWorkspaceFile = OpenFile;
    }

    internal static FileWorkspace ForHost(
        AuxTransferChannel channel,
        string root,
        Func<bool> direct,
        Func<bool> canReceive,
        Func<bool> canSend,
        bool allowFullDiskBrowse = false,
        bool allowRelay = true,
        bool isServiceHostMode = false) =>
        new(channel, root, direct, canReceive, canSend, allowFullDiskBrowse, allowRelay, isServiceHostMode);

    public async Task<WorkspaceFolder> ListRemoteAsync(string relative, int offset, CancellationToken cancellationToken)
    {
        var reply = await RequestAsync(new(NextId(), "list", relative, Offset: offset), cancellationToken)
            .ConfigureAwait(false);
        return new(reply.Path ?? "", reply.Entries ?? [], reply.Next, reply.CanUpload, reply.CanDownload);
    }

    public Task CreateRemoteFolderAsync(string relative, CancellationToken cancellationToken) =>
        RequestAsync(new(NextId(), "mkdir", relative), cancellationToken);

    public async Task<string> UploadAsync(string source, string target, long size, Action<long> progress,
        Action<string> destination, CancellationToken cancellationToken)
    {
        CheckAccess(_canSend);
        CheckSize(size);
        uint id = NextId();
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(_closed, cancellationToken);
        bool saved = false;
        try
        {
            var reply = await RequestAsync(new(id, "upload", target, size), linked.Token).ConfigureAwait(false);
            if (string.IsNullOrEmpty(reply.Path)) throw new FileWorkspaceException("target");
            destination(reply.Path);
            var stream = OpenSource(source, size);
            if (!await _channel.SendWorkspaceFileAsync(stream, size, id, progress, () => Ready(_canSend), linked.Token)
                .ConfigureAwait(false))
            {
                linked.Token.ThrowIfCancellationRequested();
                throw new FileWorkspaceException("transfer");
            }
            saved = true;
            progress(size);
            return reply.Path;
        }
        finally
        {
            if (!saved) await NotifyCancelAsync(id).ConfigureAwait(false);
        }
    }

    public async Task<string> DownloadAsync(string source, string destinationFolder, long size, Action<long> progress,
        Action<string> destination, CancellationToken cancellationToken)
    {
        CheckAccess(_canReceive);
        CheckSize(size);
        var parts = SplitRelative(source, allowEmpty: false);
        uint id = NextId();
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(_closed, cancellationToken);
        var grant = ReserveDestination(id, Path.Combine(destinationFolder, parts[^1]), size, linked.Token);
        grant.Progress = progress;
        bool saved = false;
        try
        {
            destination(grant.Destination);
            await RequestAsync(new(id, "download", source, size), linked.Token).ConfigureAwait(false);
            // The data lane times out independently once it starts. This also handles a peer
            // that acknowledged the request but never opened the data lane.
            while (true)
            {
                try
                {
                    var result = await grant.Finished.Task.WaitAsync(TimeSpan.FromSeconds(1), linked.Token)
                        .ConfigureAwait(false);
                    if (result == null) throw new FileWorkspaceException("transfer");
                    saved = true;
                    return result;
                }
                catch (TimeoutException)
                {
                    CheckAccess(_canReceive);
                    lock (grant)
                        if (!grant.Opened && Environment.TickCount64 - grant.Created > 20000)
                            throw new FileWorkspaceException("timeout");
                }
            }
        }
        finally
        {
            linked.Cancel();
            _grants.TryRemove(id, out _);
            if (!saved) await NotifyCancelAsync(id).ConfigureAwait(false);
        }
    }

    private uint NextId() => unchecked((uint)Interlocked.Increment(ref _nextId));

    private async Task<Message> RequestAsync(Message request, CancellationToken cancellationToken)
    {
        CheckAccess();
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(_closed, cancellationToken);
        deadline.CancelAfter(TimeSpan.FromSeconds(12));
        var received = new TaskCompletionSource<Message>(TaskCreationOptions.RunContinuationsAsynchronously);
        _requests[request.Id] = received;
        try
        {
            if (!await SendAsync(request, deadline.Token).ConfigureAwait(false) && !received.Task.IsCompleted)
            {
                deadline.Token.ThrowIfCancellationRequested();
                throw new FileWorkspaceException("unsupported");
            }
            var reply = await received.Task.WaitAsync(deadline.Token).ConfigureAwait(false);
            if (reply.Error is { } error) throw new FileWorkspaceException(error);
            return reply;
        }
        catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested && !_closed.IsCancellationRequested)
        {
            throw new FileWorkspaceException("timeout");
        }
        finally
        {
            _requests.TryRemove(request.Id, out _);
        }
    }

    private async Task NotifyCancelAsync(uint id)
    {
        if (!Ready()) return;
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(_closed);
        timeout.CancelAfter(TimeSpan.FromMilliseconds(500));
        await SendAsync(new(id, "cancel"), timeout.Token).ConfigureAwait(false);
    }

    private bool Ready(Func<bool>? permission = null) =>
        !_closed.IsCancellationRequested && _direct() && (permission?.Invoke() ?? true);

    private void CheckAccess(Func<bool>? permission = null)
    {
        _closed.ThrowIfCancellationRequested();
        if (!_direct()) throw new FileWorkspaceException("direct");
        if (permission?.Invoke() == false) throw new FileWorkspaceException("denied");
    }

    private static void CheckSize(long size)
    {
        if (size < 0) throw new FileWorkspaceException("size");
    }

    private Task<bool> SendAsync(Message message, CancellationToken cancellationToken) =>
        _channel.SendWorkspaceControlAsync(JsonSerializer.SerializeToUtf8Bytes(message, Json), cancellationToken);

    private void HandleMessage(byte[] bytes)
    {
        if (!Ready()) return;
        Message? message;
        try { message = JsonSerializer.Deserialize<Message>(bytes, Json); }
        catch (JsonException) { return; }
        if (message == null || message.Id == 0) return;
        if (_sharedRoot == null)
        {
            if (message.Op == "reply" && _requests.TryGetValue(message.Id, out var request))
                request.TrySetResult(message);
            return;
        }
        _ = ServeAsync(message);
    }

    private async Task ServeAsync(Message request)
    {
        if (request.Op == "cancel")
        {
            if (_hostJobs.TryGetValue(request.Id, out var job))
            {
                try { job.Cancel(); }
                catch (ObjectDisposedException) { }
            }
            _grants.TryRemove(request.Id, out _);
            return;
        }

        string relative = request.Path ?? "";
        Message reply = new(request.Id, "reply");
        Stream? stream = null;
        CancellationTokenSource? uploadOrDownload = null;
        bool added = false;
        bool slot = false;
        try
        {
            if (!Ready(_canSend) && !Ready(_canReceive)) throw new FileWorkspaceException("denied");
            EnsureDirectory(_sharedRoot!);
            switch (request.Op)
            {
                case "list":
                    var dir = ResolveRemote(relative);
                    WorkspaceEntry[] entries = ReadDirectory(dir);
                    if (request.Offset < 0 || request.Offset > entries.Length) throw new FileWorkspaceException("target");
                    var page = entries.Skip(request.Offset).Take(PageSize).ToArray();
                    reply = reply with { Path = dir, Entries = page,
                        Next = request.Offset + page.Length < entries.Length ? request.Offset + page.Length : null,
                        CanUpload = _canReceive(), CanDownload = _canSend() };
                    break;
                case "mkdir":
                    CheckAccess(_canReceive);
                    ResolveRemote(relative, createDirectories: true);
                    break;
                case "upload":
                case "download":
                    bool upload = request.Op == "upload";
                    CheckAccess(upload ? _canReceive : _canSend);
                    CheckSize(request.Size);
                    if (!(slot = _hostSlots.Wait(0))) throw new FileWorkspaceException("busy");
                    uploadOrDownload = CancellationTokenSource.CreateLinkedTokenSource(_closed);
                    if (!(added = _hostJobs.TryAdd(request.Id, uploadOrDownload)))
                        throw new FileWorkspaceException("busy");
                    string path = ResolveRemote(relative, file: true, createDirectories: upload);
                    if (upload)
                    {
                        var grant = ReserveDestination(request.Id, path, request.Size, uploadOrDownload.Token);
                        uploadOrDownload.CancelAfter(TimeSpan.FromSeconds(25));
                        if (await SendAsync(reply with { Path = grant.Destination }, _closed).ConfigureAwait(false))
                        {
                            await grant.Finished.Task.WaitAsync(uploadOrDownload.Token).ConfigureAwait(false);
                        }
                    }
                    else
                    {
                        stream = OpenSource(path, request.Size);
                        if (await SendAsync(reply with { Path = path }, _closed).ConfigureAwait(false))
                        {
                            var transferred = stream;
                            stream = null;
                            await _channel.SendWorkspaceFileAsync(transferred, request.Size, request.Id,
                                _ => { }, () => Ready(_canSend), uploadOrDownload.Token).ConfigureAwait(false);
                        }
                    }
                    return;
                default:
                    throw new FileWorkspaceException("unsupported");
            }
        }
        catch (FileWorkspaceException ex) { reply = reply with { Error = ex.Code }; }
        catch (OperationCanceledException) { return; }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException)
        {
            reply = reply with { Error = "target" };
        }
        finally
        {
            if (added)
            {
                _grants.TryRemove(request.Id, out _);
                _hostJobs.TryRemove(request.Id, out _);
            }
            uploadOrDownload?.Dispose();
            stream?.Dispose();
            if (slot) _hostSlots.Release();
        }
        if (Ready()) await SendAsync(reply, _closed).ConfigureAwait(false);
    }

    private WorkspaceFileSink? OpenFile(uint id, long size)
    {
        if (!Ready(_canReceive) || !_grants.TryGetValue(id, out var grant) || grant.Size != size) return null;
        lock (grant)
        {
            if (grant.Opened || grant.Token.IsCancellationRequested || Environment.TickCount64 - grant.Created > 25000)
                return null;
            grant.Opened = true;
        }
        try
        {
            if (_hostJobs.TryGetValue(id, out var job)) job.CancelAfter(Timeout.Infinite);
            if (_sharedRoot != null)
                ResolveRemote(Path.GetRelativePath(_sharedRoot, grant.Destination).Replace('\\', '/'), file: true);
            return new WorkspaceFileSink(grant.Destination, () => Ready(_canReceive) && !grant.Token.IsCancellationRequested,
                grant.Progress, grant.Finished, _sharedRoot == null ? null : () =>
                    ResolveRemote(Path.GetRelativePath(_sharedRoot, grant.Destination).Replace('\\', '/'), file: true));
        }
        catch
        {
            grant.Finished.TrySetResult(null);
            throw;
        }
    }

    private string ResolveRemote(string relative, bool file = false, bool createDirectories = false)
    {
        var parts = SplitRelative(relative, allowEmpty: !file);
        string path = _sharedRoot!;
        EnsureDirectory(path, create: false);
        for (int index = 0; index < parts.Length; index++)
        {
            path = Path.Combine(path, parts[index]);
            if (file && index == parts.Length - 1)
            {
                if (TryAttributes(path, out var attributes) &&
                    (attributes & (FileAttributes.ReparsePoint | FileAttributes.Device)) != 0)
                    throw new FileWorkspaceException("target");
            }
            else
            {
                EnsureDirectory(path, createDirectories);
            }
        }
        return path;
    }

    internal static WorkspaceEntry[] ReadDirectory(string path) =>
        new DirectoryInfo(path).EnumerateFileSystemInfos()
            .Where(item => IsPortableName(item.Name) &&
                (item.Attributes & (FileAttributes.ReparsePoint | FileAttributes.Device)) == 0)
            .Select(item => new WorkspaceEntry(item.Name, item is DirectoryInfo,
                item is FileInfo file ? file.Length : 0,
                new DateTimeOffset(item.LastWriteTimeUtc).ToUnixTimeMilliseconds()))
            .OrderByDescending(item => item.Directory).ThenBy(item => item.Name, StringComparer.Ordinal).ToArray();

    private static void EnsureDirectory(string path, bool create = true)
    {
        if (create && !TryAttributes(path, out _)) Directory.CreateDirectory(path);
        if (!TryAttributes(path, out var attributes) ||
            (attributes & (FileAttributes.Directory | FileAttributes.ReparsePoint)) != FileAttributes.Directory)
            throw new FileWorkspaceException("target");
    }

    private static bool TryAttributes(string path, out FileAttributes attributes)
    {
        try { attributes = File.GetAttributes(path); return true; }
        catch (FileNotFoundException) { attributes = 0; return false; }
        catch (DirectoryNotFoundException) { attributes = 0; return false; }
    }

    public static bool IsPortableName(string name)
    {
        if (name.Length == 0 || Encoding.UTF8.GetByteCount(name) > 255 || name is "." or ".." ||
            name.EndsWith('.') || name.EndsWith(' ') || name.StartsWith(".osmium-incoming-", StringComparison.OrdinalIgnoreCase) ||
            name.Any(c => c < 32 || "<>:\"/\\|?*".Contains(c))) return false;
        string first = name.Split('.')[0].TrimEnd().ToUpperInvariant();
        return first is not ("CON" or "PRN" or "AUX" or "NUL" or "CONIN$" or "CONOUT$") &&
            !(first.Length == 4 && (first.StartsWith("COM") || first.StartsWith("LPT")) &&
              "123456789¹²³".Contains(first[3]));
    }

    private static string[] SplitRelative(string path, bool allowEmpty)
    {
        if (path.Length == 0 && allowEmpty) return [];
        var parts = path.Split('/');
        if (Encoding.UTF8.GetByteCount(path) > 2048 || parts.Any(part => !IsPortableName(part)))
            throw new FileWorkspaceException("target");
        return parts;
    }

    private Grant ReserveDestination(uint id, string path, long size, CancellationToken token)
    {
        lock (_destinationLock)
        {
            if (TryAttributes(path, out _) || _grants.Values.Any(grant =>
                string.Equals(grant.Destination, path, StringComparison.OrdinalIgnoreCase)))
            {
                string directory = Path.GetDirectoryName(path)!;
                string ext = new(Path.GetExtension(path).EnumerateRunes().Take(24).SelectMany(r => r.ToString()).ToArray());
                string stem = new(Path.GetFileNameWithoutExtension(path).EnumerateRunes().Take(24)
                    .SelectMany(r => r.ToString()).ToArray());
                path = Path.Combine(directory, $"{stem} ({Guid.NewGuid():N}){ext}");
            }
            var grant = new Grant(path, size, token);
            if (!_grants.TryAdd(id, grant)) throw new FileWorkspaceException("busy");
            return grant;
        }
    }

    private static FileStream OpenSource(string path, long size)
    {
        var attributes = File.GetAttributes(path);
        if ((attributes & (FileAttributes.Directory | FileAttributes.ReparsePoint | FileAttributes.Device)) != 0)
            throw new FileWorkspaceException("source");
        var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 128 * 1024,
            FileOptions.SequentialScan);
        if (stream.Length == size) return stream;
        stream.Dispose();
        throw new FileWorkspaceException("changed");
    }

    public void Dispose()
    {
        _lifetime.Cancel();
        _channel.WorkspaceControlReceived = null;
        _channel.OpenWorkspaceFile = null;
    }
}

internal sealed class WorkspaceFileSink : IDisposable
{
    private readonly string _destination;
    private readonly string _temporaryPath;
    private readonly FileStream _output;
    private readonly Func<bool> _canWrite;
    private readonly Action<long>? _progress;
    private readonly TaskCompletionSource<string?> _finished;
    private readonly Action? _verifyDestination;
    private bool _committed;

    public WorkspaceFileSink(string destination, Func<bool> canWrite, Action<long>? progress,
        TaskCompletionSource<string?> finished, Action? verifyDestination)
    {
        _destination = destination;
        _canWrite = canWrite;
        _progress = progress;
        _finished = finished;
        _verifyDestination = verifyDestination;
        _temporaryPath = Path.Combine(Path.GetDirectoryName(destination)!, $".osmium-incoming-{Guid.NewGuid():N}");
        _output = new FileStream(_temporaryPath, FileMode.CreateNew, FileAccess.Write, FileShare.None, 128 * 1024);
    }

    public bool CanWrite => _canWrite();

    public void Write(byte[] bytes)
    {
        if (!CanWrite) throw new FileWorkspaceException("denied");
        _output.Write(bytes);
        _progress?.Invoke(_output.Position);
    }

    public void Commit()
    {
        if (!CanWrite) throw new FileWorkspaceException("denied");
        _output.Dispose();
        _verifyDestination?.Invoke();
        File.Move(_temporaryPath, _destination);
        _committed = true;
        _finished.TrySetResult(_destination);
    }

    public void Dispose()
    {
        try { _output.Dispose(); }
        catch (IOException) { }
        if (_committed) return;
        try { File.Delete(_temporaryPath); }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
        _finished.TrySetResult(null);
    }
}
