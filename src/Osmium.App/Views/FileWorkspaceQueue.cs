using System.Diagnostics;
using Osmium.Core.Network;

namespace Osmium.App.Views;

internal enum FileJobState { Queued, Transferring, Completed, Failed, Cancelled }

internal sealed record FileJobSnapshot(long Id, long Batch, string Name, bool Upload, string Source, string Destination,
    long Size, long Bytes, FileJobState State, double Speed, string? Error)
{
    public bool Active => State is FileJobState.Transferring or FileJobState.Queued;
}

internal sealed class FileWorkspaceQueue(FileWorkspace workspace, int initialParallelism) : IDisposable
{
    private sealed class Job(long id, long batch, bool upload, string name, string source, string target, string displayTarget,
        long size)
    {
        public readonly long Id = id;
        public readonly long Batch = batch;
        public readonly bool Upload = upload;
        public readonly string Name = name;
        public readonly string Source = source;
        public readonly string Target = target;
        public readonly long Size = size;
        public readonly TransferRate Rate = new();
        public string Destination = displayTarget;
        public long Bytes;
        public FileJobState State;
        public CancellationTokenSource? Stop;
        public string? Error;
    }

    private readonly object _sync = new();
    private readonly List<Job> _jobs = [];
    private readonly Queue<Job> _pending = new();
    private int _parallelism = Math.Clamp(initialParallelism, 1, FileWorkspace.MaxParallelFiles);
    private long _nextId;
    private long _batch;
    private int _running;
    private bool _closed;

    public void SetParallelism(int value)
    {
        lock (_sync)
        {
            _parallelism = Math.Clamp(value, 1, FileWorkspace.MaxParallelFiles);
            StartAvailableLocked();
        }
    }

    public void Enqueue(bool upload, IEnumerable<(string Name, string Source, string Target, string DisplayTarget,
        long Size)> files)
    {
        lock (_sync)
        {
            if (_closed) return;
            if (!_jobs.Any(job => job.State is FileJobState.Queued or FileJobState.Transferring)) _batch++;
            foreach (var file in files)
            {
                var job = new Job(++_nextId, _batch, upload, file.Name, file.Source, file.Target, file.DisplayTarget, file.Size);
                _jobs.Add(job);
                _pending.Enqueue(job);
            }
            StartAvailableLocked();
        }
    }

    public FileJobSnapshot[] Snapshot()
    {
        lock (_sync)
        {
            return _jobs.Select(job =>
            {
                long bytes = Interlocked.Read(ref job.Bytes);
                return new FileJobSnapshot(job.Id, job.Batch, job.Name, job.Upload, job.Source,
                    Volatile.Read(ref job.Destination), job.Size, bytes, job.State,
                    job.State == FileJobState.Transferring ? job.Rate.Measure(bytes) : 0, job.Error);
            }).ToArray();
        }
    }

    public void Cancel(long? id = null)
    {
        lock (_sync)
        {
            foreach (var job in _jobs)
            {
                if (id != null && job.Id != id) continue;
                if (job.State == FileJobState.Queued) job.State = FileJobState.Cancelled;
                if (job.State == FileJobState.Transferring) job.Stop?.Cancel();
            }
        }
    }

    public void ClearFinished()
    {
        lock (_sync)
            _jobs.RemoveAll(job => job.State is FileJobState.Completed or FileJobState.Cancelled or FileJobState.Failed);
    }

    private void StartAvailableLocked()
    {
        if (_closed) return;
        int limit = Math.Min(_parallelism, workspace.EffectiveMaxParallelFiles);
        while (_running < limit && _pending.TryDequeue(out var job))
        {
            if (job.State != FileJobState.Queued) continue;
            job.State = FileJobState.Transferring;
            job.Stop = new CancellationTokenSource();
            _running++;
            _ = Task.Run(() => TransferAsync(job, job.Stop));
        }
    }

    private async Task TransferAsync(Job job, CancellationTokenSource stop)
    {
        var state = FileJobState.Completed;
        string? error = null;
        try
        {
            void Progress(long received) => Interlocked.Exchange(ref job.Bytes, received);
            void Destination(string path) => Volatile.Write(ref job.Destination, path);
            string result = job.Upload
                ? await workspace.UploadAsync(job.Source, job.Target, job.Size, Progress, Destination, stop.Token)
                : await workspace.DownloadAsync(job.Source, job.Target, job.Size, Progress, Destination, stop.Token);
            Destination(result);
            Progress(job.Size);
        }
        catch (OperationCanceledException) { state = FileJobState.Cancelled; }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException)
        {
            state = FileJobState.Failed;
            error = (ex as FileWorkspaceException)?.Code ?? "io";
        }
        finally
        {
            lock (_sync)
            {
                job.State = state;
                job.Error = error;
                job.Stop = null;
                stop.Dispose();
                _running--;
                StartAvailableLocked();
            }
        }
    }

    public void Dispose()
    {
        lock (_sync)
        {
            _closed = true;
            Cancel();
        }
    }

    private sealed class TransferRate
    {
        private long _timestamp = Stopwatch.GetTimestamp();
        private long _bytes;
        private double _speed;

        public double Measure(long bytes)
        {
            var now = Stopwatch.GetTimestamp();
            double elapsed = Stopwatch.GetElapsedTime(_timestamp, now).TotalSeconds;
            if (elapsed < 0.3) return _speed;
            double instant = Math.Max(0, bytes - _bytes) / elapsed;
            double weight = 1 - Math.Exp(-elapsed / 1.4);
            _speed += (instant - _speed) * weight;
            _bytes = bytes;
            _timestamp = now;
            return _speed;
        }
    }
}
