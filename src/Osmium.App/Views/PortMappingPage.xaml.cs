using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Navigation;
using Osmium.App.Services;
using Osmium.Core.Models;
using Osmium.Core.Network;

namespace Osmium.App.Views;

public sealed partial class PortMappingPage : Page
{
    private sealed record Device(string Id, string Name);
    private sealed record Row(PortMappingRule Rule, ToggleSwitch Toggle, TextBlock Status);
    private readonly DispatcherQueueTimer _timer;
    private readonly List<Row> _rows = [];
    private readonly Dictionary<string, AuxSessionLease> _headlessLeases = new(StringComparer.OrdinalIgnoreCase);
    private readonly HashSet<string> _connectingDevices = new(StringComparer.OrdinalIgnoreCase);
    private Device[] _devices = [];
    private string? _selectedDevice;
    private bool _updating;
    private RemoteSessionWindow? _session;

    public PortMappingPage()
    {
        InitializeComponent();
        PageTitle.Text = LocalizationService.GetString("Nav_PortMapping");
        ConnectButton.Content = LocalizationService.GetString("PortMapping_ConnectDevice");
        AddRuleButton.Content = LocalizationService.GetString("PortMapping_AddRule");

        _timer = DispatcherQueue.CreateTimer();
        _timer.Interval = TimeSpan.FromMilliseconds(400);
        _timer.Tick += (_, _) => Refresh();
        Loaded += (_, _) => { Refresh(); _timer.Start(); };
        Unloaded += (_, _) => _timer.Stop();
    }

    protected override void OnNavigatedTo(NavigationEventArgs e)
    {
        base.OnNavigatedTo(e);
        if (e.Parameter is string devId && !string.IsNullOrWhiteSpace(devId))
        {
            _selectedDevice = DeviceIdentity.NormalizeDeviceId(devId);
        }
    }

    private static List<PortMappingRule> Rules => App.Engine.SettingsService.Settings.PortMappingRules;

    private PortMappingClient? ActiveClientFor(string? deviceId)
    {
        if (string.IsNullOrWhiteSpace(deviceId)) return null;
        string norm = DeviceIdentity.NormalizeDeviceId(deviceId);
        var win = (App.CurrentApp?.GetRemoteWindows() ?? []).FirstOrDefault(
            session => DeviceIdentity.NormalizeDeviceId(session.MappingDeviceId) == norm && session.TransferSessionReady);
        if (win?.PortMapping is { } videoClient) return videoClient;
        var activeAux = App.Engine.AuxSessionManager.TryGetActiveSession(norm);
        return activeAux is { IsDisposed: false } ? activeAux.PortMapping : null;
    }

    private void Refresh()
    {
        var sessions = App.CurrentApp?.GetRemoteWindows() ?? [];
        var accountPeers = App.Engine.AccountService.SameAccountDevices
            .Where(d => d.SupportsRemoteHost && !string.IsNullOrWhiteSpace(d.DeviceId))
            .Select(d => new Device(DeviceIdentity.NormalizeDeviceId(d.DeviceId),
                string.IsNullOrWhiteSpace(d.DeviceName) ? d.DeviceId : d.DeviceName));
        var devices = sessions.Select(session => new Device(
                DeviceIdentity.NormalizeDeviceId(session.MappingDeviceId), session.MappingDeviceName))
            .Concat(accountPeers)
            .Concat(Rules.Select(rule => new Device(DeviceIdentity.NormalizeDeviceId(rule.DeviceId), rule.DeviceId)))
            .DistinctBy(device => device.Id)
            .OrderBy(device => device.Name, StringComparer.CurrentCultureIgnoreCase).ToArray();
        if (!_devices.SequenceEqual(devices))
        {
            _devices = devices;
            _updating = true;
            DeviceSelector.ItemsSource = devices;
            DeviceSelector.DisplayMemberPath = nameof(Device.Name);
            DeviceSelector.SelectedItem = Array.Find(devices, device => device.Id == _selectedDevice)
                ?? devices.FirstOrDefault();
            _updating = false;
            SelectDevice();
        }

        _session = sessions.FirstOrDefault(session =>
            DeviceIdentity.NormalizeDeviceId(session.MappingDeviceId) == _selectedDevice && session.TransferSessionReady);
        var activeAux = _selectedDevice != null ? App.Engine.AuxSessionManager.TryGetActiveSession(_selectedDevice) : null;
        bool hasChannel = _session != null || activeAux is { IsDisposed: false };
        bool connecting = _selectedDevice != null && _connectingDevices.Contains(_selectedDevice);

        ConnectButton.Visibility = !hasChannel && _selectedDevice != null ? Visibility.Visible : Visibility.Collapsed;
        ConnectButton.IsEnabled = !connecting;
        AddRuleButton.IsEnabled = _selectedDevice != null;

        if (connecting)
        {
            ConnectionStatus.Text = LocalizationService.GetString("PortMapping_ConnectingAux");
        }
        else if (_session != null)
        {
            ConnectionStatus.Text = _session.IsDirectTransferRoute
                ? LocalizationService.GetString("PortMapping_ConnectedDirect")
                : LocalizationService.GetString("PortMapping_ConnectedRelay");
        }
        else if (activeAux is { IsDisposed: false })
        {
            ConnectionStatus.Text = activeAux.IsRelay
                ? LocalizationService.GetString("PortMapping_ConnectedRelay")
                : LocalizationService.GetString("PortMapping_ConnectedDirect");
        }
        else
        {
            ConnectionStatus.Text = LocalizationService.GetString("PortMapping_ReadyHeadless");
        }

        UpdateRows();
    }

