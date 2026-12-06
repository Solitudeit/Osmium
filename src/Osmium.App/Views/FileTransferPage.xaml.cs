using System.Collections.ObjectModel;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Navigation;
using Osmium.App.Services;
using Osmium.Core.Network;
using Windows.ApplicationModel.DataTransfer;

namespace Osmium.App.Views;

public sealed partial class FileTransferPage : Page
{
    private readonly DispatcherQueueTimer _timer;
    private readonly ObservableCollection<FileTransferJobRow> _rows = [];
    private readonly Dictionary<long, FileTransferJobRow> _jobRows = new();
    private CancellationTokenSource? _pageLifetime;
    private RemoteSessionWindow? _session;
    private AuxSessionLease? _auxLease;
    private bool _connectingAux;
    private string? _auxConnectError;
    private IReadOnlyList<WorkspaceRoot> _remoteRoots = [];
    private bool _showingRemoteComputer;
    private bool _suppressRootSelection;
    private FileWorkspace? _workspace;
    private FileWorkspaceQueue? _queue;
    private FileWorkspaceQueue? _ownedHeadlessQueue;
    private WorkspaceFolder? _remote;
    private string _deviceId = "";
    private string _deviceName = "";
    private string _localPath = AuxTransferChannel.ReceivedFilesDirectory;
    private string _remoteRelative = "";
    private int _offset;
    private bool _loadingRemote;
    private bool _attemptedInitial;
    private bool _readingFiles;
    private bool _readingLocal;
    private int _localReadVersion;
    private string? _remoteError;
    private string? _notice;
    private long _lastCompletedId;

    public FileTransferPage()
    {
        InitializeComponent();
        PageTitle.Text = LocalizationService.GetString("FileTransfer_Title");
        LocalTitle.Text = LocalizationService.GetString("FileTransfer_LocalComputer");
        EnableButton.Content = LocalizationService.GetString("FileTransfer_Enable");
        ChooseFiles.Content = LocalizationService.GetString("FileTransfer_ChooseFiles");
        QueueTitle.Text = LocalizationService.GetString("FileTransfer_Queue");
        ParallelismLabel.Text = LocalizationService.GetString("FileTransfer_Concurrency");
        Label(CancelAll, LocalizationService.GetString("FileTransfer_CancelAll"));
        Label(ClearFinished, LocalizationService.GetString("FileTransfer_ClearFinished"));
        EmptyQueue.Text = LocalizationService.GetString("FileTransfer_EmptyQueue");
        Label(BackButton, LocalizationService.GetString("FileTransfer_BackToDevice"));
        Label(LocalUp, LocalizationService.GetString("FileTransfer_LocalParent"));
        Label(LocalFolder, LocalizationService.GetString("FileTransfer_ChooseLocalFolder"));
        Label(RemoteUp, LocalizationService.GetString("FileTransfer_RemoteParent"));
        Label(RemoteRefresh, LocalizationService.GetString("FileTransfer_RefreshRemoteFolder"));
        Label(RemoteFolder, LocalizationService.GetString("FileTransfer_NewRemoteFolder"));
        Label(PreviousButton, LocalizationService.GetString("FileTransfer_PreviousPage"));
        Label(NextButton, LocalizationService.GetString("FileTransfer_NextPage"));
        Label(Parallelism, LocalizationService.GetString("FileTransfer_ConcurrentFiles"));
        Parallelism.ItemsSource = Enumerable.Range(1, FileWorkspace.MaxParallelFiles).ToArray();
        Parallelism.SelectedItem = Math.Clamp(App.Engine.SettingsService.Settings.ParallelFileTransfers,
            1, FileWorkspace.MaxParallelFiles);
        BrowserTabs.ItemsSource = new[] { LocalizationService.GetString("FileTransfer_LocalTab"), LocalizationService.GetString("FileTransfer_RemoteTab") };
        BrowserTabs.SelectedIndex = 0;
        FileJobs.ItemsSource = _rows;

        _timer = DispatcherQueue.CreateTimer();
        _timer.Interval = TimeSpan.FromMilliseconds(300);
        _timer.Tick += (_, _) => Refresh();
    }

