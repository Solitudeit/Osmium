using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using Microsoft.UI.Xaml;
using Osmium.App.Services;
using Osmium.Core.Interop;
using Osmium.Core.Models;
using Osmium.Core.Network;
using Osmium.Core.Services;

namespace Osmium.App.Views;

public sealed partial class RemoteSessionWindow : Window
{
    private const uint WmClipboardUpdate = 0x031D;

    private OsmiumAuxDataDelegate? _auxDataDel;
    private OsmiumUdpTunnelDataDelegate? _udpTunnelDel;
    private AuxTransferChannel? _auxChannel;
    private PortMappingClient? _portMapping;
    private ShellAssistanceWindow? _shellAssistance;
    private FileWorkspace? _fileWorkspace;
    private FileWorkspaceQueue? _workspaceQueue;
    private ClientAuxSessionHandle? _registeredVideoAuxHandle;
    private int _uploadRoute;
    internal string MappingDeviceId => _launchArgs.TargetDeviceId;
    internal string MappingDeviceName => string.IsNullOrEmpty(_launchArgs.TargetDeviceName)
        ? _launchArgs.HostName
        : _launchArgs.TargetDeviceName;
    internal bool TransferSessionReady => !_isClosed && !_remoteSessionEnded && _clientHandle != IntPtr.Zero;
    internal PortMappingClient? PortMapping => TransferSessionReady ? _portMapping : null;
    internal bool IsDirectTransferRoute => TransferSessionReady && Volatile.Read(ref _uploadRoute) is >= 1 and <= 3;
    internal bool WorkspaceFileTransferEnabled => _fileTransferEnabled;
    internal FileWorkspace? TransferWorkspace => TransferSessionReady ? _fileWorkspace : null;
    internal FileWorkspaceQueue? TransferQueue => TransferSessionReady ? _workspaceQueue : null;
    private bool _clipboardListenerRegistered;

    private bool _sharedClipboardEnabled;
    private volatile bool _fileTransferEnabled;
    private volatile bool _hostAllowsFileTransfer = true;
    private volatile bool _hasHostFilePolicy;

    private long _lastClientWrittenClipboardSeq = -1;
    private long _lastProcessedClipboardSeq = -1;
    private byte[]? _lastSyncedClipboardHash;
    private string _latestTransferStatusText = string.Empty;
    private AuxFeatureConfig? _lastSentFeatureConfig;

    private void InitializeClipboardAndTransferDefaults()
    {
        var s = App.Engine.SettingsService.Settings;
        _sharedClipboardEnabled = _savedProfile?.SharedClipboard ?? s.EnableSharedClipboard;
        _fileTransferEnabled = _savedProfile?.FileTransfer ?? s.EnableFileTransfer;

        SharedClipboardMenuItem.IsChecked = _sharedClipboardEnabled;
        FileTransferMenuItem.IsChecked = _fileTransferEnabled;
        UpdateTransferStatusHintUi();
    }

    private void AttachClipboardListener()
    {
        if (_hwnd == IntPtr.Zero || _clipboardListenerRegistered) return;
        try
        {
            _clipboardListenerRegistered = AddClipboardFormatListener(_hwnd);
        }
        catch
        {
            _clipboardListenerRegistered = false;
        }
    }

    private void DetachClipboardListener()
    {
        if (_hwnd == IntPtr.Zero || !_clipboardListenerRegistered) return;
        try
        {
            RemoveClipboardFormatListener(_hwnd);
        }
        catch
        {
        }

        _clipboardListenerRegistered = false;
    }