    private void DeviceSelector_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_updating) return;
        SelectDevice();
        Refresh();
    }

    private void SelectDevice()
    {
        _selectedDevice = (DeviceSelector.SelectedItem as Device)?.Id;
        ActionStatus.Text = "";
        RenderRules();
    }

    private void RenderRules()
    {
        _rows.Clear();
        RuleList.Children.Clear();
        if (_selectedDevice == null)
        {
            RuleList.Children.Add(Label(LocalizationService.GetString("PortMapping_ConnectToAdd")));
            return;
        }

        var rules = Rules.Where(rule =>
            DeviceIdentity.NormalizeDeviceId(rule.DeviceId) == _selectedDevice).ToList();
        if (rules.Count == 0)
        {
            RuleList.Children.Add(Label(LocalizationService.GetString("PortMapping_NoRules")));
            return;
        }

        var header = MakeRuleGrid();
        Add(header, Label(LocalizationService.GetString("PortMapping_Name")), 0);
        Add(header, Label(LocalizationService.GetString("PortMapping_LocalPort")), 1);
        Add(header, Label(LocalizationService.GetString("PortMapping_TargetHostAndPort")), 2);
        Add(header, Label(LocalizationService.GetString("PortMapping_Status")), 3);
        Add(header, Label(LocalizationService.GetString("PortMapping_Actions")), 4);
        RuleList.Children.Add(header);

        foreach (var rule in rules)
        {
            var line = MakeRuleGrid();
            string protoTag = rule.Protocol == PortMappingProtocol.Udp ? "[UDP] " : "[TCP] ";
            string localDisplay = rule.IsWildcardBind ? $"0.0.0.0:{rule.LocalPort}" : rule.LocalPort.ToString();
            string address = rule.TargetAddress.Contains(':')
                ? $"[{rule.TargetAddress}]:{rule.TargetPort}"
                : $"{rule.TargetAddress}:{rule.TargetPort}";
            Add(line, Label(protoTag + rule.Name), 0);
            Add(line, Label(localDisplay), 1);
            Add(line, Label(address), 2);
            var status = Label("");
            Add(line, status, 3);

            var toggle = new ToggleSwitch
            {
                Style = (Style)Application.Current.Resources["OsmiumCompactToggleStyle"],
                OnContent = "",
                OffContent = "",
                VerticalAlignment = VerticalAlignment.Center
            };
            AutomationProperties.SetName(toggle, LocalizationService.Format("PortMapping_EnableRuleFmt", rule.Name));
            toggle.Toggled += async (_, _) => await ToggleRuleAsync(rule, toggle);
            var menu = new MenuFlyout();
            if (!string.IsNullOrWhiteSpace(rule.OpenScheme) && rule.Protocol == PortMappingProtocol.Tcp)
            {
                var openItem = new MenuFlyoutItem { Text = LocalizationService.GetString("PortMapping_OpenInBrowser") };
                openItem.Click += (_, _) => OpenRuleUrl(rule);
                menu.Items.Add(openItem);
            }
            var edit = new MenuFlyoutItem { Text = LocalizationService.GetString("PortMapping_Edit") };
            edit.Click += async (_, _) => await EditRuleAsync(rule);
            var delete = new MenuFlyoutItem { Text = LocalizationService.GetString("PortMapping_Delete") };
            delete.Click += (_, _) =>
            {
                ActiveClientFor(rule.DeviceId)?.Stop(rule.Id);
                Rules.Remove(rule);
                App.Engine.SettingsService.SaveSettings();
                RenderRules();
            };
            menu.Items.Add(edit);
            menu.Items.Add(delete);
            var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
            actions.Children.Add(toggle);
            var menuButton = new Button { Content = "⋯", Flyout = menu };
            AutomationProperties.SetName(menuButton, LocalizationService.Format("PortMapping_RuleActionsFmt", rule.Name));
            actions.Children.Add(menuButton);
            Add(line, actions, 4);
            RuleList.Children.Add(line);
            _rows.Add(new Row(rule, toggle, status));
        }
        UpdateRows();
    }

    private static void OpenRuleUrl(PortMappingRule rule)
    {
        try
        {
            string scheme = rule.OpenScheme.Trim().TrimEnd(':', '/');
            if (scheme is not ("http" or "https")) return;
            System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo
            {
                FileName = $"{scheme}://127.0.0.1:{rule.LocalPort}",
                UseShellExecute = true
            });
        }
        catch
        {
        }
    }

    private void UpdateRows()
    {
        _updating = true;
        try
        {
            var client = ActiveClientFor(_selectedDevice);
            bool busyConnecting = _selectedDevice != null && _connectingDevices.Contains(_selectedDevice);
            foreach (var row in _rows)
            {
                bool pending = client?.IsPending(row.Rule.Id) == true;
                bool enabled = client?.IsEnabled(row.Rule.Id) == true;
                row.Toggle.IsEnabled = !busyConnecting;
                row.Toggle.IsOn = pending || enabled;
                row.Status.Text = pending ? LocalizationService.GetString("PortMapping_AwaitingApproval")
                    : enabled ? LocalizationService.GetString("PortMapping_Active") : LocalizationService.GetString("PortMapping_Off");
            }
        }
        finally { _updating = false; }
    }

    private static Grid MakeRuleGrid()
    {
        var grid = new Grid { ColumnSpacing = 12 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1.1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(110) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1.2, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(95) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(125) });
        return grid;
    }

    private static TextBlock Label(string text) => new()
    {
        Text = text,
        VerticalAlignment = VerticalAlignment.Center,
        TextTrimming = TextTrimming.CharacterEllipsis
    };

    private static void Add(Grid grid, FrameworkElement element, int column)
    {
        Grid.SetColumn(element, column);
        grid.Children.Add(element);
    }

    private async Task<PortMappingClient?> EnsureClientAsync(string deviceId)
    {
        var existing = ActiveClientFor(deviceId);
        if (existing != null) return existing;

        string norm = DeviceIdentity.NormalizeDeviceId(deviceId);
        if (!_connectingDevices.Add(norm)) return null;
        Refresh();
        try
        {
            bool sameAccount = App.Engine.AccountService.FindPeerDevice(norm) != null;
            using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(25));
            var (ok, err, lease) = await App.Engine.AuxSessionManager.AcquireAsync(
                norm, accessCode: null, cts.Token, sameAccountConnect: sameAccount);
            if (!ok || lease == null)
            {
                ActionStatus.Text = string.Equals(err, P2PCoordinator.PeerUpgradeRequiredErrorCode,
                    StringComparison.OrdinalIgnoreCase)
                    ? LocalizationService.GetString("FileTransfer_PeerUpgradeRequired")
                    : err;
                return null;
            }

            if (_headlessLeases.TryGetValue(norm, out var oldLease)) oldLease.Dispose();
            _headlessLeases[norm] = lease;
            lease.Session.PortMapping.WildcardRulesStoppedByNetworkChange += stopped =>
            {
                DispatcherQueue.TryEnqueue(() =>
                {
                    ActionStatus.Text = LocalizationService.Format(
                        "PortMapping_WildcardStoppedByNetworkFmt", stopped.Count);
                    UpdateRows();
                });
            };
            return lease.Session.PortMapping;
        }
        finally
        {
            _connectingDevices.Remove(norm);
            Refresh();
        }
    }

    private async Task ToggleRuleAsync(PortMappingRule rule, ToggleSwitch toggle)
    {
        if (_updating) return;
        if (toggle.IsOn)
        {
            var client = await EnsureClientAsync(rule.DeviceId);
            if (client == null)
            {
                UpdateRows();
                return;
            }

            ActionStatus.Text = PortMappingMessages.GetError(await client.StartAsync(rule));
        }
        else
        {
            var client = ActiveClientFor(rule.DeviceId);
            client?.Stop(rule.Id);
            ActionStatus.Text = "";
            if (client != null && client.ActiveRuleCount == 0)
            {
                string norm = DeviceIdentity.NormalizeDeviceId(rule.DeviceId);
                if (_headlessLeases.Remove(norm, out var lease)) lease.Dispose();
            }
        }
        UpdateRows();
    }

    private async void ConnectButton_Click(object sender, RoutedEventArgs e)
    {
        if (_selectedDevice == null)
        {
            App.MainWindowInstance?.NavigateToRemoteConnect();
            return;
        }

        await EnsureClientAsync(_selectedDevice);
    }

    private async void AddRuleButton_Click(object sender, RoutedEventArgs e) =>
        await EditRuleAsync(null);

    private async Task EditRuleAsync(PortMappingRule? existing)
    {
        string? device = existing?.DeviceId ?? _selectedDevice;
        if (device == null) return;
        var name = new TextBox { Header = LocalizationService.GetString("PortMapping_Name"), Text = existing?.Name ?? "", MaxLength = 80 };
        var protocolCombo = new ComboBox
        {
            Header = LocalizationService.GetString("PortMapping_Protocol"),
            ItemsSource = new[] { "TCP", "UDP" },
            SelectedIndex = existing?.Protocol == PortMappingProtocol.Udp ? 1 : 0,
            HorizontalAlignment = HorizontalAlignment.Stretch
        };
        var bindCombo = new ComboBox
        {
            Header = LocalizationService.GetString("PortMapping_BindAddress"),
            ItemsSource = new[] { "127.0.0.1", "0.0.0.0" },
            SelectedIndex = existing?.IsWildcardBind == true ? 1 : 0,
            HorizontalAlignment = HorizontalAlignment.Stretch
        };
        var local = new TextBox { Header = LocalizationService.GetString("PortMapping_LocalPort"), Text = existing?.LocalPort.ToString() ?? "" };
        var target = new TextBox { Header = LocalizationService.GetString("PortMapping_TargetAddress"), Text = existing?.TargetAddress ?? "127.0.0.1" };
        var targetPort = new TextBox { Header = LocalizationService.GetString("PortMapping_TargetPort"), Text = existing?.TargetPort.ToString() ?? "" };
        var schemeCombo = new ComboBox
        {
            Header = LocalizationService.GetString("PortMapping_OpenScheme"),
            ItemsSource = new[] { "", "http", "https" },
            SelectedItem = existing?.OpenScheme ?? "",
            HorizontalAlignment = HorizontalAlignment.Stretch
        };
        var autoStart = new CheckBox
        {
            Content = LocalizationService.GetString("PortMapping_AutoStart"),
            IsChecked = existing?.AutoStart == true
        };
        var message = new TextBlock { TextWrapping = TextWrapping.Wrap };
        var fields = new StackPanel { Spacing = 10, MinWidth = 320 };
        foreach (var element in new UIElement[] { name, protocolCombo, bindCombo, local, target, targetPort, schemeCombo, autoStart, message })
            fields.Children.Add(element);
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot,
            Title = existing == null ? LocalizationService.GetString("PortMapping_AddMapping") : LocalizationService.GetString("PortMapping_EditMapping"),
            Content = new ScrollViewer { Content = fields, MaxHeight = 480 },
            PrimaryButtonText = LocalizationService.GetString("PortMapping_Save"),
            CloseButtonText = LocalizationService.GetString("Dialog_Cancel")
        };
        PortMappingRule? saved = null;
        dialog.PrimaryButtonClick += (_, args) =>
        {
            if (name.Text.Trim().Length == 0 ||
                !int.TryParse(local.Text, out int localPort) || localPort is < 1 or > 65535 ||
                !int.TryParse(targetPort.Text, out int port) || port is < 1 or > 65535 ||
                !PortMappingClient.IsTargetAddress(target.Text.Trim()))
            {
                args.Cancel = true;
                message.Text = LocalizationService.GetString("PortMapping_InvalidRule");
                return;
            }

            var proto = protocolCombo.SelectedIndex == 1 ? PortMappingProtocol.Udp : PortMappingProtocol.Tcp;
            string bind = bindCombo.SelectedIndex == 1 ? "0.0.0.0" : "127.0.0.1";
            string scheme = schemeCombo.SelectedItem as string ?? "";
            saved = new PortMappingRule(
                existing?.Id ?? Guid.NewGuid(),
                device,
                name.Text.Trim(),
                localPort,
                target.Text.Trim(),
                port,
                proto,
                bind,
                autoStart.IsChecked == true,
                scheme);
        };
        if (await dialog.ShowAsync() != ContentDialogResult.Primary || saved == null) return;
        if (existing != null)
        {
            ActiveClientFor(existing.DeviceId)?.Stop(existing.Id);
            Rules.Remove(existing);
        }
        Rules.Add(saved);
        App.Engine.SettingsService.SaveSettings();
        RenderRules();
        if (existing == null && ActiveClientFor(saved.DeviceId) is { } client)
            ActionStatus.Text = PortMappingMessages.GetError(await client.StartAsync(saved));
        UpdateRows();
    }
}
