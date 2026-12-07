import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:osmium_mobile/core/constants/osmium_constants.dart';
import 'package:osmium_mobile/core/i18n/osmium_l10n.dart';
import 'package:osmium_mobile/core/models/account_models.dart';
import 'package:osmium_mobile/core/models/device_identity.dart';
import 'package:osmium_mobile/core/models/osmium_settings.dart';
import 'package:osmium_mobile/core/theme/osmium_motion.dart';
import 'package:osmium_mobile/core/theme/osmium_theme.dart';
import 'package:osmium_mobile/services/permissions/file_permission_service.dart';
import 'package:osmium_mobile/services/signaling/signaling_client.dart';
import 'package:osmium_mobile/services/update/mobile_update_service.dart';
import 'package:osmium_mobile/state/app_controller.dart';
import 'package:osmium_mobile/ui/auth/captcha_webview_page.dart';
import 'package:osmium_mobile/ui/auth/login_page.dart';
import 'package:osmium_mobile/ui/auth/qr_scanner_page.dart';
import 'package:osmium_mobile/ui/shared/home_widgets.dart';
import 'package:osmium_mobile/ui/shared/update_dialog.dart';
import 'package:osmium_mobile/ui/widgets/osmium_dock_scope.dart';
import 'package:osmium_mobile/ui/widgets/osmium_motion_widgets.dart';
import 'package:osmium_mobile/ui/widgets/social_brand_icons.dart';

class MeTab extends ConsumerStatefulWidget {
  const MeTab({super.key, required this.bottomInset});

  final double bottomInset;

  @override
  ConsumerState<MeTab> createState() => _MeTabState();
}

class _MeTabState extends ConsumerState<MeTab> {
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _serverUrlCtrl = TextEditingController();
  final TextEditingController _nicknameCtrl = TextEditingController();
  final TextEditingController _emailPasswordCtrl = TextEditingController();
  final TextEditingController _currentEmailCtrl = TextEditingController();
  final TextEditingController _newEmailCtrl = TextEditingController();
  final TextEditingController _emailCodeCtrl = TextEditingController();
  final TextEditingController _setPwdConfirmEmailCtrl = TextEditingController();
  final TextEditingController _setPwdCodeCtrl = TextEditingController();
  final TextEditingController _setPwdNewCtrl = TextEditingController();
  final TextEditingController _setPwdConfirmCtrl = TextEditingController();
  final TextEditingController _keyNameCtrl = TextEditingController();
  final TextEditingController _keyConfirmEmailCtrl = TextEditingController();
  final TextEditingController _keyOtpCtrl = TextEditingController();
  final TextEditingController _recPwdCtrl = TextEditingController();
  final TextEditingController _recCurrentEmailCtrl = TextEditingController();
  final TextEditingController _recNewEmailCtrl = TextEditingController();
  final TextEditingController _recOtpCtrl = TextEditingController();

  bool _scrolled = false;
  bool _accountMenuExpanded = false;
  bool _avatarBusy = false;
  String? _accountError;
  String? _accountSuccess;
  Timer? _accountSuccessTimer;

  bool _oauthBindBusy = false;
  bool _oauthBindDialogVisible = false;
  bool _oauthBindPolling = false;
  String _oauthBindProvider = '';
  OAuthStartData? _oauthBindSession;
  Timer? _oauthBindPollTimer;
  StreamSubscription<String>? _oauthBindDeepLinkSub;

  bool _oauthUnbindVisible = false;
  bool _oauthUnbindSubmitting = false;
  String _oauthUnbindProvider = '';

  bool _nameVisible = false;
  bool _serverUrlVisible = false;
  String? _serverUrlError;
  bool _logoutVisible = false;

  bool _nicknameVisible = false;
  bool _nicknameSubmitting = false;
  String? _nicknameError;

  bool _emailVisible = false;
  bool _emailSubmitting = false;
  bool _emailSendingCode = false;
  bool _obscureEmailPassword = true;
  int _emailCodeCooldown = 0;
  Timer? _emailCooldownTimer;
  String? _emailError;

  bool _setPwdVisible = false;
  bool _setPwdSubmitting = false;
  bool _setPwdSendingCode = false;
  bool _obscureSetPwd = true;
  bool _obscureSetPwdConfirm = true;
  int _setPwdCodeCooldown = 0;
  Timer? _setPwdCooldownTimer;
  String? _setPwdError;

  bool _loginKeysVisible = false;
  bool _loginKeysLoading = false;
  List<LoginKeyItemDto> _loginKeys = const [];
  int _loginKeysMax = 10;
  String? _loginKeysError;
  final Set<String> _deletingKeyIds = <String>{};

  bool _createKeyVisible = false;
  bool _createKeySubmitting = false;
  bool _createKeySendingCode = false;
  int _createKeyCooldown = 0;
  Timer? _createKeyCooldownTimer;
  String? _createKeyError;

  bool _createdKeyVisible = false;
  String _createdKeyValue = '';
  bool _createdKeyCopied = false;

  bool _recEmailVisible = false;
  bool _recEmailRemoveMode = false;
  bool _recEmailSubmitting = false;
  bool _recEmailSendingCode = false;
  bool _obscureRecPwd = true;
  int _recEmailCooldown = 0;
  Timer? _recEmailCooldownTimer;
  String? _recEmailError;