    private void SetupAuxTransferChannel()
    {
        DisposeAuxTransferChannel();
        _hasHostFilePolicy = false;
        _hostAllowsFileTransfer = true;
        _lastSentFeatureConfig = null;
        Volatile.Write(ref _uploadRoute, _launchArgs.TransportRoute);
        _ = Task.Run(() => WindowsClipboardHelper.CleanupOldStagingDirs(TimeSpan.FromHours(6)));

        var channel = new AuxTransferChannel(
            isController: true,
            sendRaw: (data, len) =>
            {
                IntPtr h = Volatile.Read(ref _clientHandle);
                if (h == IntPtr.Zero || _isClosed || _remoteSessionEnded) return false;
                return NativeMethods.Osmium_ClientSendAuxData(h, data, len) != 0;
            },
            log: App.Engine.Logging,
            reliableUnderlyingTransport: _launchArgs.TransportRoute == 4 || _launchArgs.KcpEnabled);
        channel.SendUdpTunnel = (data, len) =>
        {
            IntPtr h = Volatile.Read(ref _clientHandle);
            if (h == IntPtr.Zero || _isClosed || _remoteSessionEnded) return false;
            return NativeMethods.Osmium_ClientSendUdpTunnelData(h, data, len) != 0;
        };
        channel.GetTransportRoute = () => Volatile.Read(ref _uploadRoute);

        channel.ValidateIncomingTransfer = (type, totalBytes) =>
        {
            if (type == AuxTransferType.DesktopWallpaper)
            {
                return totalBytes is > 0 and <= DeviceWallpaperStore.MaxWallpaperBytes
                    ? AuxTransferRejectReason.None
                    : AuxTransferRejectReason.TooLarge;
            }

            var s = App.Engine.SettingsService.Settings;
            if (type == AuxTransferType.ClipboardText)
            {
                if (!_sharedClipboardEnabled) return AuxTransferRejectReason.Disabled;
                long maxClip = (long)Math.Clamp(s.SharedClipboardMaxSizeMb, 1, 64) * 1024 * 1024 + 65536;
                return totalBytes <= maxClip ? AuxTransferRejectReason.None : AuxTransferRejectReason.TooLarge;
            }

            if (type == AuxTransferType.ClipboardImage)
            {
                if (!_sharedClipboardEnabled || !s.SharedClipboardSyncImages)
                    return AuxTransferRejectReason.Disabled;
                long maxClip = (long)Math.Clamp(s.SharedClipboardMaxSizeMb, 1, 64) * 1024 * 1024 + 65536;
                return totalBytes <= maxClip ? AuxTransferRejectReason.None : AuxTransferRejectReason.TooLarge;
            }

            if (type != AuxTransferType.FileBatch) return AuxTransferRejectReason.Disabled;
            if (!_fileTransferEnabled) return AuxTransferRejectReason.Disabled;

            if (s.FileTransferDirection != FileTransferDirection.Bidirectional &&
                s.FileTransferDirection != FileTransferDirection.HostToControllerOnly)
            {
                return AuxTransferRejectReason.DirectionNotAllowed;
            }

            long maxBytes = (long)Math.Clamp(s.FileTransferMaxSizeMb, 1, 4096) * 1024 * 1024 + 4L * 1024 * 1024;
            return totalBytes <= maxBytes ? AuxTransferRejectReason.None : AuxTransferRejectReason.TooLarge;
        };

        channel.ClipboardTextReceived += text =>
        {
            if (_isClosed || _remoteSessionEnded || !_sharedClipboardEnabled) return;
            _lastSyncedClipboardHash = SHA256.HashData(Encoding.UTF8.GetBytes(text));
            WindowsClipboardHelper.TrySetText(text,
                seq => Volatile.Write(ref _lastClientWrittenClipboardSeq, seq));
        };

        channel.ClipboardImageReceived += dibBytes =>
        {
            if (_isClosed || _remoteSessionEnded || !_sharedClipboardEnabled ||
                !App.Engine.SettingsService.Settings.SharedClipboardSyncImages) return;
            _lastSyncedClipboardHash = SHA256.HashData(dibBytes);
            WindowsClipboardHelper.TrySetDib(dibBytes,
                seq => Volatile.Write(ref _lastClientWrittenClipboardSeq, seq));
        };

        channel.DesktopWallpaperReceived += wallpaperBytes =>
        {
            if (_isClosed || _remoteSessionEnded) return;
            string targetId = _launchArgs.TargetDeviceId;
            if (string.IsNullOrWhiteSpace(targetId) || wallpaperBytes == null || wallpaperBytes.Length == 0) return;

            _ = Task.Run(() =>
            {
                string? savedPath = App.Engine.DeviceWallpapers.SaveWallpaper(targetId, wallpaperBytes);
                if (!string.IsNullOrEmpty(savedPath))
                {
                    App.Engine.Logging.Info(
                        $"Client cached remote desktop wallpaper for {targetId} ({wallpaperBytes.Length} bytes)");
                }
            });
        };

        channel.HostFileTransferPolicyReceived += hostAllows =>
        {
            bool prev = _hostAllowsFileTransfer;
            bool hadBefore = _hasHostFilePolicy;
            _hostAllowsFileTransfer = hostAllows;
            _hasHostFilePolicy = true;

            DispatcherQueue.TryEnqueue(() =>
            {
                if (_isClosed) return;
                UpdateTransferStatusHintUi();
                if (hostAllows && _fileTransferEnabled && (!hadBefore || !prev))
                    TriggerControllerClipboardCheck(forceClipboardSync: false, isActivationTrigger: true);
                if (!hostAllows && _fileTransferEnabled && (!hadBefore || prev))
                {
                    ShowTopToast(LocalizationService.GetString("Session_ToastHostFileTransferDisabled"));
                }
            });
        };

        channel.AttachWindowsFileClipboard(
            () => CanSendFilesToHostNow()
                ? (long)Math.Clamp(App.Engine.SettingsService.Settings.FileTransferMaxSizeMb, 1, 4096) * 1024 * 1024
                : 0,
            seq => Volatile.Write(ref _lastClientWrittenClipboardSeq, seq),
            window => window == _hwnd);

        channel.TransferProgressChanged += OnAuxTransferProgressChanged;

        _auxDataDel = (dataPtr, length) =>
        {
            if (dataPtr == IntPtr.Zero || length <= 0 || _isClosed || _remoteSessionEnded) return;
            var ch = Volatile.Read(ref _auxChannel);
            if (ch == null) return;
            byte[] copy = new byte[length];
            Marshal.Copy(dataPtr, copy, 0, length);
            ch.HandleIncomingPacket(copy);
        };
        _udpTunnelDel = (dataPtr, length) =>
        {
            if (dataPtr == IntPtr.Zero || length <= 0 || _isClosed || _remoteSessionEnded) return;
            var ch = Volatile.Read(ref _auxChannel);
            if (ch == null) return;
            byte[] copy = new byte[length];
            Marshal.Copy(dataPtr, copy, 0, length);
            ch.HandleIncomingUdpTunnelPacket(copy);
        };

        if (_launchArgs.Encrypted)
        {
            _portMapping = new PortMappingClient(channel)
            {
                PeerSupportsUdpTunnel = _launchArgs.PeerSupportsUdpTunnel
            };
            _fileWorkspace = new FileWorkspace(channel, () => IsDirectTransferRoute,
                () => _fileTransferEnabled && _hostAllowsFileTransfer &&
                    App.Engine.SettingsService.Settings.FileTransferDirection != FileTransferDirection.ControllerToHostOnly,
                () => _fileTransferEnabled && _hostAllowsFileTransfer &&
                    App.Engine.SettingsService.Settings.FileTransferDirection != FileTransferDirection.HostToControllerOnly,
                allowRelay: true);
            _workspaceQueue = new FileWorkspaceQueue(_fileWorkspace,
                App.Engine.SettingsService.Settings.ParallelFileTransfers);
            _registeredVideoAuxHandle = new ClientAuxSessionHandle(_ => { })
            {
                SessionId = _launchArgs.SessionId,
                TargetDeviceId = _launchArgs.TargetDeviceId,
                AuxChannel = channel,
                Workspace = _fileWorkspace,
                PortMapping = _portMapping,
                PeerSupportsUdpTunnel = _launchArgs.PeerSupportsUdpTunnel,
                IsHeadlessAuxOnly = false,
                GetTransportRoute = () => Volatile.Read(ref _uploadRoute)
            };
        }
        Volatile.Write(ref _auxChannel, channel);
    }

