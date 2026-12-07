import 'dart:io';

import 'package:osmium_mobile/services/engine/platform_bridge.dart';
import 'package:permission_handler/permission_handler.dart';

/// Requests file/media runtime permissions appropriate for Android and iOS
/// before opening a file or media picker.
///
/// Both Android (SAF `ACTION_OPEN_DOCUMENT`) and iOS (`UIDocumentPickerViewController`
/// / `PHPickerViewController`) can still pick user-selected documents via the
/// system picker even when broad media permissions are limited or declined, so
/// callers should avoid blocking non-media document selection unless an actual
/// read error occurs.
class FilePermissionService {
  const FilePermissionService._();

  /// Ensures storage/media permissions have been requested for general file
  /// picking (Android ≤ 12: `Permission.storage`; Android 13+:
  /// `Permission.photos`, `Permission.videos`, `Permission.audio`;
  /// iOS: system document picker requires no upfront runtime permission).
  static Future<bool> ensureFilePickerAccess({
    PlatformBridge? platformBridge,
  }) async {
    if (Platform.isAndroid) {
      final sdkInt = await (platformBridge ?? PlatformBridge())
          .getAndroidSdkInt();
      if (sdkInt != null && sdkInt <= 32) {
        return _requestIfNeeded(Permission.storage);
      }
      // Android 13+ (API 33+): request scoped media permissions if not yet
      // granted or permanently denied. Documents remain accessible via SAF.
      final results = <bool>[];
      for (final perm in const [
        Permission.photos,
        Permission.videos,
        Permission.audio,
      ]) {
        results.add(await _requestIfNeeded(perm));
      }
      return results.any((granted) => granted);
    }

    // iOS uses UIDocumentPickerViewController (Files app) which grants
    // per-file sandbox access automatically without runtime permission prompts.
    return true;
  }

  /// Ensures photo/image permissions have been requested before picking an
  /// image (Android ≤ 12: `Permission.storage`; Android 13+ & iOS:
  /// `Permission.photos`).
  static Future<bool> ensureImagePickerAccess({
    PlatformBridge? platformBridge,
  }) async {
    if (Platform.isAndroid) {
      final sdkInt = await (platformBridge ?? PlatformBridge())
          .getAndroidSdkInt();
      if (sdkInt != null && sdkInt <= 32) {
        return _requestIfNeeded(Permission.storage);
      }
      return _requestIfNeeded(Permission.photos);
    }
    if (Platform.isIOS) {
      return _requestIfNeeded(Permission.photos);
    }
    return true;
  }

  static Future<bool> _requestIfNeeded(Permission permission) async {
    try {
      final current = await permission.status;
      if (current.isGranted || current.isLimited) return true;
      if (current.isPermanentlyDenied || current.isRestricted) return false;
      final next = await permission.request();
      return next.isGranted || next.isLimited;
    } catch (_) {
      return true;
    }
  }
}