  bool _copied = false;
  bool _checkingUpdate = false;
  String? _updateCheckResult;
  Timer? _copiedTimer;
  ValueNotifier<bool>? _dockHidden;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _dockHidden = OsmiumDockScope.maybeOf(context);
  }

  static const _resolutions = <(String, int, int)>[
    ('720p', 1280, 720),
    ('1080p', 1920, 1080),
    ('2K', 2560, 1440),
    ('4K', 3840, 2160),
    ('5K', 5120, 2880),
    ('8K', 7680, 4320),
  ];

  static const _fpsList = OsmiumConstants.fpsPresets;
  static const _bitratesStandard = <int>[
    6000,
    12000,
    20000,
    35000,
    50000,
    80000,
    100000,
    150000,
  ];
  static const _bitratesUnlocked = <int>[
    6000,
    12000,
    20000,
    35000,
    50000,
    80000,
    100000,
    150000,
    250000,
    350000,
    500000,
  ];

  @override
  void dispose() {
    _dockHidden?.value = false;
    _stopOAuthBindPolling(cancelRemote: true);
    _accountSuccessTimer?.cancel();
    _copiedTimer?.cancel();
    _emailCooldownTimer?.cancel();
    _setPwdCooldownTimer?.cancel();
    _createKeyCooldownTimer?.cancel();
    _recEmailCooldownTimer?.cancel();
    _nameCtrl.dispose();
    _serverUrlCtrl.dispose();
    _nicknameCtrl.dispose();
    _emailPasswordCtrl.dispose();
    _currentEmailCtrl.dispose();
    _newEmailCtrl.dispose();
    _emailCodeCtrl.dispose();
    _setPwdConfirmEmailCtrl.dispose();
    _setPwdCodeCtrl.dispose();
    _setPwdNewCtrl.dispose();
    _setPwdConfirmCtrl.dispose();
    _keyNameCtrl.dispose();
    _keyConfirmEmailCtrl.dispose();
    _keyOtpCtrl.dispose();
    _recPwdCtrl.dispose();
    _recCurrentEmailCtrl.dispose();
    _recNewEmailCtrl.dispose();
    _recOtpCtrl.dispose();
    super.dispose();
  }

  void _syncDock() {
    _dockHidden?.value =
        _nameVisible ||
        _serverUrlVisible ||
        _logoutVisible ||
        _nicknameVisible ||
        _emailVisible ||
        _setPwdVisible ||
        _loginKeysVisible ||
        _createKeyVisible ||
        _createdKeyVisible ||
        _recEmailVisible ||
        _oauthBindDialogVisible ||
        _oauthUnbindVisible;
  }

  Future<void> _openLogin() async {
    await Navigator.of(context)
        .push<bool>(MaterialPageRoute(builder: (_) => const LoginPage()));
  }

  void _update(OsmiumSettings next) {
    OsmiumHaptics.selection();
    ref.read(appControllerProvider).updateSettings(next);
  }

  void _copyDeviceCode(String code) {
    Clipboard.setData(ClipboardData(text: code));
    OsmiumHaptics.selection();
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  void _toggleAccountMenu() {
    OsmiumHaptics.selection();
    final nextExpanded = !_accountMenuExpanded;
    setState(() {
      _accountMenuExpanded = nextExpanded;
      if (!_accountMenuExpanded) {
        _accountError = null;
        _accountSuccess = null;
      }
    });
    if (nextExpanded) {
      final app = ref.read(appControllerProvider);
      if (app.isLoggedIn && app.oauthBindings == null) {
        unawaited(app.refreshOAuthBindings());
      }
    }
  }

  String _oauthProviderLabel(String provider) {
    switch (provider) {
      case 'google':
        return 'Google';
      case 'qq':
        return 'QQ';
      case 'wechat':
        return context.l10n.wechat;
      default:
        return provider;
    }
  }

  Future<void> _checkForUpdate() async {
    if (_checkingUpdate) return;
    setState(() => _checkingUpdate = true);
    final bridge = ref.read(platformBridgeProvider);
    MobileUpdate? update;
    try {
      final baseUrl = ref.read(accountServiceProvider).apiBaseUrl;
      final installed = await bridge.getAppVersionCode();
      if (installed == null) throw StateError('Missing installed version');
      update = await MobileUpdateService.check(
        installed,
        baseUrl: baseUrl,
        isIos: Platform.isIOS,
      );
    } catch (error) {
      if (mounted) {
        setState(() {
          _checkingUpdate = false;
          _updateCheckResult = error is IosUpdateUnavailable
              ? context.l10n.thisServerHasnTPublishedAnIosBuildYet
              : context.l10n.checkFailedPleaseTryAgain;
        });
      }
      return;
    }
    if (!mounted) return;
    setState(() {
      _checkingUpdate = false;
      _updateCheckResult = update == null
          ? context.l10n.youReOnTheLatestVersion
          : OsmiumI18n.current.newVersionAvailable(update.version);
    });
    if (update == null) return;
    final download = update.downloadUri;
    if (await showMobileUpdateDialog(context, update) && download != null) {
      final opened = await bridge.openExternalUrl(download.toString());
      if (!opened && mounted) {
        setState(() => _updateCheckResult = context.l10n.unableToOpenTheDownloadLink);
      }
    }
  }

  void _showAccountSuccess(String message) {
    _accountSuccessTimer?.cancel();
    setState(() {
      _accountError = null;
      _accountSuccess = message;
    });
    _accountSuccessTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) {
        setState(() => _accountSuccess = null);
      }
    });
  }

  void _stopOAuthBindPolling({required bool cancelRemote}) {
    _oauthBindPollTimer?.cancel();
    _oauthBindPollTimer = null;
    _oauthBindDeepLinkSub?.cancel();
    _oauthBindDeepLinkSub = null;
    _oauthBindPolling = false;
    final sess = _oauthBindSession;
    _oauthBindSession = null;
    if (cancelRemote && sess != null) {
      unawaited(
        ref
            .read(accountServiceProvider)
            .cancelOAuthLogin(state: sess.state, pollSecret: sess.pollSecret),
      );
    }
  }

  void _cancelOAuthBindFlow() {
    _stopOAuthBindPolling(cancelRemote: true);
    if (mounted) {
      setState(() {
        _oauthBindDialogVisible = false;
        _oauthBindBusy = false;
      });
      _syncDock();
    }
  }

  void _handleOAuthBindingTap(String provider) {
    if (_oauthBindBusy || _oauthUnbindSubmitting) return;
    final app = ref.read(appControllerProvider);
    final acct = app.account;
    final bindings = app.oauthBindings;
    if (!app.isLoggedIn ||
        acct == null ||
        acct.locked ||
        !app.isProfileComplete ||
        bindings == null) {
      return;
    }
    if (bindings.isBound(provider)) {
      _openOAuthUnbindDialog(provider);
    } else if (bindings.isAvailable(provider)) {
      unawaited(_startOAuthBind(provider));
    }
  }

  Future<void> _startOAuthBind(String provider) async {
    if (_oauthBindBusy) return;
    OsmiumHaptics.selection();
    setState(() {
      _oauthBindBusy = true;
      _oauthBindProvider = provider;
      _accountError = null;
      _accountSuccess = null;
    });

    final res = await ref.read(appControllerProvider).startOAuthBind(provider);
    if (!mounted) return;
    if (!res.ok || res.data == null || res.data!.authorizeUrl.isEmpty) {
      setState(() {
        _oauthBindBusy = false;
        _accountError = res.message.isNotEmpty ? res.message : context.l10n.couldnTStartLinkingPleaseTryAgain;
      });
      return;
    }

    final session = res.data!;
    _stopOAuthBindPolling(cancelRemote: false);
    _oauthBindSession = session;

    final bridge = ref.read(platformBridgeProvider);
    final opened = await bridge.openExternalUrl(session.authorizeUrl);
    if (!mounted) return;
    if (!opened) {
      _stopOAuthBindPolling(cancelRemote: true);
      setState(() {
        _oauthBindBusy = false;
        _accountError = context.l10n.couldnTOpenTheBrowserCheckYourDefaultBrowserSett;
      });
      return;
    }

    setState(() {
      _oauthBindDialogVisible = true;
    });
    _syncDock();

    _oauthBindDeepLinkSub = bridge.deepLinks.listen((link) {
      if (link.toLowerCase().startsWith('osmium://oauth-done')) {
        unawaited(_pollOAuthBindOnce());
      }
    });

    final intervalMs = session.pollIntervalMs.clamp(1000, 3000);
    _oauthBindPollTimer = Timer.periodic(
      Duration(milliseconds: intervalMs),
      (_) => unawaited(_pollOAuthBindOnce()),
    );
  }

  Future<void> _pollOAuthBindOnce() async {
    final session = _oauthBindSession;
    if (session == null || _oauthBindPolling || !mounted) return;
    _oauthBindPolling = true;
    try {
      final accountSvc = ref.read(accountServiceProvider);
      final res = await accountSvc.pollOAuthStatus(
        pollUrl: session.pollUrl,
        pollSecret: session.pollSecret,
      );
      if (!mounted || _oauthBindSession?.state != session.state) return;

      if (res.ok && res.data != null) {
        if (res.data!.state == 'completed' && res.data!.bound) {
          _stopOAuthBindPolling(cancelRemote: false);
          final label = _oauthProviderLabel(_oauthBindProvider);
          await ref.read(appControllerProvider).refreshOAuthBindings();
          if (!mounted) return;
          setState(() {
            _oauthBindDialogVisible = false;
            _oauthBindBusy = false;
          });
          _syncDock();
          OsmiumHaptics.confirm();
          _showAccountSuccess(
            OsmiumI18n.current.linkedProviderAccount(label),
          );
        }
        return;
      }

      if (res.httpStatusCode > 0) {
        _stopOAuthBindPolling(cancelRemote: false);
        unawaited(ref.read(appControllerProvider).refreshOAuthBindings());
        setState(() {
          _oauthBindDialogVisible = false;
          _oauthBindBusy = false;
          _accountError = res.message.isNotEmpty ? res.message : context.l10n.accountLinkingWasnTCompletedPleaseTryAgain;
        });
        _syncDock();
      }
    } finally {
      _oauthBindPolling = false;
    }
  }

  void _openOAuthUnbindDialog(String provider) {
    OsmiumHaptics.selection();
    setState(() {
      _oauthUnbindProvider = provider;
      _oauthUnbindSubmitting = false;
      _oauthUnbindVisible = true;
    });
    _syncDock();
  }

  void _dismissOAuthUnbindDialog() {
    if (!_oauthUnbindVisible || _oauthUnbindSubmitting) return;
    setState(() {
      _oauthUnbindVisible = false;
    });
    _syncDock();
  }

  Future<void> _confirmOAuthUnbind() async {
    if (_oauthUnbindSubmitting) return;
    final provider = _oauthUnbindProvider;
    final label = _oauthProviderLabel(provider);
    setState(() => _oauthUnbindSubmitting = true);
    try {
      final res = await ref
          .read(appControllerProvider)
          .unbindOAuthProvider(provider);
      if (!mounted) return;
      setState(() {
        _oauthUnbindSubmitting = false;
        _oauthUnbindVisible = false;
      });
      _syncDock();
      if (res.ok) {
        OsmiumHaptics.confirm();
        _showAccountSuccess(OsmiumI18n.current.unlinkedProviderAccount(label));
      } else {
        setState(
          () => _accountError = res.message.isNotEmpty ? res.message : context.l10n.couldnTUnlinkTheAccount,
        );
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _oauthUnbindSubmitting = false;
          _oauthUnbindVisible = false;
          _accountError = context.l10n.couldnTUnlinkTheAccount;
        });
        _syncDock();
      }
    }
  }

  Future<void> _pickAndUploadAvatar() async {
    if (_avatarBusy) return;
    if (!ref.read(appControllerProvider).isProfileComplete) return;
    OsmiumHaptics.selection();
    setState(() {
      _avatarBusy = true;
      _accountError = null;
    });
    try {
      await FilePermissionService.ensureImagePickerAccess(
        platformBridge: ref.read(platformBridgeProvider),
      );
      if (!mounted) return;
      final result = await FilePicker.platform.pickFiles(
        type: FileType.image,
        withData: true,
      );
      if (!mounted || result == null || result.files.isEmpty) return;

      final picked = result.files.first;
      Uint8List? rawBytes = picked.bytes;
      if ((rawBytes == null || rawBytes.isEmpty) &&
          picked.path != null &&
          picked.path!.isNotEmpty) {
        rawBytes = await File(picked.path!).readAsBytes();
      }
      if (rawBytes == null || rawBytes.isEmpty) {
        if (mounted) setState(() => _accountError = context.l10n.couldnTReadTheSelectedImage);
        return;
      }

      final dataUri = await ref
          .read(platformBridgeProvider)
          .compressAvatar(rawBytes);
      if (!mounted) return;
      if (dataUri == null || dataUri.isEmpty) {
        setState(() => _accountError = context.l10n.imageProcessingFailedTryADifferentImage);
        return;
      }

      final res = await ref
          .read(appControllerProvider)
          .updateAccountProfile(avatarData: dataUri);
      if (!mounted) return;
      if (res.ok) {
        OsmiumHaptics.confirm();
        setState(() {
          _accountError = null;
          _accountMenuExpanded = false;
        });
      } else {
        setState(
          () => _accountError = res.message.isNotEmpty ? res.message : context.l10n.couldnTUpdateTheAvatar,
        );
      }
    } catch (_) {
      if (mounted) setState(() => _accountError = context.l10n.avatarUploadFailed);
    } finally {
      if (mounted) setState(() => _avatarBusy = false);
    }
  }

  Future<void> _clearAvatar() async {
    if (_avatarBusy) return;
    if (!ref.read(appControllerProvider).isProfileComplete) return;
    OsmiumHaptics.confirm();
    setState(() {
      _avatarBusy = true;
      _accountError = null;
    });
    try {
      final res = await ref
          .read(appControllerProvider)
          .updateAccountProfile(clearAvatar: true);
      if (!mounted) return;
      if (res.ok) {
        setState(() {
          _accountError = null;
          _accountMenuExpanded = false;
        });
      } else {
        setState(
          () => _accountError = res.message.isNotEmpty ? res.message : context.l10n.couldnTRemoveTheAvatar,
        );
      }
    } finally {
      if (mounted) setState(() => _avatarBusy = false);
    }
  }

  void _openNicknameDialog(String currentName) {
    if (!ref.read(appControllerProvider).isProfileComplete) return;
    OsmiumHaptics.selection();
    _nicknameCtrl.text = currentName;
    _nicknameCtrl.selection = TextSelection(
      baseOffset: 0,
      extentOffset: currentName.length,
    );
    setState(() {
      _accountMenuExpanded = false;
      _nicknameError = null;
      _nicknameVisible = true;
    });
    _syncDock();
  }

  void _dismissNicknameDialog() {
    if (!_nicknameVisible) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _nicknameVisible = false;
      _nicknameSubmitting = false;
      _nicknameError = null;
    });
    _syncDock();
  }

  Future<void> _saveNickname() async {
    if (_nicknameSubmitting) return;
    final trimmed = _nicknameCtrl.text.trim();
    if (trimmed.isEmpty) {
      setState(() => _nicknameError = context.l10n.enterADisplayName);
      return;
    }
    setState(() {
      _nicknameSubmitting = true;
      _nicknameError = null;
    });
    try {
      final res = await ref
          .read(appControllerProvider)
          .updateAccountProfile(username: trimmed);
      if (!mounted) return;
      if (res.ok) {
        OsmiumHaptics.confirm();
        _dismissNicknameDialog();
      } else {
        setState(
          () =>
              _nicknameError = res.message.isNotEmpty ? res.message : context.l10n.couldnTChangeTheDisplayName,
        );
      }
    } finally {
      if (mounted) setState(() => _nicknameSubmitting = false);
    }
  }

  void _openChangeEmailDialog() {
    final acct = ref.read(appControllerProvider).account;
    if (acct != null && acct.hasEmail && !acct.hasPassword) return;
    OsmiumHaptics.selection();
    _emailPasswordCtrl.clear();
    _currentEmailCtrl.clear();
    _newEmailCtrl.clear();
    _emailCodeCtrl.clear();
    setState(() {
      _accountMenuExpanded = false;
      _emailError = null;
      _obscureEmailPassword = true;
      _emailVisible = true;
    });
    _syncDock();
  }

  void _dismissChangeEmailDialog() {
    if (!_emailVisible) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _emailVisible = false;
      _emailSubmitting = false;
      _emailSendingCode = false;
      _emailError = null;
    });
    _syncDock();
  }

  void _startEmailCooldown() {
    _emailCooldownTimer?.cancel();
    setState(() => _emailCodeCooldown = 60);
    _emailCooldownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_emailCodeCooldown <= 1) {
        timer.cancel();
        setState(() => _emailCodeCooldown = 0);
      } else {
        setState(() => _emailCodeCooldown -= 1);
      }
    });
  }

  Future<void> _sendChangeEmailCode() async {
    if (_emailSendingCode || _emailCodeCooldown > 0) return;
    final app = ref.read(appControllerProvider);
    final acct = app.account;
    final isAddEmail = acct != null && !acct.hasEmail && !acct.hasPassword;
    final password = isAddEmail ? null : _emailPasswordCtrl.text;
    final currentEmail = isAddEmail ? null : _currentEmailCtrl.text.trim();
    final newEmail = _newEmailCtrl.text.trim();
    if (!isAddEmail && (password == null || password.isEmpty)) {
      setState(() => _emailError = context.l10n.enterYourCurrentPassword);
      return;
    }
    if (!isAddEmail &&
        (currentEmail == null ||
            currentEmail.isEmpty ||
            !currentEmail.contains('@'))) {
      setState(() => _emailError = context.l10n.enterYourCurrentFullEmail);
      return;
    }
    if (newEmail.isEmpty || !newEmail.contains('@')) {
      setState(() => _emailError = isAddEmail ? context.l10n.enterAValidEmailAddress : context.l10n.enterAValidNewEmail);
      return;
    }
    setState(() {
      _emailSendingCode = true;
      _emailError = null;
    });
    try {
      final res = await app.startChangeEmailSendCode(
        password: password,
        currentEmail: currentEmail,
        newEmail: newEmail,
      );
      if (!mounted) return;
      if (res.needsCaptcha && res.challenge != null) {
        final verified = await Navigator.of(context).push<Map<String, dynamic>>(
          MaterialPageRoute(
            builder: (_) => CaptchaWebViewPage(
              challenge: res.challenge!,
              accountService: ref.read(accountServiceProvider),
            ),
          ),
        );
        if (!mounted) return;
        if (verified != null) {
          _startEmailCooldown();
        }
        return;
      }
      if (res.ok) {
        _startEmailCooldown();
      } else {
        setState(
          () => _emailError = res.message.isNotEmpty ? res.message : context.l10n.couldnTSend,
        );
      }
    } finally {
      if (mounted) setState(() => _emailSendingCode = false);
    }
  }

  Future<void> _confirmChangeEmail() async {
    if (_emailSubmitting) return;
    final app = ref.read(appControllerProvider);
    final acct = app.account;
    final isAddEmail = acct != null && !acct.hasEmail && !acct.hasPassword;
    final password = isAddEmail ? null : _emailPasswordCtrl.text;
    final newEmail = _newEmailCtrl.text.trim();
    final code = _emailCodeCtrl.text.trim();
    if (!isAddEmail && (password == null || password.isEmpty)) {
      setState(() => _emailError = context.l10n.enterYourCurrentPassword);
      return;
    }
    if (newEmail.isEmpty || !newEmail.contains('@')) {
      setState(() => _emailError = isAddEmail ? context.l10n.enterAValidEmailAddress : context.l10n.enterAValidNewEmail);
      return;
    }
    if (code.isEmpty) {
      setState(() => _emailError = context.l10n.enterTheCode);
      return;
    }
    setState(() {
      _emailSubmitting = true;
      _emailError = null;
    });
    try {
      final res = await app.confirmChangeEmail(
        password: password,
        newEmail: newEmail,
        code: code,
      );
      if (!mounted) return;
      if (res.ok) {
        OsmiumHaptics.confirm();
        _dismissChangeEmailDialog();
      } else {
        setState(
          () => _emailError = res.message.isNotEmpty
              ? res.message
              : (isAddEmail ? context.l10n.couldnTBindTheEmail : context.l10n.couldnTChangeTheEmail),
        );
      }
    } finally {
      if (mounted) setState(() => _emailSubmitting = false);
    }
  }

  void _openSetPasswordDialog() {
    final acct = ref.read(appControllerProvider).account;
    if (acct == null || !acct.hasEmail || acct.hasPassword) return;
    OsmiumHaptics.selection();
    _setPwdConfirmEmailCtrl.clear();
    _setPwdCodeCtrl.clear();
    _setPwdNewCtrl.clear();
    _setPwdConfirmCtrl.clear();
    setState(() {
      _accountMenuExpanded = false;
      _setPwdError = null;
      _obscureSetPwd = true;
      _obscureSetPwdConfirm = true;
      _setPwdVisible = true;
    });
    _syncDock();
  }

  void _dismissSetPasswordDialog() {
    if (!_setPwdVisible) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _setPwdVisible = false;
      _setPwdSubmitting = false;
      _setPwdSendingCode = false;
      _setPwdError = null;
    });
    _syncDock();
  }

  void _startSetPwdCooldown() {
    _setPwdCooldownTimer?.cancel();
    setState(() => _setPwdCodeCooldown = 60);
    _setPwdCooldownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_setPwdCodeCooldown <= 1) {
        timer.cancel();
        setState(() => _setPwdCodeCooldown = 0);
      } else {
        setState(() => _setPwdCodeCooldown -= 1);
      }
    });
  }

  Future<void> _sendSetPasswordCode() async {
    if (_setPwdSendingCode || _setPwdCodeCooldown > 0) return;
    final confirmEmail = _setPwdConfirmEmailCtrl.text.trim();
    if (confirmEmail.isEmpty || !confirmEmail.contains('@')) {
      setState(() => _setPwdError = context.l10n.enterYourFullEmail);
      return;
    }
    setState(() {
      _setPwdSendingCode = true;
      _setPwdError = null;
    });
    try {
      final res = await ref
          .read(appControllerProvider)
          .startSetPasswordSendCode(confirmEmail: confirmEmail);
      if (!mounted) return;
      if (res.needsCaptcha && res.challenge != null) {
        final verified = await Navigator.of(context).push<Map<String, dynamic>>(
          MaterialPageRoute(
            builder: (_) => CaptchaWebViewPage(
              challenge: res.challenge!,
              accountService: ref.read(accountServiceProvider),
            ),
          ),
        );
        if (!mounted) return;
        if (verified != null) {
          _startSetPwdCooldown();
        }
        return;
      }
      if (res.ok) {
        _startSetPwdCooldown();
      } else {
        setState(
          () => _setPwdError = res.message.isNotEmpty ? res.message : context.l10n.couldnTSend,
        );
      }
    } finally {
      if (mounted) setState(() => _setPwdSendingCode = false);
    }
  }

  Future<void> _confirmSetPassword() async {
    if (_setPwdSubmitting) return;
    final code = _setPwdCodeCtrl.text.trim();
    final newPwd = _setPwdNewCtrl.text;
    final confirmPwd = _setPwdConfirmCtrl.text;
    if (code.length != 6) {
      setState(() => _setPwdError = context.l10n.enterThe6DigitEmailCode);
      return;
    }
    if (newPwd.length < 8 || newPwd.length > 128) {
      setState(() => _setPwdError = context.l10n.passwordMustBe8To128Characters);
      return;
    }
    if (newPwd != confirmPwd) {
      setState(() => _setPwdError = context.l10n.thePasswordsDonTMatch);
      return;
    }
    setState(() {
      _setPwdSubmitting = true;
      _setPwdError = null;
    });
    try {
      final res = await ref
          .read(appControllerProvider)
          .confirmSetPassword(code: code, newPassword: newPwd);
      if (!mounted) return;
      if (res.ok) {
        OsmiumHaptics.confirm();
        _dismissSetPasswordDialog();
      } else {
        setState(
          () => _setPwdError = res.message.isNotEmpty ? res.message : context.l10n.couldnTSetThePassword,
        );
      }
    } finally {
      if (mounted) setState(() => _setPwdSubmitting = false);
    }
  }

  String _formatKeyTime(int rawTs) {
    if (rawTs <= 0) return '';
    final ms = rawTs > 100000000000 ? rawTs : rawTs * 1000;
    final dt = DateTime.fromMillisecondsSinceEpoch(ms).toLocal();
    String pad2(int v) => v.toString().padLeft(2, '0');
    return '${dt.year}-${pad2(dt.month)}-${pad2(dt.day)}';
  }

  void _openLoginKeysDialog() {
    final app = ref.read(appControllerProvider);
    final acct = app.account;
    if (!app.isLoggedIn || acct == null || acct.locked) return;
    OsmiumHaptics.selection();
    setState(() {
      _accountMenuExpanded = false;
      _loginKeysError = null;
      _loginKeysVisible = true;
    });
    _syncDock();
    unawaited(_reloadLoginKeys());
  }

  void _dismissLoginKeysDialog() {
    if (!_loginKeysVisible) return;
    setState(() {
      _loginKeysVisible = false;
      _loginKeysError = null;
    });
    _syncDock();
  }

  Future<void> _reloadLoginKeys() async {
    if (!mounted) return;
    setState(() {
      _loginKeysLoading = true;
      _loginKeysError = null;
    });
    try {
      final res = await ref.read(accountServiceProvider).fetchLoginKeys();
      if (!mounted) return;
      if (res.ok && res.data != null) {
        setState(() {
          _loginKeys = res.data!.keys;
          _loginKeysMax = res.data!.maxKeys;
        });
      } else {
        setState(
          () => _loginKeysError = res.message.isNotEmpty
              ? res.message
              : context.l10n.couldnTGetTheLoginKey,
        );
      }
    } finally {
      if (mounted) setState(() => _loginKeysLoading = false);
    }
  }

  Future<void> _deleteLoginKey(String id) async {
    if (_deletingKeyIds.contains(id)) return;
    OsmiumHaptics.confirm();
    setState(() {
      _deletingKeyIds.add(id);
      _loginKeysError = null;
    });
    try {
      final res = await ref.read(accountServiceProvider).deleteLoginKey(id);
      if (!mounted) return;
      if (res.ok) {
        setState(() {
          _loginKeys = _loginKeys.where((k) => k.id != id).toList();
        });
      } else {
        setState(
          () => _loginKeysError = res.message.isNotEmpty
              ? res.message
              : context.l10n.couldnTRemoveTheLoginKey,
        );
      }
    } finally {
      if (mounted) {
        setState(() => _deletingKeyIds.remove(id));
      }
    }
  }

  void _openCreateLoginKeyDialog() {
    final acct = ref.read(appControllerProvider).account;
    if (acct == null || !acct.hasEmail) {
      setState(() => _loginKeysError = context.l10n.bindAnEmailBeforeCreatingALoginKey);
      return;
    }
    OsmiumHaptics.selection();
    _keyNameCtrl.clear();
    _keyConfirmEmailCtrl.clear();
    _keyOtpCtrl.clear();
    setState(() {
      _loginKeysVisible = false;
      _createKeyError = null;
      _createKeySubmitting = false;
      _createKeyVisible = true;
    });
    _syncDock();
  }

  void _dismissCreateLoginKeyDialog() {
    if (!_createKeyVisible || _createKeySubmitting) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _createKeyVisible = false;
      _createKeyError = null;
      _loginKeysVisible = true;
    });
    _syncDock();
  }

  void _startCreateKeyCooldown() {
    _createKeyCooldownTimer?.cancel();
    setState(() => _createKeyCooldown = 60);
    _createKeyCooldownTimer = Timer.periodic(const Duration(seconds: 1), (
      timer,
    ) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_createKeyCooldown <= 1) {
        timer.cancel();
        setState(() => _createKeyCooldown = 0);
      } else {
        setState(() => _createKeyCooldown -= 1);
      }
    });
  }

  Future<void> _sendCreateLoginKeyCode() async {
    if (_createKeySendingCode || _createKeyCooldown > 0) return;
    final confirmEmail = _keyConfirmEmailCtrl.text.trim();
    if (confirmEmail.isEmpty || !confirmEmail.contains('@')) {
      setState(() => _createKeyError = context.l10n.enterYourFullEmail);
      return;
    }
    setState(() {
      _createKeySendingCode = true;
      _createKeyError = null;
    });
    try {
      final accountSvc = ref.read(accountServiceProvider);
      final res = await accountSvc.startCreateLoginKeySendCode(
        confirmEmail: confirmEmail,
      );
      if (!mounted) return;
      if (res.needsCaptcha && res.challenge != null) {
        final verified = await Navigator.of(context).push<Map<String, dynamic>>(
          MaterialPageRoute(
            builder: (_) => CaptchaWebViewPage(
              challenge: res.challenge!,
              accountService: accountSvc,
            ),
          ),
        );
        if (!mounted) return;
        if (verified != null) {
          _startCreateKeyCooldown();
        }
        return;
      }
      if (res.ok) {
        _startCreateKeyCooldown();
      } else {
        setState(
          () => _createKeyError = res.message.isNotEmpty
              ? res.message
              : context.l10n.couldnTSendTheCode,
        );
      }
    } finally {
      if (mounted) setState(() => _createKeySendingCode = false);
    }
  }

  Future<void> _confirmCreateLoginKey() async {
    if (_createKeySubmitting) return;
    final code = _keyOtpCtrl.text.trim();
    if (code.length != 6) {
      setState(() => _createKeyError = context.l10n.enterThe6DigitEmailCode);
      return;
    }
    final name = _keyNameCtrl.text.trim();
    OsmiumHaptics.confirm();
    setState(() {
      _createKeySubmitting = true;
      _createKeyError = null;
    });
    try {
      final res = await ref
          .read(accountServiceProvider)
          .createLoginKey(code: code, name: name.isEmpty ? context.l10n.loginKey : name);
      if (!mounted) return;
      if (res.ok && res.data != null && res.data!.loginKey.isNotEmpty) {
        FocusScope.of(context).unfocus();
        setState(() {
          _createKeyVisible = false;
          _createdKeyValue = res.data!.loginKey;
          _createdKeyCopied = false;
          _createdKeyVisible = true;
        });
        _syncDock();
        unawaited(_reloadLoginKeys());
      } else {
        setState(
          () => _createKeyError = res.message.isNotEmpty
              ? res.message
              : context.l10n.couldnTCreateTheLoginKey,
        );
      }
    } finally {
      if (mounted) setState(() => _createKeySubmitting = false);
    }
  }

  void _copyCreatedLoginKey() {
    if (_createdKeyValue.isEmpty) return;
    Clipboard.setData(ClipboardData(text: _createdKeyValue));
    OsmiumHaptics.selection();
    setState(() => _createdKeyCopied = true);
  }

  void _dismissCreatedLoginKeyDialog() {
    if (!_createdKeyVisible) return;
    setState(() {
      _createdKeyVisible = false;
      _createdKeyValue = '';
      _createdKeyCopied = false;
      _loginKeysVisible = true;
    });
    _syncDock();
  }

  void _openRecoveryEmailDialog() {
    final app = ref.read(appControllerProvider);
    final acct = app.account;
    if (!app.isLoggedIn || acct == null || acct.locked || !app.isProfileComplete) {
      return;
    }
    OsmiumHaptics.selection();
    _recPwdCtrl.clear();
    _recCurrentEmailCtrl.clear();
    _recNewEmailCtrl.clear();
    _recOtpCtrl.clear();
    setState(() {
      _accountMenuExpanded = false;
      _recEmailRemoveMode = false;
      _recEmailError = null;
      _obscureRecPwd = true;
      _recEmailSubmitting = false;
      _recEmailSendingCode = false;
      _recEmailVisible = true;
    });
    _syncDock();
  }

  void _dismissRecoveryEmailDialog() {
    if (!_recEmailVisible || _recEmailSubmitting || _recEmailSendingCode) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _recEmailVisible = false;
      _recEmailError = null;
    });
    _syncDock();
  }

  void _startRecEmailCooldown() {
    _recEmailCooldownTimer?.cancel();
    setState(() => _recEmailCooldown = 60);
    _recEmailCooldownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_recEmailCooldown <= 1) {
        timer.cancel();
        setState(() => _recEmailCooldown = 0);
      } else {
        setState(() => _recEmailCooldown -= 1);
      }
    });
  }

  Future<void> _sendRecoveryEmailCode() async {
    if (_recEmailSendingCode || _recEmailCooldown > 0) return;
    final pwd = _recPwdCtrl.text;
    final curEmail = _recCurrentEmailCtrl.text.trim();
    final recEmail = _recNewEmailCtrl.text.trim();
    if (pwd.length < 8) {
      setState(() => _recEmailError = context.l10n.enterYourCurrentPassword2);
      return;
    }
    if (curEmail.isEmpty || !curEmail.contains('@')) {
      setState(() => _recEmailError = context.l10n.enterYourCurrentFullEmail);
      return;
    }
    if (!_recEmailRemoveMode && (recEmail.isEmpty || !recEmail.contains('@'))) {
      setState(() => _recEmailError = context.l10n.enterAValidRecoveryEmailAddress);
      return;
    }
    setState(() {
      _recEmailSendingCode = true;
      _recEmailError = null;
    });
    try {
      final app = ref.read(appControllerProvider);
      final res = _recEmailRemoveMode
          ? await app.startRemoveRecoveryEmailSendCode(
              password: pwd,
              confirmEmail: curEmail,
            )
          : await app.startBindRecoveryEmailSendCode(
              password: pwd,
              currentEmail: curEmail,
              recoveryEmail: recEmail,
            );
      if (!mounted) return;
      if (res.needsCaptcha && res.challenge != null) {
        final verified = await Navigator.of(context).push<Map<String, dynamic>>(
          MaterialPageRoute(
            builder: (_) => CaptchaWebViewPage(
              challenge: res.challenge!,
              accountService: ref.read(accountServiceProvider),
            ),
          ),
        );
        if (!mounted) return;
        if (verified != null) {
          _startRecEmailCooldown();
        }
        return;
      }
      if (res.ok) {
        _startRecEmailCooldown();
      } else {
        setState(
          () => _recEmailError = res.message.isNotEmpty ? res.message : context.l10n.couldnTSend,
        );
      }
    } finally {
      if (mounted) setState(() => _recEmailSendingCode = false);
    }
  }

  Future<void> _confirmRecoveryEmail() async {
    if (_recEmailSubmitting) return;
    final pwd = _recPwdCtrl.text;
    final recEmail = _recNewEmailCtrl.text.trim();
    final code = _recOtpCtrl.text.trim();
    if (pwd.length < 8) {
      setState(() => _recEmailError = context.l10n.enterYourCurrentPassword2);
      return;
    }
    if (!_recEmailRemoveMode && (recEmail.isEmpty || !recEmail.contains('@'))) {
      setState(() => _recEmailError = context.l10n.enterAValidRecoveryEmailAddress);
      return;
    }
    if (code.length != 6) {
      setState(() => _recEmailError = context.l10n.enterThe6DigitEmailCode);
      return;
    }
    setState(() {
      _recEmailSubmitting = true;
      _recEmailError = null;
    });
    try {
      final app = ref.read(appControllerProvider);
      final res = _recEmailRemoveMode
          ? await app.confirmRemoveRecoveryEmail(password: pwd, code: code)
          : await app.confirmBindRecoveryEmail(
              password: pwd,
              recoveryEmail: recEmail,
              code: code,
            );
      if (!mounted) return;
      if (res.ok) {
        OsmiumHaptics.confirm();
        _dismissRecoveryEmailDialog();
        _showAccountSuccess(_recEmailRemoveMode ? context.l10n.recoveryEmailRemoved : context.l10n.recoveryEmailUpdated);
      } else {
        setState(
          () => _recEmailError = res.message.isNotEmpty ? res.message : context.l10n.operationFailed,
        );
      }
    } finally {
      if (mounted) setState(() => _recEmailSubmitting = false);
    }
  }

  void _editSelfName(String currentName) {
    _nameCtrl.text = currentName;
    _nameCtrl.selection = TextSelection(
      baseOffset: 0,
      extentOffset: currentName.length,
    );
    setState(() => _nameVisible = true);
    _syncDock();
  }

  void _dismissSelfName() {
    if (!_nameVisible) return;
    FocusScope.of(context).unfocus();
    setState(() => _nameVisible = false);
    _syncDock();
  }

  Future<void> _saveSelfName() async {
    final trimmed = _nameCtrl.text.trim();
    _dismissSelfName();
    if (trimmed.isNotEmpty) {
      await ref.read(appControllerProvider).renameSelf(trimmed);
    }
  }

  void _openServerUrl(String currentOverride) {
    OsmiumHaptics.selection();
    _serverUrlCtrl.text = currentOverride;
    setState(() {
      _serverUrlError = null;
      _serverUrlVisible = true;
    });
    _syncDock();
  }

  void _dismissServerUrl() {
    if (!_serverUrlVisible) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _serverUrlVisible = false;
      _serverUrlError = null;
    });
    _syncDock();
  }

  Future<void> _resetServerUrl() async {
    OsmiumHaptics.confirm();
    _dismissServerUrl();
    final app = ref.read(appControllerProvider);
    await app.updateSettings(
      app.settings.copyWith(signalingServerOverride: ''),
    );
  }

  Future<void> _saveServerUrl() async {
    final raw = _serverUrlCtrl.text.trim();
    if (!SignalingClient.isValidServerOverride(raw)) {
      setState(() => _serverUrlError = context.l10n.enterAValidServerAddressOrLeaveItEmptyForTheOffi);
      return;
    }
    OsmiumHaptics.confirm();
    _dismissServerUrl();
    final app = ref.read(appControllerProvider);
    await app.updateSettings(
      app.settings.copyWith(
        signalingServerOverride: SignalingClient.normalizeServerOverride(raw),
      ),
    );
  }

  void _confirmLogout() {
    OsmiumHaptics.confirm();
    setState(() => _logoutVisible = true);
    _syncDock();
  }

  void _closeLogout() {
    if (!_logoutVisible) return;
    setState(() => _logoutVisible = false);
    _syncDock();
  }

  Future<void> _logout() async {
    _closeLogout();
    _stopOAuthBindPolling(cancelRemote: true);
    _accountSuccessTimer?.cancel();
    setState(() {
      _accountMenuExpanded = false;
      _accountError = null;
      _accountSuccess = null;
      _loginKeys = [];
      _loginKeysError = null;
    });
    await ref.read(appControllerProvider).logout();
  }

  int _resolutionIndex(OsmiumSettings s) {
    final idx = _resolutions.indexWhere(
      (r) => r.$2 == s.desiredWidth && r.$3 == s.desiredHeight,
    );
    return idx >= 0 ? idx : 1;
  }

  @override
  Widget build(BuildContext context) {
    final app = ref.watch(appControllerProvider);
    final s = app.settings;
    final codecLabels = [
      context.l10n.auto,
      'H.264',
      'HEVC',
      if (!Platform.isIOS || ref.read(osmiumEngineProvider).supportsAv1) 'AV1',
    ];
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;
    final topPad = MediaQuery.paddingOf(context).top;
    final headerHeight = topPad + OsmiumTopHeader.barHeight;
    final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
    final scrollBottom = keyboardInset > 0 ? 20.0 : widget.bottomInset + 24;

    return MiuixScaffold(
      content: (_) {
        return Stack(
          children: [
            Padding(
              padding: EdgeInsets.only(bottom: keyboardInset),
              child: NotificationListener<ScrollNotification>(
                onNotification: (n) {
                  if (n.metrics.axis == Axis.vertical) {
                    final next = n.metrics.pixels > 4;
                    if (next != _scrolled) {
                      setState(() => _scrolled = next);
                    }
                  }
                  return false;
                },
                child: MiuixPullToRefresh(
                  isRefreshing: false,
                  onRefresh: () async {
                    if (app.isLoggedIn) {
                      await app.refreshAccountProfile();
                    }
                  },
                  color: colors.primary,
                  contentPadding: EdgeInsets.only(top: headerHeight + 14),
                  refreshTexts: [context.l10n.pullToRefresh, context.l10n.releaseToRefresh, context.l10n.refreshing, context.l10n.refreshed],
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final hPad = responsiveHorizontalPadding(
                        constraints.maxWidth,
                      );
                      return ListView(
                        keyboardDismissBehavior:
                            ScrollViewKeyboardDismissBehavior.onDrag,
                        physics: const AlwaysScrollableScrollPhysics(
                          parent: BouncingScrollPhysics(),
                        ),
                        padding: EdgeInsets.fromLTRB(
                          hPad,
                          headerHeight + 8,
                          hPad,
                          scrollBottom,
                        ),
                        children: [
                          _AccountHeroCard(
                            app: app,
                            expanded: _accountMenuExpanded,
                            avatarBusy: _avatarBusy,
                            oauthBindBusy: _oauthBindBusy,
                            errorText: _accountError,
                            successText: _accountSuccess,
                            onLogin: _openLogin,
                            onToggleExpand: _toggleAccountMenu,
                            onPickAvatar: _pickAndUploadAvatar,
                            onClearAvatar: _clearAvatar,
                            onEditNickname: () => _openNicknameDialog(
                              app.account?.username ?? '',
                            ),
                            onChangeEmail: _openChangeEmailDialog,
                            onManageRecoveryEmail: _openRecoveryEmailDialog,
                            onSetPassword: _openSetPasswordDialog,
                            onManageLoginKeys: _openLoginKeysDialog,
                            onTapOAuthBinding: _handleOAuthBindingTap,
                          ),
                          OsmiumSectionHeader(context.l10n.thisDevice),
                          OsmiumSurfaceCard(
                            child: Column(
                              children: [
                                MiuixArrowPreference(
                                  title: context.l10n.thisDeviceSCode,
                                  startAction: const OsmiumPrefIcon(
                                    Icons.tag_rounded,
                                  ),
                                  endActions: [
                                    Flexible(
                                      child: Text(
                                        DeviceIdentity.formatDeviceId(
                                          app.identity.deviceId,
                                        ),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: OsmiumTheme.monoStyle(
                                          fontSize: 14,
                                          color: colors.onSurfaceVariantSummary,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    OsmiumCopyMorph(
                                      copied: _copied,
                                      color: _copied
                                          ? colors.primary
                                          : colors.onSurfaceVariantSummary,
                                    ),
                                  ],
                                  onClick: () =>
                                      _copyDeviceCode(app.identity.deviceId),
                                ),
                                const OsmiumCardDivider(),
                                MiuixArrowPreference(
                                  title: context.l10n.thisDeviceSName,
                                  startAction: const OsmiumPrefIcon(
                                    Icons.badge_outlined,
                                  ),
                                  endActions: [
                                    Flexible(
                                      child: MiuixText(
                                        app.identity.deviceName,
                                        style: theme.textStyles.body2,
                                        color: colors.onSurfaceVariantSummary,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  ],
                                  onClick: () =>
                                      _editSelfName(app.identity.deviceName),
                                ),
                              ],
                            ),
                          ),
                          OsmiumSectionHeader(context.l10n.control),
                          OsmiumSurfaceCard(
                            child: Column(
                              children: [
                                MiuixOverlayDropdownPreference(
                                  title: context.l10n.defaultControlMode,
                                  startAction: OsmiumPrefIcon(
                                    Icons.touch_app_outlined,
                                  ),
                                  items: [context.l10n.screenTouch2, context.l10n.precisionMouse],
                                  selectedIndex:
                                      s.controlMode == ControlMode.directTouch
                                      ? 0
                                      : 1,
                                  onSelectedIndexChange: (i) {
                                    _update(
                                      s.copyWith(
                                        controlMode: i == 0
                                            ? ControlMode.directTouch
                                            : ControlMode.precisionMouse,
                                      ),
                                    );
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: context.l10n.precisionMagnifier,
                                  startAction: const OsmiumPrefIcon(
                                    Icons.zoom_in_rounded,
                                  ),
                                  value: s.precisionMagnifierEnabled,
                                  onChanged: (v) => _update(
                                    s.copyWith(precisionMagnifierEnabled: v),
                                  ),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: context.l10n.precisionMouseBottomBar,
                                  startAction: const OsmiumPrefIcon(
                                    Icons.mouse_outlined,
                                  ),
                                  value: s.precisionDockEnabled,
                                  onChanged: (v) => _update(
                                    s.copyWith(precisionDockEnabled: v),
                                  ),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: context.l10n.pinchToZoom,
                                  startAction: const OsmiumPrefIcon(
                                    Icons.pinch_outlined,
                                  ),
                                  value: s.pinchZoomEnabled,
                                  onChanged: (v) =>
                                      _update(s.copyWith(pinchZoomEnabled: v)),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: context.l10n.autoShowKeyboard,
                                  startAction: const OsmiumPrefIcon(
                                    Icons.keyboard_alt_outlined,
                                  ),
                                  value: s.autoShowIme,
                                  onChanged: (v) =>
                                      _update(s.copyWith(autoShowIme: v)),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: context.l10n.haptics,
                                  startAction: const OsmiumPrefIcon(
                                    Icons.vibration_rounded,
                                  ),
                                  value: s.enableHaptics,
                                  onChanged: (v) =>
                                      _update(s.copyWith(enableHaptics: v)),
                                ),
                              ],
                            ),
                          ),
                          OsmiumSectionHeader(context.l10n.picturePerformance),
                          OsmiumSurfaceCard(
                            child: Column(
                              children: [
                                MiuixOverlayDropdownPreference(
                                  title: context.l10n.maxStreamResolution,
                                  startAction: const OsmiumPrefIcon(
                                    Icons.aspect_ratio_rounded,
                                  ),
                                  items: _resolutions.map((r) => r.$1).toList(),
                                  selectedIndex: _resolutionIndex(s),
                                  onSelectedIndexChange: (i) {
                                    final res = _resolutions[i];
                                    _update(
                                      s.copyWith(
                                        desiredWidth: res.$2,
                                        desiredHeight: res.$3,
                                      ),
                                    );
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixOverlayDropdownPreference(
                                  title: context.l10n.frameRate,
                                  startAction: const OsmiumPrefIcon(
                                    Icons.speed_rounded,
                                  ),
                                  items: _fpsList.map((f) => '$f FPS').toList(),
                                  selectedIndex: _fpsList
                                      .indexOf(s.desiredFps)
                                      .clamp(0, _fpsList.length - 1),
                                  onSelectedIndexChange: (i) {
                                    _update(
                                      s.copyWith(desiredFps: _fpsList[i]),
                                    );
                                  },
                                ),
                                const OsmiumCardDivider(),
                                Builder(
                                  builder: (_) {
                                    final options = s.unlockBitrate
                                        ? _bitratesUnlocked
                                        : _bitratesStandard;
                                    final bitrate = s.desiredBitrateKbps.clamp(
                                      2000,
                                      s.maxBitrateKbps,
                                    );
                                    final list = s.autoBitrate ||
                                            options.contains(bitrate)
                                        ? options
                                        : ([...options, bitrate]..sort());
                                    return MiuixOverlayDropdownPreference(
                                      title: context.l10n.bitrate,
                                      startAction: const OsmiumPrefIcon(
                                        Icons.data_usage_rounded,
                                      ),
                                      items: [
                                        context.l10n.auto,
                                        ...list.map((b) => '${b ~/ 1000} Mbps'),
                                      ],
                                      selectedIndex: s.autoBitrate
                                          ? 0
                                          : list.indexOf(bitrate) + 1,
                                      onSelectedIndexChange: (i) {
                                        _update(
                                          i == 0
                                              ? s.copyWith(autoBitrate: true)
                                              : s.copyWith(
                                                  autoBitrate: false,
                                                  desiredBitrateKbps:
                                                      list[i - 1],
                                                ),
                                        );
                                      },
                                    );
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: context.l10n.unlockHighBitrateCap500Mbps,
                                  summary: context.l10n.str150MbpsByDefaultUpTo500MbpsWhenEnabled,
                                  startAction: const OsmiumPrefIcon(
                                    Icons.speed_rounded,
                                  ),
                                  value: s.unlockBitrate,
                                  onChanged: (v) => _update(
                                    s.copyWith(
                                      unlockBitrate: v,
                                      desiredBitrateKbps: v
                                          ? s.desiredBitrateKbps
                                          : s.desiredBitrateKbps.clamp(
                                              2000,
                                              OsmiumSettings
                                                  .defaultMaxBitrateKbps,
                                            ),
                                    ),
                                  ),
                                ),
                                const OsmiumCardDivider(),
                                MiuixOverlayDropdownPreference(
                                  title: context.l10n.codec,
                                  startAction: const OsmiumPrefIcon(
                                    Icons.memory_rounded,
                                  ),
                                  items: codecLabels,
                                  selectedIndex: s.codecPref.index.clamp(
                                    0,
                                    codecLabels.length - 1,
                                  ),
                                  onSelectedIndexChange: (i) {
                                    _update(
                                      s.copyWith(
                                        codecPref: VideoCodecPref.values[i],
                                      ),
                                    );
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: 'HDR',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.brightness_high_rounded,
                                  ),
                                  value: s.enableHdr,
                                  onChanged: (v) =>
                                      _update(s.copyWith(enableHdr: v)),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: 'YUV 4:4:4',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.gradient_rounded,
                                  ),
                                  value: s.enableYuv444,
                                  onChanged: (v) =>
                                      _update(s.copyWith(enableYuv444: v)),
                                ),
                              ],
                            ),
                          ),
                          OsmiumSectionHeader(context.l10n.audioTransfer2),
                          OsmiumSurfaceCard(
                            child: Column(
                              children: [
                                MiuixSwitchPreference(
                                  title: context.l10n.remoteAudio,
                                  startAction: OsmiumPrefIcon(
                                    Icons.volume_up_rounded,
                                  ),
                                  value: s.enableAudio,
                                  onChanged: (v) =>
                                      _update(s.copyWith(enableAudio: v)),
                                ),
                                OsmiumCardDivider(),
                                MiuixOverlayDropdownPreference(
                                  title: context.l10n.connectionMode,
                                  summary: context.l10n.appliesToConnectionsStartedHerePunchOnlyAndDirec,
                                  startAction: OsmiumPrefIcon(
                                    Icons.cloud_outlined,
                                  ),
                                  items: [
                                    context.l10n.auto,
                                    context.l10n.punchOnly,
                                    context.l10n.directOnly,
                                    context.l10n.relayOnly,
                                  ],
                                  selectedIndex: s.connectionMode.index,
                                  onSelectedIndexChange: (i) => _update(
                                    s.copyWith(
                                      connectionMode:
                                          RemoteConnectionMode.values[i],
                                    ),
                                  ),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: context.l10n.conservativePunching,
                                  summary: context.l10n.turnOnWhenTheRouterDropsOrStuttersLowersP2pProbe,
                                  startAction: const OsmiumPrefIcon(
                                    Icons.shield_outlined,
                                  ),
                                  value: s.conservativeNatPunch,
                                  onChanged: (v) => _update(
                                    s.copyWith(conservativeNatPunch: v),
                                  ),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: context.l10n.clipboardSync,
                                  startAction: const OsmiumPrefIcon(
                                    Icons.content_paste_rounded,
                                  ),
                                  value: s.sharedClipboardEnabled,
                                  onChanged: (v) => _update(
                                    s.copyWith(sharedClipboardEnabled: v),
                                  ),
                                ),
                                const OsmiumCardDivider(),
                                MiuixArrowPreference(
                                  title: context.l10n.serverAddress,
                                  summary: s.signalingServerOverride.isEmpty
                                      ? context.l10n.defaultOfficialServer
                                      : s.signalingServerOverride,
                                  startAction: const OsmiumPrefIcon(
                                    Icons.dns_rounded,
                                  ),
                                  onClick: () =>
                                      _openServerUrl(s.signalingServerOverride),
                                ),
                              ],
                            ),
                          ),
                          OsmiumSectionHeader(context.l10n.securityAppearance),
                          OsmiumSurfaceCard(
                            child: Column(
                              children: [
                                MiuixSwitchPreference(
                                  title: context.l10n.endToEndEncryption,
                                  startAction: const OsmiumPrefIcon(
                                    Icons.lock_rounded,
                                  ),
                                  value: s.enableEncryption,
                                  onChanged: (v) =>
                                      _update(s.copyWith(enableEncryption: v)),
                                ),
                                const OsmiumCardDivider(),
                                MiuixOverlayDropdownPreference(
                                  title: context.l10n.performanceOverlay,
                                  startAction: const OsmiumPrefIcon(
                                    Icons.monitor_heart_outlined,
                                  ),
                                  items: [
                                    context.l10n.off,
                                    context.l10n.compact,
                                    context.l10n.standard,
                                    context.l10n.detailed,
                                  ],
                                  selectedIndex: s.osdLevel.index,
                                  onSelectedIndexChange: (i) {
                                    _update(
                                      s.copyWith(osdLevel: OsdLevel.values[i]),
                                    );
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixOverlayDropdownPreference(
                                  title: context.l10n.settingsLanguage,
                                  startAction: const OsmiumPrefIcon(
                                    Icons.translate_rounded,
                                  ),
                                  items: [
                                    context.l10n.languageSystem,
                                    context.l10n.languageChinese,
                                    context.l10n.languageEnglish,
                                  ],
                                  selectedIndex:
                                      s.languagePreference == AppLanguage.zh
                                      ? 1
                                      : (s.languagePreference == AppLanguage.en
                                            ? 2
                                            : 0),
                                  onSelectedIndexChange: (i) {
                                    final language = switch (i) {
                                      1 => AppLanguage.zh,
                                      2 => AppLanguage.en,
                                      _ => AppLanguage.system,
                                    };
                                    _update(
                                      s.copyWith(languagePreference: language),
                                    );
                                  },
                                ),
                                OsmiumCardDivider(),
                                MiuixOverlayDropdownPreference(
                                  title: context.l10n.appearance,
                                  startAction: OsmiumPrefIcon(
                                    Icons.palette_outlined,
                                  ),
                                  items: [context.l10n.languageSystem, context.l10n.light, context.l10n.dark],
                                  selectedIndex:
                                      s.themePreference == ThemePreference.light
                                      ? 1
                                      : (s.themePreference ==
                                                ThemePreference.dark
                                            ? 2
                                            : 0),
                                  onSelectedIndexChange: (i) {
                                    final pref = switch (i) {
                                      1 => ThemePreference.light,
                                      2 => ThemePreference.dark,
                                      _ => ThemePreference.system,
                                    };
                                    _update(s.copyWith(themePreference: pref));
                                  },
                                ),
                              ],
                            ),
                          ),
                          OsmiumSectionHeader(context.l10n.about),
                          OsmiumSurfaceCard(
                            child: Column(
                              children: [
                                MiuixArrowPreference(
                                  title: context.l10n.checkForUpdates,
                                  summary: _checkingUpdate
                                      ? context.l10n.checking
                                      : _updateCheckResult,
                                  startAction: const OsmiumPrefIcon(
                                    Icons.system_update_alt_rounded,
                                  ),
                                  endActions: [
                                    if (_checkingUpdate)
                                      const SizedBox.square(
                                        dimension: 16,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                        ),
                                      ),
                                  ],
                                  onClick: _checkingUpdate ? null : _checkForUpdate,
                                ),
                                const OsmiumCardDivider(),
                                Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 16,
                                    vertical: 12,
                                  ),
                                  child: Row(
                                    children: [
                                      const OsmiumPrefIcon(
                                        Icons.info_outline_rounded,
                                      ),
                                      const SizedBox(width: 12),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              'Osmium Plus · ${OsmiumConstants.osmiumPlusReleaseTag}',
                                              style: TextStyle(
                                                fontSize: 15,
                                                fontWeight: FontWeight.w500,
                                                color: colors.onSurface,
                                              ),
                                            ),
                                            const SizedBox(height: 2),
                                            Text(
                                              '基于 Osmium（MIT License · Copyright © 2026 Dev. CodeCubist）',
                                              style: TextStyle(
                                                fontSize: 12,
                                                color: colors
                                                    .onSurfaceVariantSummary,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (app.isLoggedIn) ...[
                            const SizedBox(height: 18),
                            MiuixTextButton(
                              context.l10n.signOut,
                              onPressed: _confirmLogout,
                              minHeight: 44,
                              colors: MiuixButtonColors(
                                color: OsmiumColors.dangerBg(isDark),
                                disabledColor: colors.disabledSecondaryVariant,
                                contentColor: OsmiumColors.dangerFg(isDark),
                                disabledContentColor:
                                    colors.disabledOnSecondaryVariant,
                              ),
                            ),
                          ],
                        ],
                      );
                    },
                  ),
                ),
              ),
            ),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: OsmiumTopHeader(
                title: context.l10n.tabMe,
                scrolled: _scrolled,
                actions: [
                  if (app.isLoggedIn)
                    MiuixIconButton(
                      onPressed: () {
                        OsmiumHaptics.selection();
                        Navigator.of(context).push<bool>(
                          MaterialPageRoute(
                            builder: (_) => const QrScannerPage(),
                          ),
                        );
                      },
                      minWidth: 40,
                      minHeight: 40,
                      child: Icon(
                        Icons.qr_code_scanner_rounded,
                        size: 21,
                        color: colors.onSurface,
                        semanticLabel: context.l10n.qrSignIn,
                      ),
                    ),
                ],
              ),
            ),
            _buildSelfNameDialog(context),
            _buildServerUrlDialog(context, s.signalingServerOverride),
            _buildNicknameDialog(context),
            _buildChangeEmailDialog(context, app.account),
            _buildRecoveryEmailDialog(context, app.account),
            _buildSetPasswordDialog(context, app.account),
            _buildLoginKeysDialog(context, app.account),
            _buildCreateLoginKeyDialog(context, app.account),
            _buildCreatedLoginKeyDialog(context),
            _buildLogoutDialog(context),
            _buildOAuthBindDialog(context),
            _buildOAuthUnbindDialog(context),
          ],
        );
      },
    );
  }

  Widget _buildSelfNameDialog(BuildContext context) {
    return MiuixOverlayDialog(
      show: _nameVisible,
      title: context.l10n.thisDeviceSName,
      onDismissRequest: _dismissSelfName,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _nameCtrl,
              label: context.l10n.name,
              singleLine: true,
              autofocus: true,
              onSubmitted: (_) => _saveSelfName(),
            ),
            const SizedBox(height: 18),
            Row(
              children: [
                Expanded(
                  child: MiuixTextButton(
                    context.l10n.actionCancel,
                    onPressed: _dismissSelfName,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: MiuixTextButton(
                    context.l10n.actionSave,
                    onPressed: _saveSelfName,
                    colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildServerUrlDialog(BuildContext context, String currentOverride) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;

    return MiuixOverlayDialog(
      show: _serverUrlVisible,
      title: context.l10n.serverAddress,
      onDismissRequest: _dismissServerUrl,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            MiuixText(
              context.l10n.serverAddressHint(OsmiumConstants.defaultSignalingUrl),
              style: theme.textStyles.body2,
              color: colors.onSurfaceVariantSummary,
            ),
            const SizedBox(height: 12),
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _serverUrlCtrl,
              label: context.l10n.serverAddress,
              singleLine: true,
              autofocus: true,
              keyboardType: TextInputType.url,
              textInputAction: TextInputAction.done,
              onChanged: (_) {
                if (_serverUrlError != null) {
                  setState(() => _serverUrlError = null);
                }
              },
              onSubmitted: (_) => _saveServerUrl(),
            ),
            OsmiumAnimatedReveal(
              visible: _serverUrlError != null,
              child: Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: OsmiumColors.dangerBg(isDark),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: MiuixText(
                    _serverUrlError ?? '',
                    style: theme.textStyles.body2,
                    color: OsmiumColors.dangerFg(isDark),
                  ),
                ),
              ),
            ),
            if (currentOverride.isNotEmpty) ...[
              const SizedBox(height: 10),
              MiuixTextButton(
                context.l10n.restoreTheDefaultServer,
                onPressed: _resetServerUrl,
              ),
            ],
            const SizedBox(height: 18),
            Row(
              children: [
                Expanded(
                  child: MiuixTextButton(
                    context.l10n.actionCancel,
                    onPressed: _dismissServerUrl,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: MiuixTextButton(
                    context.l10n.actionSave,
                    onPressed: _saveServerUrl,
                    colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildNicknameDialog(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return MiuixOverlayDialog(
      show: _nicknameVisible,
      title: context.l10n.changeDisplayName,
      onDismissRequest: _dismissNicknameDialog,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _nicknameCtrl,
              label: context.l10n.displayName,
              singleLine: true,
              autofocus: true,
              onSubmitted: (_) => _saveNickname(),
            ),
            OsmiumAnimatedReveal(
              visible: _nicknameError != null,
              child: Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: OsmiumColors.dangerBg(isDark),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: MiuixText(
                    _nicknameError ?? '',
                    style: theme.textStyles.body2,
                    color: OsmiumColors.dangerFg(isDark),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 18),
            Row(
              children: [
                Expanded(
                  child: MiuixTextButton(
                    context.l10n.actionCancel,
                    onPressed: _dismissNicknameDialog,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: MiuixTextButton(
                    _nicknameSubmitting ? context.l10n.saving : context.l10n.actionSave,
                    enabled: !_nicknameSubmitting,
                    onPressed: _saveNickname,
                    colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildChangeEmailDialog(BuildContext context, AccountSessionData? acct) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;
    final isAddEmail = acct != null && !acct.hasEmail && !acct.hasPassword;

    return MiuixOverlayDialog(
      show: _emailVisible,
      title: isAddEmail ? context.l10n.bindEmail : context.l10n.changeEmail,
      onDismissRequest: _dismissChangeEmailDialog,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!isAddEmail) ...[
              MiuixText(
                context.l10n.currentEmailValue(acct?.email ?? ''),
                style: theme.textStyles.body2,
                color: colors.onSurfaceVariantSummary,
              ),
              const SizedBox(height: 10),
              MiuixTextField(
                cornerRadius: OsmiumFieldDefaults.cornerRadius,
                insideMargin: OsmiumFieldDefaults.floatingMargin,
                controller: _currentEmailCtrl,
                label: context.l10n.currentEmail,
                singleLine: true,
                keyboardType: TextInputType.emailAddress,
                textInputAction: TextInputAction.next,
              ),
              const SizedBox(height: 12),
              MiuixTextField(
                cornerRadius: OsmiumFieldDefaults.cornerRadius,
                insideMargin: OsmiumFieldDefaults.floatingMargin,
                controller: _emailPasswordCtrl,
                label: context.l10n.currentPassword,
                singleLine: true,
                obscureText: _obscureEmailPassword,
                textInputAction: TextInputAction.next,
                trailingIcon: MiuixIconButton(
                  onPressed: () {
                    OsmiumHaptics.selection();
                    setState(
                      () => _obscureEmailPassword = !_obscureEmailPassword,
                    );
                  },
                  minWidth: 34,
                  minHeight: 34,
                  child: Icon(
                    _obscureEmailPassword
                        ? Icons.visibility_off_outlined
                        : Icons.visibility_outlined,
                    size: 18,
                    color: colors.onSurfaceVariantSummary,
                  ),
                ),
              ),
              const SizedBox(height: 12),
            ],
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _newEmailCtrl,
              label: isAddEmail ? context.l10n.emailAddress : context.l10n.newEmail,
              singleLine: true,
              keyboardType: TextInputType.emailAddress,
              textInputAction: TextInputAction.next,
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: MiuixTextField(
                    cornerRadius: OsmiumFieldDefaults.cornerRadius,
                    insideMargin: OsmiumFieldDefaults.floatingMargin,
                    controller: _emailCodeCtrl,
                    label: context.l10n.code,
                    singleLine: true,
                    keyboardType: TextInputType.number,
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) => _confirmChangeEmail(),
                  ),
                ),
                const SizedBox(width: 8),
                MiuixTextButton(
                  _emailCodeCooldown > 0
                      ? '${_emailCodeCooldown}s'
                      : (_emailSendingCode ? '…' : context.l10n.getCode),
                  enabled: !_emailSendingCode && _emailCodeCooldown == 0,
                  onPressed: _sendChangeEmailCode,
                  minHeight: 44,
                ),
              ],
            ),
            OsmiumAnimatedReveal(
              visible: _emailError != null,
              child: Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: OsmiumColors.dangerBg(isDark),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: MiuixText(
                    _emailError ?? '',
                    style: theme.textStyles.body2,
                    color: OsmiumColors.dangerFg(isDark),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 18),
            Row(
              children: [
                Expanded(
                  child: MiuixTextButton(
                    context.l10n.actionCancel,
                    onPressed: _dismissChangeEmailDialog,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: MiuixTextButton(
                    _emailSubmitting ? context.l10n.submitting : context.l10n.confirm,
                    enabled: !_emailSubmitting,
                    onPressed: _confirmChangeEmail,
                    colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSetPasswordDialog(BuildContext context, AccountSessionData? acct) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;
    final boundEmail = acct?.email ?? '';

    return MiuixOverlayDialog(
      show: _setPwdVisible,
      title: context.l10n.setSignInPassword,
      onDismissRequest: _dismissSetPasswordDialog,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (boundEmail.isNotEmpty) ...[
              MiuixText(
                context.l10n.receiveEmailAt(boundEmail),
                style: theme.textStyles.body2,
                color: colors.onSurfaceVariantSummary,
              ),
              const SizedBox(height: 10),
            ],
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _setPwdConfirmEmailCtrl,
              label: context.l10n.confirmEmail,
              singleLine: true,
              keyboardType: TextInputType.emailAddress,
              textInputAction: TextInputAction.next,
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: MiuixTextField(
                    cornerRadius: OsmiumFieldDefaults.cornerRadius,
                    insideMargin: OsmiumFieldDefaults.floatingMargin,
                    controller: _setPwdCodeCtrl,
                    label: context.l10n.emailCode,
                    singleLine: true,
                    keyboardType: TextInputType.number,
                    textInputAction: TextInputAction.next,
                  ),
                ),
                const SizedBox(width: 8),
                MiuixTextButton(
                  _setPwdCodeCooldown > 0
                      ? '${_setPwdCodeCooldown}s'
                      : (_setPwdSendingCode ? '…' : context.l10n.getCode),
                  enabled: !_setPwdSendingCode && _setPwdCodeCooldown == 0,
                  onPressed: _sendSetPasswordCode,
                  minHeight: 44,
                ),
              ],
            ),
            const SizedBox(height: 12),
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _setPwdNewCtrl,
              label: context.l10n.signInPassword8128Characters,
              singleLine: true,
              obscureText: _obscureSetPwd,
              textInputAction: TextInputAction.next,
              trailingIcon: MiuixIconButton(
                onPressed: () {
                  OsmiumHaptics.selection();
                  setState(() => _obscureSetPwd = !_obscureSetPwd);
                },
                minWidth: 34,
                minHeight: 34,
                child: Icon(
                  _obscureSetPwd
                      ? Icons.visibility_off_outlined
                      : Icons.visibility_outlined,
                  size: 18,
                  color: colors.onSurfaceVariantSummary,
                ),
              ),
            ),
            const SizedBox(height: 12),
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _setPwdConfirmCtrl,
              label: context.l10n.confirmSignInPassword,
              singleLine: true,
              obscureText: _obscureSetPwdConfirm,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _confirmSetPassword(),
              trailingIcon: MiuixIconButton(
                onPressed: () {
                  OsmiumHaptics.selection();
                  setState(
                    () => _obscureSetPwdConfirm = !_obscureSetPwdConfirm,
                  );
                },
                minWidth: 34,
                minHeight: 34,
                child: Icon(
                  _obscureSetPwdConfirm
                      ? Icons.visibility_off_outlined
                      : Icons.visibility_outlined,
                  size: 18,
                  color: colors.onSurfaceVariantSummary,
                ),
              ),
            ),
            OsmiumAnimatedReveal(
              visible: _setPwdError != null,
              child: Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: OsmiumColors.dangerBg(isDark),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: MiuixText(
                    _setPwdError ?? '',
                    style: theme.textStyles.body2,
                    color: OsmiumColors.dangerFg(isDark),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 18),
            Row(
              children: [
                Expanded(
                  child: MiuixTextButton(
                    context.l10n.actionCancel,
                    onPressed: _dismissSetPasswordDialog,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: MiuixTextButton(
                    _setPwdSubmitting ? context.l10n.submitting : context.l10n.confirm,
                    enabled: !_setPwdSubmitting,
                    onPressed: _confirmSetPassword,
                    colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLogoutDialog(BuildContext context) {
    final colors = MiuixTheme.of(context).colors;
    final isDark = MiuixTheme.of(context).brightness == Brightness.dark;
    return MiuixOverlayDialog(
      show: _logoutVisible,
      title: context.l10n.signOut,
      onDismissRequest: _closeLogout,
      content: Row(
        children: [
          Expanded(
            child: MiuixTextButton(
              context.l10n.actionCancel,
              onPressed: _closeLogout,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: MiuixTextButton(
              context.l10n.exit,
              onPressed: _logout,
              colors: MiuixButtonColors(
                color: OsmiumColors.dangerBg(isDark),
                disabledColor: colors.disabledSecondaryVariant,
                contentColor: OsmiumColors.dangerFg(isDark),
                disabledContentColor: colors.disabledOnSecondaryVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildOAuthBindDialog(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final label = _oauthProviderLabel(_oauthBindProvider);

    return MiuixOverlayDialog(
      show: _oauthBindDialogVisible,
      title: context.l10n.linkProviderAccount(label),
      onDismissRequest: _cancelOAuthBindFlow,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: SizedBox(
                width: 28,
                height: 28,
                child: CircularProgressIndicator(
                  strokeWidth: 2.5,
                  color: colors.primary,
                ),
              ),
            ),
          ),
          MiuixText(
            context.l10n.completeProviderLinkInBrowser(label),
            style: theme.textStyles.body1,
            color: colors.onSurface,
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 6),
          MiuixText(
            context.l10n.youLlReturnToTheAppAutomaticallyOnceAuthorized,
            style: theme.textStyles.body2,
            color: colors.onSurfaceVariantSummary,
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 18),
          Row(
            children: [
              Expanded(
                child: MiuixTextButton(
                  context.l10n.actionCancel,
                  onPressed: _cancelOAuthBindFlow,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: MiuixTextButton(
                  context.l10n.reopen,
                  onPressed: () {
                    final url = _oauthBindSession?.authorizeUrl ?? '';
                    if (url.isNotEmpty) {
                      unawaited(
                        ref.read(platformBridgeProvider).openExternalUrl(url),
                      );
                    }
                  },
                  colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildOAuthUnbindDialog(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;
    final label = _oauthProviderLabel(_oauthUnbindProvider);

    return MiuixOverlayDialog(
      show: _oauthUnbindVisible,
      title: context.l10n.unlinkAccount,
      onDismissRequest: _dismissOAuthUnbindDialog,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MiuixText(
            context.l10n.confirmUnlinkProvider(label),
            style: theme.textStyles.body2,
            color: colors.onSurfaceVariantSummary,
          ),
          const SizedBox(height: 18),
          Row(
            children: [
              Expanded(
                child: MiuixTextButton(
                  context.l10n.actionCancel,
                  enabled: !_oauthUnbindSubmitting,
                  onPressed: _dismissOAuthUnbindDialog,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: MiuixTextButton(
                  _oauthUnbindSubmitting ? context.l10n.working : context.l10n.unlink,
                  enabled: !_oauthUnbindSubmitting,
                  onPressed: _confirmOAuthUnbind,
                  colors: MiuixButtonColors(
                    color: OsmiumColors.dangerBg(isDark),
                    disabledColor: colors.disabledSecondaryVariant,
                    contentColor: OsmiumColors.dangerFg(isDark),
                    disabledContentColor: colors.disabledOnSecondaryVariant,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildLoginKeysDialog(BuildContext context, AccountSessionData? acct) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;
    final canCreate =
        acct != null &&
        acct.hasEmail &&
        !_loginKeysLoading &&
        _loginKeys.length < _loginKeysMax;

    return MiuixOverlayDialog(
      show: _loginKeysVisible,
      title: context.l10n.loginKey,
      onDismissRequest: _dismissLoginKeysDialog,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MiuixText(
            context.l10n.aLoginKeyLetsYouSignInToOsmiumWithoutAPasswordOr,
            style: theme.textStyles.body2,
            color: colors.onSurfaceVariantSummary,
          ),
          const SizedBox(height: 12),
          if (_loginKeysLoading && _loginKeys.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 20),
              child: Center(
                child: SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(
                    strokeWidth: 2.2,
                    color: colors.primary,
                  ),
                ),
              ),
            )
          else if (_loginKeys.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 16),
              child: MiuixText(
                context.l10n.noLoginKeysYet,
                style: theme.textStyles.body2,
                color: colors.onSurfaceVariantSummary,
                textAlign: TextAlign.center,
              ),
            )
          else
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 240),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < _loginKeys.length; i++) ...[
                      if (i > 0) const SizedBox(height: 8),
                      _buildLoginKeyRow(context, _loginKeys[i]),
                    ],
                  ],
                ),
              ),
            ),
          OsmiumAnimatedReveal(
            visible: _loginKeysError != null,
            child: Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: OsmiumColors.dangerBg(isDark),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: MiuixText(
                  _loginKeysError ?? '',
                  style: theme.textStyles.body2,
                  color: OsmiumColors.dangerFg(isDark),
                ),
              ),
            ),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: MiuixTextButton(
                  context.l10n.actionClose,
                  onPressed: _dismissLoginKeysDialog,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: MiuixTextButton(
                  context.l10n.newKey,
                  enabled: canCreate,
                  onPressed: _openCreateLoginKeyDialog,
                  colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildLoginKeyRow(BuildContext context, LoginKeyItemDto item) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;
    final deleting = _deletingKeyIds.contains(item.id);
    final created = _formatKeyTime(item.createdAt);
    final lastUsed = item.lastUsedAt > 0
        ? context.l10n.lastUsedSuffix(_formatKeyTime(item.lastUsedAt))
        : '';
    final meta = created.isNotEmpty
        ? '${item.keyPrefix} · $created$lastUsed'
        : item.keyPrefix;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: colors.onSurface.withValues(alpha: isDark ? 0.06 : 0.04),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                MiuixText(
                  item.name,
                  style: theme.textStyles.body1,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 2),
                MiuixText(
                  meta,
                  style: theme.textStyles.footnote1,
                  color: colors.onSurfaceVariantSummary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          MiuixTextButton(
            deleting ? '…' : context.l10n.remove,
            enabled: !deleting,
            onPressed: () => _deleteLoginKey(item.id),
            minHeight: 32,
            colors: MiuixButtonColors(
              color: OsmiumColors.dangerBg(isDark),
              disabledColor: colors.disabledSecondaryVariant,
              contentColor: OsmiumColors.dangerFg(isDark),
              disabledContentColor: colors.disabledOnSecondaryVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCreateLoginKeyDialog(
    BuildContext context,
    AccountSessionData? acct,
  ) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;
    final boundEmail = acct?.email ?? '';

    return MiuixOverlayDialog(
      show: _createKeyVisible,
      title: context.l10n.createLoginKey,
      onDismissRequest: _dismissCreateLoginKeyDialog,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (boundEmail.isNotEmpty) ...[
              MiuixText(
                context.l10n.receiveEmailAt(boundEmail),
                style: theme.textStyles.body2,
                color: colors.onSurfaceVariantSummary,
              ),
              const SizedBox(height: 10),
            ],
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _keyConfirmEmailCtrl,
              label: context.l10n.confirmEmail,
              singleLine: true,
              keyboardType: TextInputType.emailAddress,
              textInputAction: TextInputAction.next,
            ),
            const SizedBox(height: 12),
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _keyNameCtrl,
              label: context.l10n.keyNameOptional,
              singleLine: true,
              textInputAction: TextInputAction.next,
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: MiuixTextField(
                    cornerRadius: OsmiumFieldDefaults.cornerRadius,
                    insideMargin: OsmiumFieldDefaults.floatingMargin,
                    controller: _keyOtpCtrl,
                    label: context.l10n.emailCode,
                    singleLine: true,
                    keyboardType: TextInputType.number,
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) => _confirmCreateLoginKey(),
                  ),
                ),
                const SizedBox(width: 8),
                MiuixTextButton(
                  _createKeyCooldown > 0
                      ? '${_createKeyCooldown}s'
                      : (_createKeySendingCode ? '…' : context.l10n.getCode),
                  enabled: !_createKeySendingCode && _createKeyCooldown == 0,
                  onPressed: _sendCreateLoginKeyCode,
                  minHeight: 44,
                ),
              ],
            ),
            OsmiumAnimatedReveal(
              visible: _createKeyError != null,
              child: Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: OsmiumColors.dangerBg(isDark),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: MiuixText(
                    _createKeyError ?? '',
                    style: theme.textStyles.body2,
                    color: OsmiumColors.dangerFg(isDark),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 18),
            Row(
              children: [
                Expanded(
                  child: MiuixTextButton(
                    context.l10n.actionCancel,
                    enabled: !_createKeySubmitting,
                    onPressed: _dismissCreateLoginKeyDialog,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: MiuixTextButton(
                    _createKeySubmitting ? context.l10n.creating : context.l10n.create,
                    enabled: !_createKeySubmitting,
                    onPressed: _confirmCreateLoginKey,
                    colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCreatedLoginKeyDialog(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;

    return MiuixOverlayDialog(
      show: _createdKeyVisible,
      title: context.l10n.loginKeyCreated,
      onDismissRequest: _dismissCreatedLoginKeyDialog,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MiuixText(
            context.l10n.thisKeyIsShownOnlyOnceCopyAndStoreItSomewhereSaf,
            style: theme.textStyles.body2,
            color: colors.onSurfaceVariantSummary,
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: colors.onSurface.withValues(alpha: isDark ? 0.08 : 0.05),
              borderRadius: BorderRadius.circular(12),
            ),
            child: SelectableText(
              _createdKeyValue,
              style: OsmiumTheme.monoStyle(
                fontSize: 13,
                color: colors.onSurface,
              ),
            ),
          ),
          const SizedBox(height: 18),
          Row(
            children: [
              Expanded(
                child: MiuixTextButton(
                  _createdKeyCopied ? context.l10n.copied : context.l10n.copyKey,
                  onPressed: _copyCreatedLoginKey,
                  colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: MiuixTextButton(
                  context.l10n.iVeSavedIt,
                  onPressed: _dismissCreatedLoginKeyDialog,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildRecoveryEmailDialog(
    BuildContext context,
    AccountSessionData? acct,
  ) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;
    final hasRec = acct?.hasRecoveryEmail == true;
    final maskedPrimary = acct?.email ?? '';
    final maskedRec = acct?.recoveryEmail ?? '';

    return MiuixOverlayDialog(
      show: _recEmailVisible,
      title: hasRec ? context.l10n.manageRecoveryEmail : context.l10n.addRecoveryEmail,
      onDismissRequest: _dismissRecoveryEmailDialog,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (hasRec) ...[
              MiuixText(
                context.l10n.currentRecoveryEmailValue(maskedRec),
                style: theme.textStyles.body2,
                color: colors.onSurfaceVariantSummary,
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: MiuixTextButton(
                      context.l10n.change,
                      onPressed: () => setState(() {
                        _recEmailRemoveMode = false;
                        _recEmailError = null;
                      }),
                      minHeight: 36,
                      colors: !_recEmailRemoveMode
                          ? MiuixButtonDefaults.buttonColorsPrimary(context)
                          : null,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: MiuixTextButton(
                      context.l10n.remove,
                      onPressed: () => setState(() {
                        _recEmailRemoveMode = true;
                        _recEmailError = null;
                      }),
                      minHeight: 36,
                      colors: _recEmailRemoveMode
                          ? MiuixButtonColors(
                              color: OsmiumColors.dangerBg(isDark),
                              disabledColor: colors.disabledSecondaryVariant,
                              contentColor: OsmiumColors.dangerFg(isDark),
                              disabledContentColor:
                                  colors.disabledOnSecondaryVariant,
                            )
                          : null,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
            ],
            MiuixText(
              context.l10n.currentEmailValue(maskedPrimary),
              style: theme.textStyles.body2,
              color: colors.onSurfaceVariantSummary,
            ),
            const SizedBox(height: 10),
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _recCurrentEmailCtrl,
              label: context.l10n.currentEmail,
              singleLine: true,
              keyboardType: TextInputType.emailAddress,
              textInputAction: TextInputAction.next,
            ),
            const SizedBox(height: 10),
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _recPwdCtrl,
              label: context.l10n.currentPassword,
              singleLine: true,
              obscureText: _obscureRecPwd,
              textInputAction: TextInputAction.next,
              trailingIcon: MiuixIconButton(
                onPressed: () =>
                    setState(() => _obscureRecPwd = !_obscureRecPwd),
                minWidth: 34,
                minHeight: 34,
                child: Icon(
                  _obscureRecPwd
                      ? Icons.visibility_off_outlined
                      : Icons.visibility_outlined,
                  size: 18,
                  color: colors.onSurfaceVariantSummary,
                ),
              ),
            ),
            if (!_recEmailRemoveMode) ...[
              const SizedBox(height: 10),
              MiuixTextField(
                cornerRadius: OsmiumFieldDefaults.cornerRadius,
                insideMargin: OsmiumFieldDefaults.floatingMargin,
                controller: _recNewEmailCtrl,
                label: context.l10n.newRecoveryEmail,
                singleLine: true,
                keyboardType: TextInputType.emailAddress,
                textInputAction: TextInputAction.next,
              ),
            ],
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: MiuixTextField(
                    cornerRadius: OsmiumFieldDefaults.cornerRadius,
                    insideMargin: OsmiumFieldDefaults.floatingMargin,
                    controller: _recOtpCtrl,
                    label: context.l10n.code,
                    singleLine: true,
                    keyboardType: TextInputType.number,
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) => _confirmRecoveryEmail(),
                  ),
                ),
                const SizedBox(width: 8),
                MiuixTextButton(
                  _recEmailCooldown > 0
                      ? '${_recEmailCooldown}s'
                      : (_recEmailSendingCode ? '…' : context.l10n.getCode),
                  enabled: !_recEmailSendingCode && _recEmailCooldown == 0,
                  onPressed: _sendRecoveryEmailCode,
                  minHeight: 44,
                ),
              ],
            ),
            OsmiumAnimatedReveal(
              visible: _recEmailError != null,
              child: Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: OsmiumColors.dangerBg(isDark),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: MiuixText(
                    _recEmailError ?? '',
                    style: theme.textStyles.body2,
                    color: OsmiumColors.dangerFg(isDark),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 18),
            Row(
              children: [
                Expanded(
                  child: MiuixTextButton(
                    context.l10n.actionCancel,
                    enabled: !_recEmailSubmitting && !_recEmailSendingCode,
                    onPressed: _dismissRecoveryEmailDialog,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: MiuixTextButton(
                    _recEmailSubmitting
                        ? context.l10n.submitting
                        : (_recEmailRemoveMode ? context.l10n.remove2 : context.l10n.actionSave),
                    enabled: !_recEmailSubmitting && !_recEmailSendingCode,
                    onPressed: _confirmRecoveryEmail,
                    colors: _recEmailRemoveMode
                        ? MiuixButtonColors(
                            color: OsmiumColors.dangerBg(isDark),
                            disabledColor: colors.disabledSecondaryVariant,
                            contentColor: OsmiumColors.dangerFg(isDark),
                            disabledContentColor:
                                colors.disabledOnSecondaryVariant,
                          )
                        : MiuixButtonDefaults.buttonColorsPrimary(context),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _AccountHeroCard extends StatelessWidget {
  const _AccountHeroCard({
    required this.app,
    required this.expanded,
    required this.avatarBusy,
    required this.oauthBindBusy,
    required this.errorText,
    required this.successText,
    required this.onLogin,
    required this.onToggleExpand,
    required this.onPickAvatar,
    required this.onClearAvatar,
    required this.onEditNickname,
    required this.onChangeEmail,
    required this.onManageRecoveryEmail,
    required this.onSetPassword,
    required this.onManageLoginKeys,
    required this.onTapOAuthBinding,
  });

  final AppController app;
  final bool expanded;
  final bool avatarBusy;
  final bool oauthBindBusy;
  final String? errorText;
  final String? successText;
  final VoidCallback onLogin;
  final VoidCallback onToggleExpand;
  final VoidCallback onPickAvatar;
  final VoidCallback onClearAvatar;
  final VoidCallback onEditNickname;
  final VoidCallback onChangeEmail;
  final VoidCallback onManageRecoveryEmail;
  final VoidCallback onSetPassword;
  final VoidCallback onManageLoginKeys;
  final ValueChanged<String> onTapOAuthBinding;

  @override
  Widget build(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final acct = app.account;

    if (!app.isLoggedIn || acct == null) {
      return OsmiumSurfaceCard(
        onPressed: onLogin,
        child: SizedBox(
          height: 112,
          child: Stack(
            fit: StackFit.expand,
            children: [
              OsmiumWaveBackdrop(isDark: isDark),
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 16, 16, 16),
                child: Row(
                  children: [
                    Container(
                      width: 48,
                      height: 48,
                      padding: const EdgeInsets.all(6),
                      decoration: ShapeDecoration(
                        color: Colors.white.withValues(alpha: 0.22),
                        shape: MiuixSquircleBorder(cornerRadius: 15),
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(11),
                        child: Image.asset(
                          'assets/images/osmium_logo.png',
                          fit: BoxFit.cover,
                        ),
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            context.l10n.appTitle,
                            style: TextStyle(
                              fontFamily: OsmiumTheme.fontFamily,
                              fontSize: 20,
                              fontWeight: FontWeight.w700,
                              height: 1.2,
                              color: Colors.white,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            context.l10n.signIn2,
                            style: TextStyle(
                              fontFamily: OsmiumTheme.fontFamily,
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                              color: Colors.white.withValues(alpha: 0.88),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Icon(
                      Icons.chevron_right_rounded,
                      color: Colors.white.withValues(alpha: 0.9),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }

    return _LoggedInAccountCard(
      acct: acct,
      oauthBindings: app.oauthBindings,
      oauthBindingsLoading: app.oauthBindingsLoading,
      oauthBindingsFailed: app.oauthBindingsFailed,
      isDark: isDark,
      expanded: expanded,
      avatarBusy: avatarBusy,
      oauthBindBusy: oauthBindBusy,
      errorText: errorText,
      successText: successText,
      onToggleExpand: onToggleExpand,
      onPickAvatar: onPickAvatar,
      onClearAvatar: onClearAvatar,
      onEditNickname: onEditNickname,
      onChangeEmail: onChangeEmail,
      onManageRecoveryEmail: onManageRecoveryEmail,
      onSetPassword: onSetPassword,
      onManageLoginKeys: onManageLoginKeys,
      onTapOAuthBinding: onTapOAuthBinding,
      onRetryOAuthBindings: () => app.refreshOAuthBindings(),
    );
  }
}

class _LoggedInAccountCard extends StatelessWidget {
  const _LoggedInAccountCard({
    required this.acct,
    required this.oauthBindings,
    required this.oauthBindingsLoading,
    required this.oauthBindingsFailed,
    required this.isDark,
    required this.expanded,
    required this.avatarBusy,
    required this.oauthBindBusy,
    required this.errorText,
    required this.successText,
    required this.onToggleExpand,
    required this.onPickAvatar,
    required this.onClearAvatar,
    required this.onEditNickname,
    required this.onChangeEmail,
    required this.onManageRecoveryEmail,
    required this.onSetPassword,
    required this.onManageLoginKeys,
    required this.onTapOAuthBinding,
    required this.onRetryOAuthBindings,
  });

  final AccountSessionData acct;
  final OAuthBindingsData? oauthBindings;
  final bool oauthBindingsLoading;
  final bool oauthBindingsFailed;
  final bool isDark;
  final bool expanded;
  final bool avatarBusy;
  final bool oauthBindBusy;
  final String? errorText;
  final String? successText;
  final VoidCallback onToggleExpand;
  final VoidCallback onPickAvatar;
  final VoidCallback onClearAvatar;
  final VoidCallback onEditNickname;
  final VoidCallback onChangeEmail;
  final VoidCallback onManageRecoveryEmail;
  final VoidCallback onSetPassword;
  final VoidCallback onManageLoginKeys;
  final ValueChanged<String> onTapOAuthBinding;
  final VoidCallback onRetryOAuthBindings;

  @override
  Widget build(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final avatarBytes = decodeAvatarDataUri(acct.avatarData);
    final displayName = acct.username.isNotEmpty
        ? acct.username
        : (acct.hasEmail && acct.email.isNotEmpty ? acct.email : context.l10n.osmiumUser);
    final emailSubtitle = !acct.hasEmail
        ? context.l10n.noEmailBound
        : (acct.email.isNotEmpty && acct.email != displayName ? acct.email : '');
    final profileComplete = acct.isProfileComplete;
    final canManageEmail = !acct.hasEmail || profileComplete;
    final canSetPassword = acct.hasEmail && !acct.hasPassword;

    return OsmiumSurfaceCard(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MiuixPressable(
            onPressed: onToggleExpand,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 14, 16),
              child: Row(
                children: [
                  if (avatarBytes != null) ...[
                    ClipOval(
                      child: Image.memory(
                        avatarBytes,
                        width: 48,
                        height: 48,
                        fit: BoxFit.cover,
                        gaplessPlayback: true,
                      ),
                    ),
                    const SizedBox(width: 14),
                  ],
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        MiuixText(
                          displayName,
                          style: theme.textStyles.headline1,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (emailSubtitle.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          MiuixText(
                            emailSubtitle,
                            style: theme.textStyles.body2,
                            color: colors.onSurfaceVariantSummary,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (!profileComplete) ...[
                    const SizedBox(width: 8),
                    OsmiumStatusPill(
                      label: context.l10n.incomplete,
                      background: isDark
                          ? const Color(0x33F59E0B)
                          : const Color(0x22D97706),
                      foreground: isDark
                          ? const Color(0xFFFBBF24)
                          : const Color(0xFFB45309),
                    ),
                  ],
                  if (acct.locked) ...[
                    const SizedBox(width: 8),
                    OsmiumStatusPill(
                      label: context.l10n.locked,
                      background: OsmiumColors.dangerBg(isDark),
                      foreground: OsmiumColors.dangerFg(isDark),
                    ),
                  ],
                  if (avatarBusy) ...[
                    const SizedBox(width: 8),
                    SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: colors.primary,
                      ),
                    ),
                  ],
                  const SizedBox(width: 4),
                  AnimatedRotation(
                    turns: expanded ? 0.5 : 0,
                    duration: OsmiumMotion.durationOr(
                      context,
                      OsmiumMotion.small,
                    ),
                    curve: MiuixMotion.standardDecelerate,
                    child: Icon(
                      Icons.keyboard_arrow_down_rounded,
                      size: 22,
                      color: colors.onSurfaceVariantSummary,
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (!profileComplete)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 9,
                ),
                decoration: BoxDecoration(
                  color: isDark
                      ? const Color(0x26F59E0B)
                      : const Color(0x1AD97706),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: MiuixText(
                  !acct.hasEmail
                      ? context.l10n.forYourAccountSSecurityBindAnEmailAndSetASignInP
                      : context.l10n.forYourAccountSSecuritySetASignInPasswordFirstRe,
                  style: theme.textStyles.body2,
                  color: isDark
                      ? const Color(0xFFFBBF24)
                      : const Color(0xFFB45309),
                ),
              ),
            ),
          OsmiumAnimatedReveal(
            visible: errorText != null,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: OsmiumColors.dangerBg(isDark),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: MiuixText(
                  errorText ?? '',
                  style: theme.textStyles.body2,
                  color: OsmiumColors.dangerFg(isDark),
                ),
              ),
            ),
          ),
          OsmiumAnimatedReveal(
            visible: successText != null,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: isDark
                      ? const Color(0x2610B981)
                      : const Color(0x1A059669),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: MiuixText(
                  successText ?? '',
                  style: theme.textStyles.body2,
                  color: isDark
                      ? const Color(0xFF34D399)
                      : const Color(0xFF047857),
                ),
              ),
            ),
          ),
          AnimatedSize(
            duration: OsmiumMotion.durationOr(context, OsmiumMotion.tabSwitch),
            curve: MiuixMotion.standardDecelerate,
            alignment: Alignment.topCenter,
            child: expanded
                ? Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const OsmiumCardDivider(),
                      _AccountDropdownItem(
                        icon: Icons.photo_camera_outlined,
                        title: context.l10n.changeAvatar,
                        trailingTag: !profileComplete
                            ? (acct.hasEmail ? context.l10n.passwordRequired : context.l10n.completeYourAccount)
                            : null,
                        enabled: !avatarBusy && profileComplete,
                        onTap: onPickAvatar,
                      ),
                      if (avatarBytes != null) ...[
                        const OsmiumCardDivider(),
                        _AccountDropdownItem(
                          icon: Icons.hide_image_outlined,
                          title: context.l10n.removeAvatar,
                          trailingTag: !profileComplete
                              ? (acct.hasEmail ? context.l10n.passwordRequired : context.l10n.completeYourAccount)
                              : null,
                          enabled: !avatarBusy && profileComplete,
                          onTap: onClearAvatar,
                        ),
                      ],
                      const OsmiumCardDivider(),
                      _AccountDropdownItem(
                        icon: Icons.badge_outlined,
                        title: context.l10n.changeDisplayName,
                        trailingTag: !profileComplete
                            ? (acct.hasEmail ? context.l10n.passwordRequired : context.l10n.completeYourAccount)
                            : null,
                        enabled: profileComplete,
                        onTap: onEditNickname,
                      ),
                      const OsmiumCardDivider(),
                      _AccountDropdownItem(
                        icon: Icons.mail_outline_rounded,
                        title: acct.hasEmail ? context.l10n.changeEmail : context.l10n.bindEmail,
                        trailingTag: !acct.hasEmail
                            ? context.l10n.unbound
                            : (!profileComplete ? context.l10n.passwordRequired : null),
                        enabled: canManageEmail,
                        onTap: onChangeEmail,
                      ),
                      const OsmiumCardDivider(),
                      _AccountDropdownItem(
                        icon: Icons.verified_user_outlined,
                        title: context.l10n.recoveryEmail,
                        trailingTag: !profileComplete
                            ? (acct.hasEmail ? context.l10n.passwordRequired : context.l10n.completeYourAccount)
                            : (acct.hasRecoveryEmail &&
                                      acct.recoveryEmail.isNotEmpty
                                  ? acct.recoveryEmail
                                  : context.l10n.notSet),
                        trailingHighlight:
                            profileComplete && !acct.hasRecoveryEmail,
                        enabled: profileComplete && !acct.locked,
                        onTap: onManageRecoveryEmail,
                      ),
                      if (!acct.hasPassword) ...[
                        const OsmiumCardDivider(),
                        _AccountDropdownItem(
                          icon: Icons.lock_outline_rounded,
                          title: context.l10n.setSignInPassword,
                          trailingTag: acct.hasEmail ? context.l10n.notSet : context.l10n.bindAnEmailFirst,
                          enabled: canSetPassword,
                          onTap: onSetPassword,
                        ),
                      ],
                      const OsmiumCardDivider(),
                      _AccountDropdownItem(
                        icon: Icons.vpn_key_outlined,
                        title: context.l10n.loginKey,
                        enabled: !acct.locked,
                        onTap: onManageLoginKeys,
                      ),
                      if (oauthBindings == null &&
                          (oauthBindingsLoading || oauthBindingsFailed)) ...[
                        const OsmiumCardDivider(),
                        _AccountDropdownItem(
                          icon: Icons.link_rounded,
                          title: context.l10n.linkedPlatforms,
                          trailingTag: oauthBindingsFailed ? context.l10n.tapToRetry : context.l10n.loading,
                          trailingHighlight: oauthBindingsFailed,
                          enabled: oauthBindingsFailed,
                          onTap: onRetryOAuthBindings,
                        ),
                      ],
                      if (oauthBindings != null &&
                          oauthBindings!.hasAnyVisible) ...[
                        for (final provider in const [
                          'google',
                          'qq',
                          'wechat',
                        ])
                          if (oauthBindings!.isVisible(provider)) ...[
                            const OsmiumCardDivider(),
                            _buildOAuthBindingRow(
                              context,
                              provider: provider,
                              isBound: oauthBindings!.isBound(provider),
                              isAvailable: oauthBindings!.isAvailable(provider),
                              profileComplete: profileComplete,
                            ),
                          ],
                      ],
                    ],
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }

  Widget _buildOAuthBindingRow(
    BuildContext context, {
    required String provider,
    required bool isBound,
    required bool isAvailable,
    required bool profileComplete,
  }) {
    final enabled =
        profileComplete &&
        !acct.locked &&
        !oauthBindBusy &&
        (isBound || isAvailable);
    final Widget brandIcon = switch (provider) {
      'google' => const GoogleBrandIcon(size: 19),
      'qq' => const QqBrandIcon(size: 19),
      'wechat' => const WechatBrandIcon(size: 19),
      _ => const Icon(Icons.link_rounded, size: 19),
    };
    final title = switch (provider) {
      'google' => context.l10n.googleAccount,
      'qq' => context.l10n.qqAccount,
      'wechat' => context.l10n.wechatAccount,
      _ => provider,
    };
    final String trailingTag = isBound
        ? context.l10n.linked
        : (!profileComplete
              ? (acct.hasEmail ? context.l10n.passwordRequired : context.l10n.completeYourAccount)
              : context.l10n.link);

    return _AccountDropdownItem(
      leading: Opacity(opacity: enabled ? 1.0 : 0.45, child: brandIcon),
      title: title,
      trailingTag: trailingTag,
      trailingHighlight: !isBound && enabled,
      enabled: enabled,
      onTap: () => onTapOAuthBinding(provider),
    );
  }
}

class _AccountDropdownItem extends StatelessWidget {
  const _AccountDropdownItem({
    this.icon,
    this.leading,
    required this.title,
    required this.onTap,
    this.enabled = true,
    this.trailingTag,
    this.trailingHighlight = true,
  });

  final IconData? icon;
  final Widget? leading;
  final String title;
  final VoidCallback onTap;
  final bool enabled;
  final String? trailingTag;
  final bool trailingHighlight;

  @override
  Widget build(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;

    return MiuixPressable(
      onPressed: enabled ? onTap : null,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
        child: Row(
          children: [
            leading ??
                Icon(
                  icon,
                  size: 19,
                  color: enabled
                      ? colors.onSurfaceVariantSummary
                      : colors.disabledOnSecondaryVariant,
                ),
            const SizedBox(width: 12),
            Expanded(
              child: MiuixText(
                title,
                style: theme.textStyles.body1,
                color: enabled
                    ? colors.onSurface
                    : colors.disabledOnSecondaryVariant,
              ),
            ),
            if (trailingTag != null) ...[
              MiuixText(
                trailingTag!,
                style: theme.textStyles.body2,
                color: (enabled && trailingHighlight)
                    ? colors.primary
                    : colors.onSurfaceVariantSummary,
              ),
              const SizedBox(width: 4),
            ],
            Icon(
              Icons.chevron_right_rounded,
              size: 19,
              color: colors.onSurfaceVariantSummary.withValues(alpha: 0.7),
            ),
          ],
        ),
      ),
    );
  }
}