    private void StartAuxTransferAfterSessionReady()
    {
        SendAuxFeatureConfig();

        if (_registeredVideoAuxHandle != null)
        {
            App.Engine.AuxSessionManager.RegisterActiveVideoSession(
                _launchArgs.TargetDeviceId,
                _registeredVideoAuxHandle);
        }

        if (_sharedClipboardEnabled || _fileTransferEnabled)
        {
            TriggerControllerClipboardCheck(forceClipboardSync: _sharedClipboardEnabled, isActivationTrigger: true);
        }
    }

    private void DisposeAuxTransferChannel()
    {
        var regHandle = Interlocked.Exchange(ref _registeredVideoAuxHandle, null);
        if (regHandle != null)
        {
            regHandle.Dispose();
            _ = App.Engine.AuxSessionManager.UnregisterActiveVideoSessionAsync(_launchArgs.TargetDeviceId, regHandle);
        }
        var shell = Interlocked.Exchange(ref _shellAssistance, null);
        if (shell != null)
        {
            if (DispatcherQueue.HasThreadAccess) shell.Close();
            else DispatcherQueue.TryEnqueue(shell.Close);
        }
        Interlocked.Exchange(ref _portMapping, null)?.Dispose();
        Interlocked.Exchange(ref _workspaceQueue, null)?.Dispose();
        Interlocked.Exchange(ref _fileWorkspace, null)?.Dispose();
        var ch = Interlocked.Exchange(ref _auxChannel, null);
        if (ch != null)
        {
            ch.TransferProgressChanged -= OnAuxTransferProgressChanged;
            ch.Dispose();
        }
    }