    protected override void OnNavigatedTo(NavigationEventArgs e)
    {
        base.OnNavigatedTo(e);
        _deviceId = (string)e.Parameter;
        _deviceName = App.Engine.AccountService.FindPeerDevice(_deviceId)?.DeviceName ?? _deviceId;
        RemoteTitle.Text = LocalizationService.Format("FileTransfer_RemoteTitleFmt", _deviceName);
        ToolTipService.SetToolTip(RemoteTitle, _deviceName);
        _pageLifetime = new CancellationTokenSource();
        _localPath = AuxTransferChannel.ReceivedFilesDirectory;
        if (!Directory.Exists(_localPath)) _localPath = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        _ = ReadLocalAsync(_localPath);
        _ = EnsureAuxSessionAsync();
        Refresh();
        _timer.Start();
    }

    protected override void OnNavigatedFrom(NavigationEventArgs e)
    {
        base.OnNavigatedFrom(e);
        _timer.Stop();
        _pageLifetime?.Cancel();
        _pageLifetime?.Dispose();
        _pageLifetime = null;
        _ownedHeadlessQueue?.Dispose();
        _ownedHeadlessQueue = null;
        _auxLease?.Dispose();
        _auxLease = null;
    }

    private async Task EnsureAuxSessionAsync()
    {
        if (_connectingAux || _pageLifetime is not { } lifetime) return;
        var existingWin = App.CurrentApp?.GetRemoteWindows().FirstOrDefault(window =>
            window.MappingDeviceId == _deviceId && window.TransferSessionReady);
        if (existingWin != null || _auxLease?.Session is { IsDisposed: false }) return;

        _connectingAux = true;
        _auxConnectError = null;
        RefreshControls();
        try
        {
            bool sameAccount = App.Engine.AccountService.FindPeerDevice(_deviceId) != null;
            var (ok, err, lease) = await App.Engine.AuxSessionManager.AcquireAsync(
                _deviceId,
                accessCode: null,
                lifetime.Token,
                sameAccountConnect: sameAccount);
            if (lifetime.IsCancellationRequested)
            {
                lease?.Dispose();
                return;
            }

            if (ok && lease != null)
            {
                _auxLease?.Dispose();
                _auxLease = lease;
                _auxConnectError = null;
            }
            else
            {
                _auxConnectError = string.Equals(err, P2PCoordinator.PeerUpgradeRequiredErrorCode,
                    StringComparison.OrdinalIgnoreCase)
                    ? LocalizationService.GetString("FileTransfer_PeerUpgradeRequired")
                    : err;
            }
        }
        catch (OperationCanceledException)
        {
        }
        finally
        {
            _connectingAux = false;
            if (!lifetime.IsCancellationRequested) Refresh();
        }
    }

    private static void Label(FrameworkElement control, string name)
    {
        AutomationProperties.SetName(control, name);
        ToolTipService.SetToolTip(control, name);
    }

    private void FolderPanes_SizeChanged(object sender, SizeChangedEventArgs e) => SetBrowserLayout();

    private void BrowserTab_Changed(object sender, SelectionChangedEventArgs e) => SetBrowserLayout();

    private void SetBrowserLayout()
    {
        if (RemotePane == null || FolderPanes.ActualWidth <= 0) return;
        bool compact = FolderPanes.ActualWidth < 620;
        bool showRemote = BrowserTabs.SelectedIndex == 1;
        BrowserTabs.Visibility = compact ? Visibility.Visible : Visibility.Collapsed;
        RemotePaneColumn.Width = compact ? new GridLength(0) : new GridLength(1, GridUnitType.Star);
        Grid.SetColumn(RemotePane, compact ? 0 : 1);
        LocalPane.Visibility = compact && showRemote ? Visibility.Collapsed : Visibility.Visible;
        RemotePane.Visibility = compact && !showRemote ? Visibility.Collapsed : Visibility.Visible;
    }

