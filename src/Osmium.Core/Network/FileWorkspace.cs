using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;

namespace Osmium.Core.Network;

public sealed record WorkspaceEntry(string Name, bool Directory, long Size, long Modified);

public sealed record WorkspaceRoot(
    string Id,
    string Label,
    string Path,
    string Kind,
    long FreeBytes = 0,
    long TotalBytes = 0);

public sealed record WorkspaceFolder(
    string Path,
    IReadOnlyList<WorkspaceEntry> Entries,
    int? Next,
    bool CanUpload,
    bool CanDownload,
    bool FullDiskBrowse = false);

public enum FileConflictPolicy
{
    Rename,
    Overwrite,
    Skip
}

public sealed class FileWorkspaceException(string code) : IOException(code)
{
    public string Code { get; } = code;
}

// Per authenticated session (video OR headless Aux-Only).
// Pure transfer tool: supports roots, read-only list, mkdir, upload, download, and resumable cancel.
// Explicitly NO remote delete, rename, or move operations.
public sealed class FileWorkspace : IDisposable
{
    public const int MaxParallelFiles = 8;
    internal const int MaxListEntriesPerPage = 40;
    internal const int MaxListPacketBytes = 14000;
    internal const long DirCacheTtlMs = 5000;
    internal const string PartFilePrefix = ".osmium-incoming-";
    internal const string PartFileSuffix = ".part";

    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web)
    {
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping
    };

    private sealed record Message(
        uint Id,
        string Op,
        string? Path = null,
        long Size = 0,
        int Offset = 0,
        string? Error = null,
        WorkspaceEntry[]? Entries = null,
        int? Next = null,
        bool CanUpload = false,
        bool CanDownload = false,
        long ByteOffset = 0,
        long MtimeMs = 0,
        string? Conflict = null,
        bool KeepPart = true,
        WorkspaceRoot[]? Roots = null,
        long ResumedOffset = 0,
        bool Skipped = false,
        bool FullDiskBrowse = false);

    private sealed class Grant(
        string destination,
        long wireTotalBytes,
        long resumeOffset,
        string partPath,
        bool overwriteDestination,
        CancellationToken token)
    {
        public readonly string Destination = destination;
        public readonly long WireTotalBytes = wireTotalBytes;
        public readonly long ResumeOffset = resumeOffset;
        public readonly string PartPath = partPath;
        public readonly bool OverwriteDestination = overwriteDestination;
        public readonly CancellationToken Token = token;
        public readonly long Created = Environment.TickCount64;
        public readonly TaskCompletionSource<string?> Finished = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public Action<long>? Progress;
        public bool Opened;
        public volatile bool KeepPartOnCancel = true;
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
    private readonly ConcurrentDictionary<string, (long CachedAtMs, WorkspaceEntry[] Entries)> _dirCache =
        new(StringComparer.OrdinalIgnoreCase);
    private readonly SemaphoreSlim _hostSlots = new(MaxParallelFiles, MaxParallelFiles);
    private readonly object _destinationLock = new();
    private int _nextId;

    public bool IsRelay => !_direct();
    public int EffectiveMaxParallelFiles => IsRelay ? 1 : MaxParallelFiles;

    public FileWorkspace(
        AuxTransferChannel channel,
        Func<bool> direct,
        Func<bool> canReceive,
        Func<bool> canSend,
        bool allowRelay = true)
        : this(channel, null, direct, canReceive, canSend, allowFullDiskBrowse: false, allowRelay: allowRelay,
            isServiceHostMode: false)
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

        if (!string.IsNullOrWhiteSpace(_sharedRoot))
        {
            _ = Task.Run(() => CleanupOrphanPartFiles(_sharedRoot, TimeSpan.FromDays(7)));
        }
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

    public async Task<IReadOnlyList<WorkspaceRoot>> ListRootsAsync(CancellationToken cancellationToken)
    {
        var reply = await RequestAsync(new(NextId(), "roots"), cancellationToken).ConfigureAwait(false);
        return reply.Roots ?? [];
    }

    public async Task<WorkspaceFolder> ListRemoteAsync(string relative, int offset, CancellationToken cancellationToken)
    {
        var reply = await RequestAsync(new(NextId(), "list", relative, Offset: offset), cancellationToken)
            .ConfigureAwait(false);
        return new(
            reply.Path ?? "",
            reply.Entries ?? [],
            reply.Next,
            reply.CanUpload,
            reply.CanDownload,
            reply.FullDiskBrowse);
    }

    public Task CreateRemoteFolderAsync(string relative, CancellationToken cancellationToken) =>
        RequestAsync(new(NextId(), "mkdir", relative), cancellationToken);

    public Task<string> UploadAsync(
        string source,
        string target,
        long size,
        Action<long> progress,
        Action<string> destination,
        CancellationToken cancellationToken) =>
        UploadAsync(source, target, size, FileConflictPolicy.Rename, progress, destination, cancellationToken);

    public async Task<string> UploadAsync(
        string source,
        string target,
        long size,
        FileConflictPolicy conflictPolicy,
        Action<long> progress,
        Action<string> destination,
        CancellationToken cancellationToken)
    {
        CheckAccess(_canSend);
        CheckSize(size);
        long mtimeMs = new DateTimeOffset(File.GetLastWriteTimeUtc(source)).ToUnixTimeMilliseconds();
        uint id = NextId();
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(_closed, cancellationToken);
        bool saved = false;
        bool explicitCancel = false;
        try
        {
            var reply = await RequestAsync(
                new(id, "upload", target, size, MtimeMs: mtimeMs, Conflict: ConflictToWire(conflictPolicy)),
                linked.Token).ConfigureAwait(false);
            if (string.IsNullOrEmpty(reply.Path)) throw new FileWorkspaceException("target");
            destination(reply.Path);

            if (reply.Skipped)
            {
                saved = true;
                progress(size);
                return reply.Path;
            }

            long resumeOffset = Math.Clamp(reply.ResumedOffset, 0, size);
            long remainingBytes = size - resumeOffset;
            if (resumeOffset > 0) progress(resumeOffset);

            var stream = OpenSource(source, size, resumeOffset);
            if (!await _channel.SendWorkspaceFileAsync(
                    stream,
                    remainingBytes,
                    id,
                    sent => progress(resumeOffset + sent),
                    () => Ready(_canSend),
                    linked.Token).ConfigureAwait(false))
            {
                explicitCancel = cancellationToken.IsCancellationRequested;
                linked.Token.ThrowIfCancellationRequested();
                throw new FileWorkspaceException("transfer");
            }

            saved = true;
            progress(size);
            return reply.Path;
        }
        finally
        {
            if (!saved) await NotifyCancelAsync(id, keepPart: !explicitCancel).ConfigureAwait(false);
        }
    }

    public Task<string> DownloadAsync(
        string source,
        string destinationFolder,
        long size,
        Action<long> progress,
        Action<string> destination,
        CancellationToken cancellationToken) =>
        DownloadAsync(source, destinationFolder, size, 0, FileConflictPolicy.Rename, progress, destination,
            cancellationToken);

    public async Task<string> DownloadAsync(
        string source,
        string destinationFolder,
        long size,
        long mtimeMs,
        FileConflictPolicy conflictPolicy,
        Action<long> progress,
        Action<string> destination,
        CancellationToken cancellationToken)
    {
        CheckAccess(_canReceive);
        CheckSize(size);
        string fileName = ExtractFileName(source);
        Directory.CreateDirectory(destinationFolder);
        string rawDest = Path.Combine(destinationFolder, fileName);

        if (conflictPolicy == FileConflictPolicy.Skip && File.Exists(rawDest))
        {
            destination(rawDest);
            progress(size);
            return rawDest;
        }

        uint id = NextId();
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(_closed, cancellationToken);
        var (grant, resumedOffset) = ReserveDestination(
            id, rawDest, size, mtimeMs, conflictPolicy, linked.Token);
        grant.Progress = received => progress(resumedOffset + received);
        bool saved = false;
        bool explicitCancel = false;
        try
        {
            destination(grant.Destination);
            if (resumedOffset > 0) progress(resumedOffset);
            await RequestAsync(
                new(id, "download", source, size, ByteOffset: resumedOffset, MtimeMs: mtimeMs),
                linked.Token).ConfigureAwait(false);

            while (true)
            {
                try
                {
                    var result = await grant.Finished.Task.WaitAsync(TimeSpan.FromSeconds(1), linked.Token)
                        .ConfigureAwait(false);
                    if (result == null) throw new FileWorkspaceException("transfer");
                    saved = true;
                    progress(size);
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
        catch (OperationCanceledException)
        {
            explicitCancel = cancellationToken.IsCancellationRequested;
            grant.KeepPartOnCancel = !explicitCancel;
            throw;
        }
        finally
        {
            linked.Cancel();
            _grants.TryRemove(id, out _);
            if (!saved) await NotifyCancelAsync(id, keepPart: !explicitCancel).ConfigureAwait(false);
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

    private async Task NotifyCancelAsync(uint id, bool keepPart = true)
    {
        if (!Ready()) return;
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(_closed);
        timeout.CancelAfter(TimeSpan.FromMilliseconds(500));
        await SendAsync(new(id, "cancel", KeepPart: keepPart), timeout.Token).ConfigureAwait(false);
    }

    private bool Ready(Func<bool>? permission = null) =>
        !_closed.IsCancellationRequested && (_allowRelay || _direct()) && (permission?.Invoke() ?? true);

    private void CheckAccess(Func<bool>? permission = null)
    {
        _closed.ThrowIfCancellationRequested();
        if (!_allowRelay && !_direct()) throw new FileWorkspaceException("direct");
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
            if (_grants.TryRemove(request.Id, out var cancelledGrant))
            {
                cancelledGrant.KeepPartOnCancel = request.KeepPart;
                if (!request.KeepPart)
                {
                    TryDeleteFile(cancelledGrant.PartPath);
                }
            }
            if (_hostJobs.TryGetValue(request.Id, out var job))
            {
                try { job.Cancel(); }
                catch (ObjectDisposedException) { }
            }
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
                case "roots":
                    reply = reply with
                    {
                        Roots = BuildHostRoots(),
                        CanUpload = _canReceive(),
                        CanDownload = _canSend(),
                        FullDiskBrowse = _allowFullDiskBrowse
                    };
                    break;
                case "list":
                    string dir = ResolveRemote(relative);
                    WorkspaceEntry[] entries = GetCachedDirectoryEntries(dir);
                    if (request.Offset < 0 || request.Offset > entries.Length)
                        throw new FileWorkspaceException("target");
                    var (page, nextOffset) = BuildByteBudgetedPage(
                        request.Id, dir, entries, request.Offset, _canReceive(), _canSend(), _allowFullDiskBrowse);
                    reply = reply with
                    {
                        Path = NormalizeWirePath(dir),
                        Entries = page,
                        Next = nextOffset,
                        CanUpload = _canReceive(),
                        CanDownload = _canSend(),
                        FullDiskBrowse = _allowFullDiskBrowse
                    };
                    break;
                case "mkdir":
                    CheckAccess(_canReceive);
                    string createdDir = ResolveRemote(relative, createDirectories: true);
                    InvalidateDirCache(Path.GetDirectoryName(createdDir));
                    InvalidateDirCache(createdDir);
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
                        var policy = ParseConflict(request.Conflict);
                        if (policy == FileConflictPolicy.Skip && File.Exists(path))
                        {
                            await SendAsync(reply with { Path = NormalizeWirePath(path), Skipped = true }, _closed)
                                .ConfigureAwait(false);
                            return;
                        }

                        var (grant, resumedOffset) = ReserveDestination(
                            request.Id, path, request.Size, request.MtimeMs, policy, uploadOrDownload.Token);
                        uploadOrDownload.CancelAfter(TimeSpan.FromSeconds(25));
                        if (await SendAsync(
                                reply with
                                {
                                    Path = NormalizeWirePath(grant.Destination),
                                    ResumedOffset = resumedOffset
                                },
                                _closed).ConfigureAwait(false))
                        {
                            await grant.Finished.Task.WaitAsync(uploadOrDownload.Token).ConfigureAwait(false);
                            InvalidateDirCache(Path.GetDirectoryName(grant.Destination));
                        }
                    }
                    else
                    {
                        long byteOffset = Math.Clamp(request.ByteOffset, 0, request.Size);
                        long remaining = request.Size - byteOffset;
                        stream = OpenSource(path, request.Size, byteOffset);
                        if (await SendAsync(
                                reply with
                                {
                                    Path = NormalizeWirePath(path),
                                    ResumedOffset = byteOffset
                                },
                                _closed).ConfigureAwait(false))
                        {
                            var transferred = stream;
                            stream = null;
                            await _channel.SendWorkspaceFileAsync(transferred, remaining, request.Id,
                                _ => { }, () => Ready(_canSend), uploadOrDownload.Token).ConfigureAwait(false);
                        }
                    }
                    return;
                default:
                    // Explicitly reject any unknown / destructive op (delete, rename, move).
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

    internal WorkspaceRoot[] BuildHostRoots()
    {
        var roots = new List<WorkspaceRoot>();
        string shared = NormalizeWirePath(_sharedRoot!);
        roots.Add(new WorkspaceRoot("download", "Download", shared, "download"));

        if (!_allowFullDiskBrowse)
        {
            return roots.ToArray();
        }

        if (!_isServiceHostMode)
        {
            TryAddSpecialFolder(roots, "desktop", "Desktop", Environment.SpecialFolder.DesktopDirectory);
            TryAddSpecialFolder(roots, "documents", "Documents", Environment.SpecialFolder.MyDocuments);
        }

        try
        {
            foreach (var drive in DriveInfo.GetDrives())
            {
                try
                {
                    if (!drive.IsReady) continue;
                    string rootPath = NormalizeWirePath(drive.RootDirectory.FullName);
                    string label = string.IsNullOrWhiteSpace(drive.VolumeLabel)
                        ? rootPath.TrimEnd('/')
                        : $"{drive.VolumeLabel} ({rootPath.TrimEnd('/')})";
                    roots.Add(new WorkspaceRoot(
                        Id: $"drive-{rootPath.TrimEnd('/').ToLowerInvariant()}",
                        Label: label,
                        Path: rootPath,
                        Kind: drive.DriveType == DriveType.Removable ? "removable" : "drive",
                        FreeBytes: drive.AvailableFreeSpace,
                        TotalBytes: drive.TotalSize));
                }
                catch
                {
                }
            }
        }
        catch
        {
        }

        return roots.ToArray();
    }

    private static void TryAddSpecialFolder(
        List<WorkspaceRoot> roots,
        string id,
        string label,
        Environment.SpecialFolder folder)
    {
        try
        {
            string p = Environment.GetFolderPath(folder);
            if (!string.IsNullOrWhiteSpace(p) && Directory.Exists(p))
            {
                roots.Add(new WorkspaceRoot(id, label, NormalizeWirePath(p), id));
            }
        }
        catch
        {
        }
    }

    internal static (WorkspaceEntry[] Page, int? NextOffset) BuildByteBudgetedPage(
        uint id,
        string dirPath,
        WorkspaceEntry[] allEntries,
        int offset,
        bool canUpload,
        bool canDownload,
        bool fullDiskBrowse)
    {
        if (offset >= allEntries.Length)
        {
            return ([], null);
        }

        int maxCount = Math.Min(MaxListEntriesPerPage, allEntries.Length - offset);
        var selected = new List<WorkspaceEntry>(maxCount);
        string wirePath = NormalizeWirePath(dirPath);

        for (int i = 0; i < maxCount; i++)
        {
            selected.Add(allEntries[offset + i]);
            var probe = new Message(
                id,
                "reply",
                Path: wirePath,
                Entries: selected.ToArray(),
                Next: offset + selected.Count < allEntries.Length ? offset + selected.Count : null,
                CanUpload: canUpload,
                CanDownload: canDownload,
                FullDiskBrowse: fullDiskBrowse);
            int byteLen = JsonSerializer.SerializeToUtf8Bytes(probe, Json).Length;
            if (byteLen > MaxListPacketBytes && selected.Count > 1)
            {
                selected.RemoveAt(selected.Count - 1);
                break;
            }
        }

        int? next = offset + selected.Count < allEntries.Length ? offset + selected.Count : null;
        return (selected.ToArray(), next);
    }

    private WorkspaceEntry[] GetCachedDirectoryEntries(string dir)
    {
        long now = Environment.TickCount64;
        if (_dirCache.TryGetValue(dir, out var cached) && now - cached.CachedAtMs <= DirCacheTtlMs)
        {
            return cached.Entries;
        }

        var entries = ReadDirectory(dir);
        _dirCache[dir] = (now, entries);
        return entries;
    }

    private void InvalidateDirCache(string? dir)
    {
        if (!string.IsNullOrWhiteSpace(dir))
        {
            _dirCache.TryRemove(dir, out _);
        }
    }

    private WorkspaceFileSink? OpenFile(uint id, long wireTotalBytes)
    {
        if (!Ready(_canReceive) || !_grants.TryGetValue(id, out var grant) || grant.WireTotalBytes != wireTotalBytes)
            return null;
        lock (grant)
        {
            if (grant.Opened || grant.Token.IsCancellationRequested || Environment.TickCount64 - grant.Created > 25000)
                return null;
            grant.Opened = true;
        }
        try
        {
            if (_hostJobs.TryGetValue(id, out var job)) job.CancelAfter(Timeout.Infinite);
            if (_sharedRoot != null && !_allowFullDiskBrowse)
            {
                ResolveRemote(Path.GetRelativePath(_sharedRoot, grant.Destination).Replace('\\', '/'), file: true);
            }

            return new WorkspaceFileSink(
                grant.Destination,
                grant.PartPath,
                grant.ResumeOffset,
                grant.OverwriteDestination,
                () => Ready(_canReceive) && !grant.Token.IsCancellationRequested,
                () => grant.KeepPartOnCancel,
                grant.Progress,
                grant.Finished,
                _sharedRoot == null || _allowFullDiskBrowse
                    ? null
                    : () => ResolveRemote(Path.GetRelativePath(_sharedRoot, grant.Destination).Replace('\\', '/'),
                        file: true));
        }
        catch
        {
            grant.Finished.TrySetResult(null);
            throw;
        }
    }

    internal string ResolveRemote(string relative, bool file = false, bool createDirectories = false)
    {
        string normalized = (relative ?? string.Empty).Replace('\\', '/').Trim();
        if (TrySplitFullDiskPath(normalized, out string driveRoot, out string[] absParts))
        {
            if (!_allowFullDiskBrowse)
            {
                throw new FileWorkspaceException("denied");
            }

            if (file && absParts.Length == 0)
            {
                throw new FileWorkspaceException("target");
            }

            string path = driveRoot;
            EnsureDirectory(path, create: false);
            for (int index = 0; index < absParts.Length; index++)
            {
                path = Path.Combine(path, absParts[index]);
                if (file && index == absParts.Length - 1)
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

        if (normalized.StartsWith('/') || normalized.Contains(':'))
        {
            throw new FileWorkspaceException(_allowFullDiskBrowse ? "target" : "denied");
        }

        var parts = SplitRelative(normalized, allowEmpty: !file);
        string sandboxPath = _sharedRoot!;
        EnsureDirectory(sandboxPath, create: false);
        for (int index = 0; index < parts.Length; index++)
        {
            sandboxPath = Path.Combine(sandboxPath, parts[index]);
            if (file && index == parts.Length - 1)
            {
                if (TryAttributes(sandboxPath, out var attributes) &&
                    (attributes & (FileAttributes.ReparsePoint | FileAttributes.Device)) != 0)
                    throw new FileWorkspaceException("target");
            }
            else
            {
                EnsureDirectory(sandboxPath, createDirectories);
            }
        }
        return sandboxPath;
    }

    internal static bool TrySplitFullDiskPath(string normalized, out string root, out string[] segments)
    {
        root = string.Empty;
        segments = [];
        if (string.IsNullOrEmpty(normalized)) return false;

        // Windows drive form: "C:" or "C:/foo/bar"
        if (normalized.Length >= 2 &&
            char.IsAsciiLetter(normalized[0]) &&
            normalized[1] == ':' &&
            (normalized.Length == 2 || normalized[2] == '/'))
        {
            char drive = char.ToUpperInvariant(normalized[0]);
            root = $"{drive}:{Path.DirectorySeparatorChar}";
            string rest = normalized.Length <= 3 ? string.Empty : normalized[3..].Trim('/');
            segments = SplitRelative(rest, allowEmpty: true);
            return true;
        }

        // POSIX absolute path (for Linux unit tests / cross-platform tooling)
        if (!OperatingSystem.IsWindows() && normalized.StartsWith('/'))
        {
            root = "/";
            string rest = normalized.Trim('/');
            segments = SplitRelative(rest, allowEmpty: true);
            return true;
        }

        return false;
    }

    private static string NormalizeWirePath(string path)
    {
        string p = path.Replace('\\', '/');
        if (p.Length == 2 && char.IsAsciiLetter(p[0]) && p[1] == ':')
        {
            return p + "/";
        }
        return p;
    }

    private static string ExtractFileName(string remotePath)
    {
        string normalized = (remotePath ?? string.Empty).Replace('\\', '/').TrimEnd('/');
        int slash = normalized.LastIndexOf('/');
        string name = slash >= 0 ? normalized[(slash + 1)..] : normalized;
        if (!IsPortableName(name)) throw new FileWorkspaceException("target");
        return name;
    }

    internal static WorkspaceEntry[] ReadDirectory(string path)
    {
        var list = new List<WorkspaceEntry>();
        try
        {
            foreach (var item in new DirectoryInfo(path).EnumerateFileSystemInfos())
            {
                try
                {
                    if (!IsPortableName(item.Name)) continue;
                    if ((item.Attributes & (FileAttributes.ReparsePoint | FileAttributes.Device)) != 0) continue;
                    list.Add(new WorkspaceEntry(
                        item.Name,
                        item is DirectoryInfo,
                        item is FileInfo file ? file.Length : 0,
                        new DateTimeOffset(item.LastWriteTimeUtc).ToUnixTimeMilliseconds()));
                }
                catch
                {
                    // Skip unreadable system entries (e.g., System Volume Information / pagefile.sys).
                }
            }
        }
        catch (UnauthorizedAccessException)
        {
            throw new FileWorkspaceException("denied");
        }

        return list
            .OrderByDescending(item => item.Directory)
            .ThenBy(item => item.Name, StringComparer.OrdinalIgnoreCase)
            .ToArray();
    }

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
            name.EndsWith('.') || name.EndsWith(' ') || name.StartsWith(PartFilePrefix, StringComparison.OrdinalIgnoreCase) ||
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

    internal static string ComputePartFilePath(string destinationPath, long fileSize, long mtimeMs)
    {
        string dir = Path.GetDirectoryName(destinationPath) ?? ".";
        string basis = $"{destinationPath.ToLowerInvariant()}|{fileSize}|{mtimeMs}";
        byte[] hash = SHA256.HashData(Encoding.UTF8.GetBytes(basis));
        string fp = Convert.ToHexString(hash)[..16].ToLowerInvariant();
        return Path.Combine(dir, $"{PartFilePrefix}{fp}{PartFileSuffix}");
    }

    internal static int CleanupOrphanPartFiles(string directory, TimeSpan maxAge)
    {
        int removed = 0;
        try
        {
            if (!Directory.Exists(directory)) return 0;
            DateTime cutoff = DateTime.UtcNow - maxAge;
            foreach (string file in Directory.EnumerateFiles(directory, $"{PartFilePrefix}*{PartFileSuffix}"))
            {
                try
                {
                    if (File.GetLastWriteTimeUtc(file) < cutoff)
                    {
                        File.Delete(file);
                        removed++;
                    }
                }
                catch
                {
                }
            }
        }
        catch
        {
        }

        return removed;
    }

    private static string ConflictToWire(FileConflictPolicy policy) => policy switch
    {
        FileConflictPolicy.Overwrite => "overwrite",
        FileConflictPolicy.Skip => "skip",
        _ => "rename"
    };

    private static FileConflictPolicy ParseConflict(string? raw) => raw?.ToLowerInvariant() switch
    {
        "overwrite" => FileConflictPolicy.Overwrite,
        "skip" => FileConflictPolicy.Skip,
        _ => FileConflictPolicy.Rename
    };

    private (Grant Grant, long ResumedOffset) ReserveDestination(
        uint id,
        string path,
        long totalFileSize,
        long mtimeMs,
        FileConflictPolicy conflictPolicy,
        CancellationToken token)
    {
        lock (_destinationLock)
        {
            string finalPath = path;
            bool overwrite = conflictPolicy == FileConflictPolicy.Overwrite;

            if (!overwrite && (TryAttributes(finalPath, out _) || _grants.Values.Any(grant =>
                    string.Equals(grant.Destination, finalPath, StringComparison.OrdinalIgnoreCase))))
            {
                string directory = Path.GetDirectoryName(finalPath)!;
                string ext = Path.GetExtension(finalPath);
                string stem = Path.GetFileNameWithoutExtension(finalPath);
                int index = 1;
                string candidate;
                do
                {
                    candidate = Path.Combine(directory, $"{stem} ({index}){ext}");
                    index++;
                } while (index < 10000 && (TryAttributes(candidate, out _) || _grants.Values.Any(g =>
                             string.Equals(g.Destination, candidate, StringComparison.OrdinalIgnoreCase))));

                if (TryAttributes(candidate, out _))
                {
                    candidate = Path.Combine(directory, $"{stem} ({Guid.NewGuid():N}){ext}");
                }

                finalPath = candidate;
            }

            string partPath = ComputePartFilePath(finalPath, totalFileSize, mtimeMs);
            long resumedOffset = 0;
            try
            {
                if (File.Exists(partPath))
                {
                    long existingLen = new FileInfo(partPath).Length;
                    if (existingLen > 0 && existingLen <= totalFileSize)
                    {
                        resumedOffset = existingLen;
                    }
                    else if (existingLen > totalFileSize)
                    {
                        TryDeleteFile(partPath);
                    }
                }
            }
            catch
            {
                resumedOffset = 0;
            }

            long wireTotalBytes = totalFileSize - resumedOffset;
            var grant = new Grant(finalPath, wireTotalBytes, resumedOffset, partPath, overwrite, token);
            if (!_grants.TryAdd(id, grant)) throw new FileWorkspaceException("busy");
            return (grant, resumedOffset);
        }
    }

    private static FileStream OpenSource(string path, long size, long seekOffset = 0)
    {
        var attributes = File.GetAttributes(path);
        if ((attributes & (FileAttributes.Directory | FileAttributes.ReparsePoint | FileAttributes.Device)) != 0)
            throw new FileWorkspaceException("source");
        var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 128 * 1024,
            FileOptions.SequentialScan);
        if (stream.Length != size)
        {
            stream.Dispose();
            throw new FileWorkspaceException("changed");
        }

        if (seekOffset > 0)
        {
            stream.Seek(seekOffset, SeekOrigin.Begin);
        }

        return stream;
    }

    private static void TryDeleteFile(string path)
    {
        try
        {
            if (File.Exists(path)) File.Delete(path);
        }
        catch
        {
        }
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
    private readonly bool _overwriteDestination;
    private readonly FileStream _output;
    private readonly Func<bool> _canWrite;
    private readonly Func<bool> _preservePartOnFailure;
    private readonly Action<long>? _progress;
    private readonly TaskCompletionSource<string?> _finished;
    private readonly Action? _verifyDestination;
    private long _writtenThisTransfer;
    private bool _committed;

    public WorkspaceFileSink(
        string destination,
        string partPath,
        long resumeOffset,
        bool overwriteDestination,
        Func<bool> canWrite,
        Func<bool> preservePartOnFailure,
        Action<long>? progress,
        TaskCompletionSource<string?> finished,
        Action? verifyDestination)
    {
        _destination = destination;
        _temporaryPath = partPath;
        _overwriteDestination = overwriteDestination;
        _canWrite = canWrite;
        _preservePartOnFailure = preservePartOnFailure;
        _progress = progress;
        _finished = finished;
        _verifyDestination = verifyDestination;

        _output = new FileStream(
            _temporaryPath,
            resumeOffset > 0 ? FileMode.OpenOrCreate : FileMode.Create,
            FileAccess.Write,
            FileShare.None,
            128 * 1024);
        if (resumeOffset > 0)
        {
            _output.SetLength(resumeOffset);
            _output.Seek(resumeOffset, SeekOrigin.Begin);
        }
    }

    public bool CanWrite => _canWrite();

    public void Write(byte[] bytes)
    {
        if (!CanWrite) throw new FileWorkspaceException("denied");
        _output.Write(bytes);
        _writtenThisTransfer += bytes.Length;
        _progress?.Invoke(_writtenThisTransfer);
    }

    public void Commit()
    {
        if (_committed) return;
        _output.Flush(flushToDisk: false);
        _output.Dispose();
        _verifyDestination?.Invoke();
        File.Move(_temporaryPath, _destination, overwrite: _overwriteDestination);
        _committed = true;
        _finished.TrySetResult(_destination);
    }

    public void Dispose()
    {
        try
        {
            _output.Dispose();
        }
        catch
        {
        }

        if (!_committed)
        {
            if (!_preservePartOnFailure())
            {
                try
                {
                    if (File.Exists(_temporaryPath)) File.Delete(_temporaryPath);
                }
                catch
                {
                }
            }

            _finished.TrySetResult(null);
        }
    }
}