    private void OpenShellAssistance_Click(object sender, RoutedEventArgs args)
    {
        if (PortMapping is not { } mapping) return;
        if (_shellAssistance is { } open)
        {
            open.Activate();
            return;
        }
        var window = new ShellAssistanceWindow(mapping, _launchArgs.TargetDeviceId);
        _shellAssistance = window;
        window.Closed += (_, _) => Interlocked.CompareExchange(ref _shellAssistance, null, window);
        window.Activate();
    }

    private void SendAuxFeatureConfig(bool force = true)
    {
        var ch = Volatile.Read(ref _auxChannel);
        if (ch == null || _isClosed || _remoteSessionEnded) return;

        var s = App.Engine.SettingsService.Settings;
        var cfg = new AuxFeatureConfig(
            SharedClipboardEnabled: _sharedClipboardEnabled,
            FileTransferEnabled: _fileTransferEnabled,
            FileTransferDirection: s.FileTransferDirection,
            MaxFileTransferMb: Math.Clamp(s.FileTransferMaxSizeMb, 1, 4096),
            MaxClipboardMb: Math.Clamp(s.SharedClipboardMaxSizeMb, 1, 64));

        if (!force && Equals(_lastSentFeatureConfig, cfg)) return;
        _lastSentFeatureConfig = cfg;
        ch.SendFeatureConfig(cfg);
    }

    private void SharedClipboardMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (_isUpdatingUi) return;
        _sharedClipboardEnabled = SharedClipboardMenuItem.IsChecked;

        var s = App.Engine.SettingsService.Settings;
        s.EnableSharedClipboard = _sharedClipboardEnabled;
        SaveSessionProfile();

        SendAuxFeatureConfig();
        UpdateTransferStatusHintUi();