    private void Refresh()
    {
        var session = App.CurrentApp?.GetRemoteWindows().FirstOrDefault(window =>
            window.MappingDeviceId == _deviceId && window.TransferSessionReady);
        var activeLeaseSession = _auxLease?.Session is { IsDisposed: false } ls ? ls : null;
        var workspace = session?.TransferWorkspace ?? activeLeaseSession?.Workspace;
        if (!ReferenceEquals(_workspace, workspace))
        {
            _workspace = workspace;
            if (session?.TransferQueue is { } queue)
            {
                _ownedHeadlessQueue?.Dispose();
                _ownedHeadlessQueue = null;
                _queue = queue;
            }
            else if (workspace != null)
            {
                _ownedHeadlessQueue?.Dispose();
                _ownedHeadlessQueue = new FileWorkspaceQueue(
                    workspace,
                    App.Engine.SettingsService.Settings.ParallelFileTransfers);
                _queue = _ownedHeadlessQueue;
            }
            else
            {
                _queue = null;
            }

            _jobRows.Clear();
            _rows.Clear();
            _lastCompletedId = 0;
            _remote = null;
            _remoteRoots = [];
            _showingRemoteComputer = false;
            RemoteRootCombo.Visibility = Visibility.Collapsed;
            _remoteRelative = "";
            _offset = 0;
            _attemptedInitial = false;
            _remoteError = null;
            _notice = null;
            PresentRemote();
        }
        _session = session;
        if (CanUseWorkspace && !_attemptedInitial && !_loadingRemote)
        {
            _attemptedInitial = true;
            _ = LoadRootsAndInitialFolderAsync();
        }
        if (!CanUseWorkspace) _attemptedInitial = false;

        RefreshQueue();
        RefreshControls();
    }

    private async Task LoadRootsAndInitialFolderAsync()
    {
        if (_workspace is not { } workspace || _pageLifetime is not { } lifetime) return;
        try
        {
            var roots = await workspace.ListRootsAsync(lifetime.Token);
            if (!lifetime.IsCancellationRequested && ReferenceEquals(workspace, _workspace) && roots.Count > 0)
            {
                _remoteRoots = roots;
                _suppressRootSelection = true;
                var labels = new List<string>(roots.Count + 1);
                if (roots.Count > 1) labels.Add("此电脑");
                labels.AddRange(roots.Select(r =>
                    r.Kind is "drive" or "removable" && !r.Label.Contains('(')
                        ? $"本地磁盘 ({r.Label})"
                        : r.Label));
                RemoteRootCombo.ItemsSource = labels.ToArray();
                RemoteRootCombo.SelectedIndex = 0;
                RemoteRootCombo.Visibility = roots.Count > 1 ? Visibility.Visible : Visibility.Collapsed;
                _suppressRootSelection = false;
            }
        }
        catch
        {
            // Older host may not implement `roots`; fall back cleanly to `list("")`.
        }

        await ReadRemoteAsync("", 0);
        if (_remoteRoots.Count > 1 && _remote != null && !lifetime.IsCancellationRequested)
        {
            ShowRemoteComputerView();
        }
    }

    private void ShowRemoteComputerView()
    {
        _showingRemoteComputer = true;
        _remoteRelative = "";
        _offset = 0;
        _suppressRootSelection = true;
        if (RemoteRootCombo.Items.Count > 0) RemoteRootCombo.SelectedIndex = 0;
        _suppressRootSelection = false;
        PresentRemote();
        RefreshControls();
    }