        if (_sharedClipboardEnabled)
        {
            _lastSyncedClipboardHash = null;
            ShowTopToast(LocalizationService.GetString("Session_ToastSharedClipboardOn"));
            TriggerControllerClipboardCheck(forceClipboardSync: true, isActivationTrigger: false);
        }
        else
        {
            ShowTopToast(LocalizationService.GetString("Session_ToastSharedClipboardOff"));
        }
    }

    private void FileTransferMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (_isUpdatingUi) return;
        _fileTransferEnabled = FileTransferMenuItem.IsChecked;

        var s = App.Engine.SettingsService.Settings;
        s.EnableFileTransfer = _fileTransferEnabled;
        SaveSessionProfile();

        SendAuxFeatureConfig();
        UpdateTransferStatusHintUi();

        if (_fileTransferEnabled)
        {
            if (_hasHostFilePolicy && !_hostAllowsFileTransfer)
            {
                ShowTopToast(LocalizationService.GetString("Session_ToastHostFileTransferDisabled"));
            }
            else
            {
                ShowTopToast(LocalizationService.GetString("Session_ToastFileTransferOn"));
                TriggerControllerClipboardCheck(forceClipboardSync: false, isActivationTrigger: true);
            }
        }
        else
        {
            var channel = Volatile.Read(ref _auxChannel);
            channel?.CancelAllFileTransfers();
            if (channel != null) _ = Task.Run(() => channel.PublishWindowsFileClipboard());
            _latestTransferStatusText = string.Empty;
            UpdateTransferStatusHintUi();
            ShowTopToast(LocalizationService.GetString("Session_ToastFileTransferOff"));
        }
    }

    private void OnLocalClipboardUpdated()
    {
        if (_isClosed || _remoteSessionEnded) return;
        if (!_sharedClipboardEnabled && !_fileTransferEnabled) return;
        TriggerControllerClipboardCheck(forceClipboardSync: false, isActivationTrigger: false);
    }

    private void OnSessionWindowActivatedForClipboard()
    {
        if (_isClosed || _remoteSessionEnded) return;

        SendAuxFeatureConfig(force: false);


        if (_sharedClipboardEnabled || _fileTransferEnabled)
        {
            TriggerControllerClipboardCheck(forceClipboardSync: false, isActivationTrigger: true);
        }
    }

    private bool CanSendFilesToHostNow()
    {
        if (_isClosed || _remoteSessionEnded || !_fileTransferEnabled ||
            !_hasHostFilePolicy || !_hostAllowsFileTransfer) return false;
        var dir = App.Engine.SettingsService.Settings.FileTransferDirection;
        return dir == FileTransferDirection.Bidirectional || dir == FileTransferDirection.ControllerToHostOnly;
    }

    internal void EnableWorkspaceFileTransfer()
    {
        if (_fileTransferEnabled || TransferWorkspace == null) return;
        _fileTransferEnabled = true;
        FileTransferMenuItem.IsChecked = true;
        SendAuxFeatureConfig();
        UpdateTransferStatusHintUi();
    }

    private void TriggerControllerClipboardCheck(bool forceClipboardSync, bool isActivationTrigger)
    {
        var ch = Volatile.Read(ref _auxChannel);
        if (ch == null || _isClosed || _remoteSessionEnded) return;

        _ = Task.Run(() =>
        {
            if (_isClosed || _remoteSessionEnded) return;

            uint seq = WindowsClipboardHelper.GetSequenceNumber();
            long writtenSeq = Volatile.Read(ref _lastClientWrittenClipboardSeq);
            if (writtenSeq >= 0 && seq == (uint)writtenSeq) return;

            long prevProcessed = Volatile.Read(ref _lastProcessedClipboardSeq);
            if (!forceClipboardSync && !isActivationTrigger && prevProcessed >= 0 && seq == (uint)prevProcessed)
                return;


            if (ch.PublishWindowsFileClipboard())
            {
                Volatile.Write(ref _lastProcessedClipboardSeq, seq);
                return;
            }


            if (!_sharedClipboardEnabled) return;
            Volatile.Write(ref _lastProcessedClipboardSeq, seq);

            var settings = App.Engine.SettingsService.Settings;
            long maxClipBytes = (long)Math.Clamp(settings.SharedClipboardMaxSizeMb, 1, 64) * 1024 * 1024;

            if (WindowsClipboardHelper.HasUnicodeText() && WindowsClipboardHelper.TryReadText(out string text) &&
                text.Length > 0)
            {
                byte[] utf8 = Encoding.UTF8.GetBytes(text);
                byte[] hash = SHA256.HashData(utf8);
                if (!forceClipboardSync && _lastSyncedClipboardHash != null &&
                    hash.AsSpan().SequenceEqual(_lastSyncedClipboardHash))
                {
                    return;
                }

                _lastSyncedClipboardHash = hash;
                ch.SendClipboardText(text, maxClipBytes);
                return;
            }

            if (settings.SharedClipboardSyncImages && WindowsClipboardHelper.HasDibImage())
            {
                if (WindowsClipboardHelper.TryReadDib(64 * 1024 * 1024, out byte[] dibBytes))
                {
                    byte[] hash = SHA256.HashData(dibBytes);
                    if (!forceClipboardSync && _lastSyncedClipboardHash != null &&
                        hash.AsSpan().SequenceEqual(_lastSyncedClipboardHash))
                    {
                        return;
                    }

                    _lastSyncedClipboardHash = hash;
                    ch.SendClipboardImageDib(dibBytes, maxClipBytes);
                }
            }
        });
    }

    private void OnAuxTransferProgressChanged(AuxTransferProgress p)
    {
        if (_isClosed || _remoteSessionEnded) return;

        DispatcherQueue.TryEnqueue(() =>
        {
            if (_isClosed || _remoteSessionEnded) return;

            if (p.TransferType is AuxTransferType.ClipboardText or AuxTransferType.ClipboardImage)
            {
                if (p.State == AuxTransferState.Rejected && p.RejectReason == AuxTransferRejectReason.TooLarge)
                {
                    int maxMb = Math.Clamp(App.Engine.SettingsService.Settings.SharedClipboardMaxSizeMb, 1, 64);
                    ShowTopToast(LocalizationService.Format("Session_ToastClipboardTooLargeFmt", maxMb));
                }

                return;
            }

            if (p.TransferType != AuxTransferType.FileBatch || !_fileTransferEnabled) return;

            int pct = p.TotalBytes > 0
                ? Math.Clamp((int)Math.Round(p.TransferredBytes * 100.0 / p.TotalBytes), 0, 100)
                : 100;
            string name = string.IsNullOrWhiteSpace(p.SummaryName) ? $"{p.ItemCount}" : p.SummaryName;

            switch (p.State)
            {
                case AuxTransferState.Started:
                case AuxTransferState.Progress:
                    string status = p.IsOutgoing
                        ? LocalizationService.Format("Session_FileSendingFmt", name, pct)
                        : LocalizationService.Format("Session_FileReceivingFmt", name, pct);
                    if (status == _latestTransferStatusText) return;
                    _latestTransferStatusText = status;
                    ShowTopToast(status, persistent: true);
                    break;

                case AuxTransferState.Completed:
                    _latestTransferStatusText = string.Empty;
                    ShowTopToast(p.IsOutgoing
                        ? LocalizationService.Format("Session_FileSentFmt", p.ItemCount)
                        : LocalizationService.Format(p.PasteReplayed
                            ? "Session_FileReceivedFmt"
                            : "Session_FileReceivedReadyFmt", p.ItemCount));
                    break;

                case AuxTransferState.Rejected:
                    ClearFileTransferStatus();
                    if (p.RejectReason == AuxTransferRejectReason.TooLarge)
                    {
                        int maxMb = Math.Clamp(App.Engine.SettingsService.Settings.FileTransferMaxSizeMb, 1, 4096);
                        ShowTopToast(LocalizationService.Format("Session_ToastFileTooLargeFmt", maxMb));
                    }
                    else if (p.RejectReason == AuxTransferRejectReason.Disabled)
                    {
                        ShowTopToast(LocalizationService.GetString("Session_ToastHostFileTransferDisabled"));
                    }
                    else if (p.RejectReason == AuxTransferRejectReason.DirectionNotAllowed)
                    {
                        ShowTopToast(LocalizationService.GetString("Session_ToastFileDirectionBlocked"));
                    }

                    break;

                case AuxTransferState.Failed:
                    _latestTransferStatusText = string.Empty;
                    ShowTopToast(LocalizationService.GetString("Session_ToastFileTransferFailed"));
                    break;

                case AuxTransferState.Cancelled:
                    ClearFileTransferStatus();
                    break;
            }

            UpdateTransferStatusHintUi();
        });
    }

    private void ClearFileTransferStatus()
    {
        if (_latestTransferStatusText.Length > 0 && TopToastText.Text == _latestTransferStatusText)
            HideTopToastAnimated();
        _latestTransferStatusText = string.Empty;
    }

    private void UpdateTransferStatusHintUi()
    {
        if (TransferStatusMenuItem == null) return;

        if (!string.IsNullOrEmpty(_latestTransferStatusText))
        {
            TransferStatusMenuItem.Text = _latestTransferStatusText;
            TransferStatusMenuItem.Visibility = Visibility.Visible;
        }
        else if (_fileTransferEnabled && _hasHostFilePolicy && !_hostAllowsFileTransfer)
        {
            TransferStatusMenuItem.Text = LocalizationService.GetString("Session_ToastHostFileTransferDisabled");
            TransferStatusMenuItem.Visibility = Visibility.Visible;
        }
        else
        {
            TransferStatusMenuItem.Text = string.Empty;
            TransferStatusMenuItem.Visibility = Visibility.Collapsed;
        }
    }
}