    private async void RemoteRootCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_suppressRootSelection || RemoteRootCombo.SelectedIndex < 0) return;
        if (_remoteRoots.Count > 1)
        {
            if (RemoteRootCombo.SelectedIndex == 0)
            {
                ShowRemoteComputerView();
                return;
            }
            int rootIdx = RemoteRootCombo.SelectedIndex - 1;
            if (rootIdx < 0 || rootIdx >= _remoteRoots.Count) return;
            var root = _remoteRoots[rootIdx];
            string targetPath = string.Equals(root.Id, "download", StringComparison.OrdinalIgnoreCase) ? "" : root.Path;
            await ReadRemoteAsync(targetPath, 0);
            return;
        }
        if (RemoteRootCombo.SelectedIndex >= _remoteRoots.Count) return;
        var single = _remoteRoots[RemoteRootCombo.SelectedIndex];
        string singleTarget = string.Equals(single.Id, "download", StringComparison.OrdinalIgnoreCase) ? "" : single.Path;
        await ReadRemoteAsync(singleTarget, 0);
    }

    private bool CanUseWorkspace => _workspace != null &&
        (_session == null || _session.WorkspaceFileTransferEnabled);

    private bool IsRelayWorkspace => _workspace?.IsRelay == true;

    private bool CanUpload => CanUseWorkspace && !_loadingRemote && _remote?.CanUpload == true;
    private bool CanDownload => CanUseWorkspace && !_loadingRemote && _remote?.CanDownload == true;

    private void RefreshControls()
    {
        if (ConnectionText == null) return;
        string status = _connectingAux
            ? LocalizationService.Format("FileTransfer_ConnectingAuxFmt", _deviceName)
            : _workspace == null
                ? (_auxConnectError ?? LocalizationService.GetString("FileTransfer_ConnectFirst"))
                : (_session != null && !_session.WorkspaceFileTransferEnabled)
                    ? LocalizationService.GetString("FileTransfer_EnableForSession")
                    : _remoteError ?? (_loadingRemote
                        ? LocalizationService.GetString("FileTransfer_ReadingRemoteFolder")
                        : IsRelayWorkspace
                            ? LocalizationService.Format("FileTransfer_ConnectedRelayFmt", _deviceName)
                            : LocalizationService.Format("FileTransfer_ConnectedDirectFmt", _deviceName));
        ConnectionText.Text = _notice ?? status;
        EnableButton.Visibility = _workspace != null && _session is
            { WorkspaceFileTransferEnabled: false } ? Visibility.Visible : Visibility.Collapsed;
        int localSelected = LocalFiles.SelectedItems.Count;
        int remoteSelected = RemoteFiles.SelectedItems.OfType<FileTransferEntryRow>().Count(row => !row.Entry.Directory);
        UploadSelected.Content = localSelected == 0 ? LocalizationService.GetString("FileTransfer_UploadSelected")
            : LocalizationService.Format("FileTransfer_UploadSelectedCountFmt", localSelected);
        DownloadSelected.Content = remoteSelected == 0 ? LocalizationService.GetString("FileTransfer_DownloadSelected")
            : LocalizationService.Format("FileTransfer_DownloadSelectedCountFmt", remoteSelected);
        UploadSelected.IsEnabled = CanUpload && !_readingFiles && !_readingLocal && localSelected > 0;
        DownloadSelected.IsEnabled = CanDownload && !_readingLocal && remoteSelected > 0;
        ChooseFiles.IsEnabled = CanUpload && !_readingFiles;
        LocalUp.IsEnabled = !_readingLocal && Path.GetDirectoryName(_localPath) != null;
        RemoteUp.IsEnabled = CanUseWorkspace && !_loadingRemote &&
            (!_showingRemoteComputer && (_remoteRelative.Length > 0 || _remoteRoots.Count > 1));
        RemoteRefresh.IsEnabled = CanUseWorkspace && !_loadingRemote;
        RemoteFolder.IsEnabled = CanUpload && !_showingRemoteComputer;
        PreviousButton.IsEnabled = CanUseWorkspace && !_loadingRemote && _offset > 0;
        NextButton.IsEnabled = CanUseWorkspace && !_loadingRemote && _remote?.Next != null;
        RemotePaging.Visibility = _offset > 0 || _remote?.Next != null ? Visibility.Visible : Visibility.Collapsed;
        DropLabel.Text = _readingFiles ? LocalizationService.GetString("FileTransfer_ReadingUploadFiles")
            : LocalizationService.GetString("FileTransfer_DropFiles");
        DropPath.Text = _remote is { } folder ? LocalizationService.Format("FileTransfer_SaveToFmt", folder.Path)
            : LocalizationService.GetString("FileTransfer_ChooseDestination");
        ToolTipService.SetToolTip(DropPath, _remote?.Path);
        LocalEmpty.Text = _readingLocal ? LocalizationService.GetString("FileTransfer_ReadingLocalFolder")
            : LocalizationService.GetString("FileTransfer_EmptyFolder");
        LocalEmpty.Visibility = _readingLocal || LocalFiles.Items.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        RemoteEmpty.Text = _loadingRemote ? LocalizationService.GetString("FileTransfer_ReadingRemote")
            : _remote == null ? LocalizationService.GetString("FileTransfer_WaitingForDevice")
            : LocalizationService.GetString("FileTransfer_EmptyFolder");
        RemoteEmpty.Visibility = _loadingRemote || RemoteFiles.Items.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private async Task ReadLocalAsync(string path)
    {
        if (_pageLifetime is not { } lifetime) return;
        var token = lifetime.Token;
        var version = ++_localReadVersion;
        _readingLocal = true;
        RefreshControls();
        try
        {
            var entries = await Task.Run(() => new DirectoryInfo(path).EnumerateFileSystemInfos()
                .Where(item => FileWorkspace.IsPortableName(item.Name) &&
                    (item.Attributes & (FileAttributes.ReparsePoint | FileAttributes.Device)) == 0)
                .Select(item =>
                {
                    token.ThrowIfCancellationRequested();
                    return new WorkspaceEntry(item.Name, item is DirectoryInfo, item is FileInfo file ? file.Length : 0,
                        new DateTimeOffset(item.LastWriteTimeUtc).ToUnixTimeMilliseconds());
                })
                .OrderByDescending(item => item.Directory).ThenBy(item => item.Name, StringComparer.CurrentCultureIgnoreCase)
                .Select(item => new FileTransferEntryRow(item)).ToArray(), token);
            if (token.IsCancellationRequested || version != _localReadVersion) return;
            _notice = null;
            _localPath = path;
            LocalPath.Text = path;
            ToolTipService.SetToolTip(LocalPath, path);
            LocalFiles.ItemsSource = entries;
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException)
        {
            if (!token.IsCancellationRequested && version == _localReadVersion)
                _notice = LocalizationService.GetString("FileTransfer_LocalReadFailed");
        }
        finally
        {
            if (version == _localReadVersion)
            {
                _readingLocal = false;
                if (!token.IsCancellationRequested) RefreshControls();
            }
        }
    }

    private async Task ReadRemoteAsync(string relative, int offset)
    {
        if (_workspace is not { } workspace || _loadingRemote ||
            _pageLifetime is not { } lifetime || !CanUseWorkspace) return;
        var token = lifetime.Token;
        _loadingRemote = true;
        _notice = null;
        _remoteError = null;
        RefreshControls();
        try
        {
            var folder = await workspace.ListRemoteAsync(relative, offset, token);
            if (token.IsCancellationRequested || !ReferenceEquals(workspace, _workspace)) return;
            _showingRemoteComputer = false;
            _remote = folder;
            _remoteRelative = relative;
            _offset = offset;
            PresentRemote();
        }
        catch (OperationCanceledException) { }
        catch (FileWorkspaceException ex)
        {
            if (!token.IsCancellationRequested)
            {
                _remoteError = ErrorText(ex.Code);
                if (ex.Code is "denied" or "unsupported")
                {
                    _remote = null;
                    PresentRemote();
                }
            }
        }
        finally
        {
            _loadingRemote = false;
            if (!token.IsCancellationRequested) RefreshControls();
        }
    }

    private void PresentRemote()
    {
        if (_showingRemoteComputer && _remoteRoots.Count > 1)
        {
            RemotePath.Text = "此电脑";
            ToolTipService.SetToolTip(RemotePath, "此电脑");
            RemoteFiles.ItemsSource = _remoteRoots
                .Select(root => new FileTransferEntryRow(
                    new WorkspaceEntry(root.Label, true, root.TotalBytes, 0),
                    root))
                .ToArray();
            return;
        }
        RemotePath.Text = _remote?.Path ?? "—";
        ToolTipService.SetToolTip(RemotePath, _remote?.Path);
        RemoteFiles.ItemsSource = _remote?.Entries.Select(entry => new FileTransferEntryRow(entry)).ToArray();
    }

    private async void Enable_Click(object sender, RoutedEventArgs e)
    {
        _session?.EnableWorkspaceFileTransfer();
        await Task.Delay(300);
        if (_pageLifetime != null) Refresh();
    }

    private void Back_Click(object sender, RoutedEventArgs e) =>
        App.MainWindowInstance?.NavigateToPeerFromFileTransfer(_deviceId);

    private async void LocalUp_Click(object sender, RoutedEventArgs e)
    {
        if (Path.GetDirectoryName(_localPath) is { } parent) await ReadLocalAsync(parent);
    }

    private async void LocalFolder_Click(object sender, RoutedEventArgs e)
    {
        if (App.MainWindowInstance is not { } window) return;
        var picker = new Microsoft.Windows.Storage.Pickers.FolderPicker(window.AppWindow.Id);
        try
        {
            var folder = await picker.PickSingleFolderAsync();
            if (folder != null && _pageLifetime != null) await ReadLocalAsync(folder.Path);
        }
        catch (Exception)
        {
            _notice = LocalizationService.GetString("FileTransfer_FolderPickerFailed");
            RefreshControls();
        }
    }

    private async void LocalFiles_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        if (!_readingLocal && LocalFiles.SelectedItem is FileTransferEntryRow { Entry.Directory: true } row)
            await ReadLocalAsync(Path.Combine(_localPath, row.Name));
    }

    private async void RemoteFiles_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        if (RemoteFiles.SelectedItem is FileTransferEntryRow { Root: { } root })
        {
            string targetPath = string.Equals(root.Id, "download", StringComparison.OrdinalIgnoreCase) ? "" : root.Path;
            await ReadRemoteAsync(targetPath, 0);
            return;
        }
        if (RemoteFiles.SelectedItem is FileTransferEntryRow { Entry.Directory: true } row)
            await ReadRemoteAsync(WithinRemote(row.Name), 0);
    }

    private async void RemoteUp_Click(object sender, RoutedEventArgs e)
    {
        if (_showingRemoteComputer) return;
        string trimmed = _remoteRelative.TrimEnd('/');
        if (trimmed.Length == 0 || (trimmed.Length == 2 && char.IsAsciiLetter(trimmed[0]) && trimmed[1] == ':'))
        {
            if (_remoteRoots.Count > 1)
            {
                ShowRemoteComputerView();
            }
            return;
        }
        int slash = trimmed.LastIndexOf('/');
        if (slash < 0)
        {
            if (_remoteRoots.Count > 1)
            {
                ShowRemoteComputerView();
            }
            else
            {
                await ReadRemoteAsync("", 0);
            }
            return;
        }

        string parent = trimmed[..slash];
        if (parent.Length == 2 && char.IsAsciiLetter(parent[0]) && parent[1] == ':')
        {
            parent += "/";
        }

        await ReadRemoteAsync(parent, 0);
    }

    private async void RemoteRefresh_Click(object sender, RoutedEventArgs e)
    {
        if (_showingRemoteComputer)
        {
            await LoadRootsAndInitialFolderAsync();
            return;
        }
        await ReadRemoteAsync(_remoteRelative, _offset);
    }

    private async void Previous_Click(object sender, RoutedEventArgs e) =>
        await ReadRemoteAsync(_remoteRelative, Math.Max(0, _offset - FileWorkspace.MaxListEntriesPerPage));

    private async void Next_Click(object sender, RoutedEventArgs e)
    {
        if (_remote?.Next is { } next) await ReadRemoteAsync(_remoteRelative, next);
    }

    private async void RemoteFolder_Click(object sender, RoutedEventArgs e)
    {
        if (!CanUpload || _workspace is not { } workspace || XamlRoot == null || _pageLifetime == null) return;
        var token = _pageLifetime.Token;
        string parent = _remoteRelative;
        var name = new TextBox { Header = LocalizationService.GetString("FileTransfer_FolderName"), MaxLength = 255 };
        var dialog = new ContentDialog
        {
            Title = LocalizationService.GetString("FileTransfer_NewRemoteFolder"),
            Content = name,
            XamlRoot = XamlRoot,
            PrimaryButtonText = LocalizationService.GetString("FileTransfer_CreateFolder"),
            CloseButtonText = LocalizationService.GetString("Dialog_Cancel"),
            IsPrimaryButtonEnabled = false
        };
        name.TextChanged += (_, _) => dialog.IsPrimaryButtonEnabled = FileWorkspace.IsPortableName(name.Text.Trim());
        if (await dialog.ShowAsync() != ContentDialogResult.Primary || token.IsCancellationRequested) return;
        try
        {
            await workspace.CreateRemoteFolderAsync(JoinRemote(parent, name.Text.Trim()), token);
            await ReadRemoteAsync(parent, 0);
        }
        catch (OperationCanceledException) { }
        catch (FileWorkspaceException ex) { _notice = ErrorText(ex.Code); RefreshControls(); }
    }

    private void Selection_Changed(object sender, SelectionChangedEventArgs e) => RefreshControls();

    private async void UploadSelected_Click(object sender, RoutedEventArgs e) =>
        await EnqueueUploadsAsync(LocalFiles.SelectedItems.OfType<FileTransferEntryRow>()
            .Select(row => Path.Combine(_localPath, row.Name)).ToArray());

    private void DownloadSelected_Click(object sender, RoutedEventArgs e)
    {
        if (!CanDownload || _readingLocal || _queue == null || _remote == null) return;
        var files = RemoteFiles.SelectedItems.OfType<FileTransferEntryRow>().Where(row => !row.Entry.Directory)
            .Select(row => (row.Name, WithinRemote(row.Name), _localPath, Path.Combine(_localPath, row.Name),
                row.Entry.Size)).ToArray();
        _queue.Enqueue(false, files);
        RefreshQueue();
    }

    private void Remote_DragOver(object sender, DragEventArgs e)
    {
        bool allowed = CanUpload && !_readingFiles && e.DataView.Contains(StandardDataFormats.StorageItems);
        e.AcceptedOperation = allowed ? DataPackageOperation.Copy : DataPackageOperation.None;
        DropHighlight.Visibility = allowed ? Visibility.Visible : Visibility.Collapsed;
        if (allowed && _remote != null)
            e.DragUIOverride.Caption = LocalizationService.Format("FileTransfer_UploadToFmt", _remote.Path);
        e.Handled = true;
    }

    private void Remote_DragLeave(object sender, DragEventArgs e) => DropHighlight.Visibility = Visibility.Collapsed;

    private async void Remote_Drop(object sender, DragEventArgs e)
    {
        DropHighlight.Visibility = Visibility.Collapsed;
        if (!CanUpload || !e.DataView.Contains(StandardDataFormats.StorageItems)) return;
        e.Handled = true;
        var deferral = e.GetDeferral();
        string relative = _remoteRelative;
        string? path = _remote?.Path;
        try
        {
            var items = await e.DataView.GetStorageItemsAsync();
            await EnqueueUploadsAsync(items.Select(item => item.Path).ToArray(), relative, path);
        }
        catch (Exception)
        {
            _notice = LocalizationService.GetString("FileTransfer_DroppedFilesReadFailed");
            RefreshControls();
        }
        finally { deferral.Complete(); }
    }

    private async void ChooseFiles_Click(object sender, RoutedEventArgs e)
    {
        if (!CanUpload || App.MainWindowInstance is not { } window) return;
        string relative = _remoteRelative;
        string? path = _remote?.Path;
        try
        {
            var picker = new Microsoft.Windows.Storage.Pickers.FileOpenPicker(window.AppWindow.Id);
            picker.FileTypeFilter.Add("*");
            var files = await picker.PickMultipleFilesAsync();
            if (files != null) await EnqueueUploadsAsync(files.Select(file => file.Path).ToArray(), relative, path);
        }
        catch (Exception)
        {
            _notice = LocalizationService.GetString("FileTransfer_FilePickerFailed");
            RefreshControls();
        }
    }

    private async Task EnqueueUploadsAsync(string[] paths, string? relative = null, string? absolute = null)
    {
        if (!CanUpload || _readingFiles || paths.Length == 0 || _queue is not { } queue || _pageLifetime == null) return;
        var token = _pageLifetime.Token;
        relative ??= _remoteRelative;
        absolute ??= _remote!.Path;
        _readingFiles = true;
        _notice = null;
        RefreshControls();
        try
        {
            var files = await Task.Run(() => CollectFiles(paths, relative, absolute, token), token);
            if (token.IsCancellationRequested || !ReferenceEquals(queue, _queue)) return;
            if (files.Count == 0)
                _notice = LocalizationService.GetString("FileTransfer_NoTransferableFiles");
            else
                queue.Enqueue(true, files);
            RefreshQueue();
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException)
        {
            _notice = LocalizationService.GetString("FileTransfer_SelectedFilesReadFailed");
        }
        finally
        {
            _readingFiles = false;
            if (!token.IsCancellationRequested) RefreshControls();
        }
    }

    private static List<(string Name, string Source, string Target, string DisplayTarget, long Size)> CollectFiles(
        string[] paths, string relative, string absolute, CancellationToken token)
    {
        var result = new List<(string, string, string, string, long)>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var pending = new Stack<(string Source, string Parent)>();
        foreach (var path in paths.Reverse())
            if (!string.IsNullOrWhiteSpace(path)) pending.Push((path, relative));

        char separator = absolute.Contains('\\') ? '\\' : '/';
        while (pending.TryPop(out var item))
        {
            token.ThrowIfCancellationRequested();
            var source = Path.GetFullPath(item.Source);
            var name = Path.GetFileName(source.TrimEnd(Path.DirectorySeparatorChar));
            if (!FileWorkspace.IsPortableName(name) || !seen.Add(source)) continue;
            var attributes = File.GetAttributes(source);
            if ((attributes & (FileAttributes.ReparsePoint | FileAttributes.Device)) != 0) continue;
            string target = JoinRemote(item.Parent, name);
            if ((attributes & FileAttributes.Directory) != 0)
            {
                foreach (var child in Directory.EnumerateFileSystemEntries(source))
                    pending.Push((child, target));
                continue;
            }
            string suffix = relative.Length == 0
                ? target
                : target[(relative.EndsWith('/') ? relative.Length : relative.Length + 1)..];
            string displayPath = absolute.TrimEnd('/', '\\') + separator + suffix.Replace('/', separator);
            result.Add((name, source, target, displayPath, new FileInfo(source).Length));
        }
        return result;
    }

    private string WithinRemote(string name) => JoinRemote(_remoteRelative, name);
    private static string JoinRemote(string directory, string name)
    {
        if (string.IsNullOrEmpty(directory)) return name;
        return directory.EndsWith('/') ? $"{directory}{name}" : $"{directory}/{name}";
    }
}
