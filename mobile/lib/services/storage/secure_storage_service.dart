import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:osmium_mobile/core/models/account_models.dart';

class SecureStorageService {
  static const _kAccountSessionKey = 'osmium_account_session_v1';
  static const _kAccountSessionBackupKey = 'osmium_account_session_backup_v1';

  SecureStorageService({FlutterSecureStorage? storage})
      : _storage = storage ??
            const FlutterSecureStorage(
              aOptions: AndroidOptions(encryptedSharedPreferences: true),
            );

  final FlutterSecureStorage _storage;

  Future<AccountSessionData?> loadAccountSession() async {
    String? raw;
    bool loadedFromSecure = false;

    try {
      raw = await _storage.read(key: _kAccountSessionKey);
      if (raw != null && raw.isNotEmpty) {
        loadedFromSecure = true;
      }
    } catch (e) {
      debugPrint('SecureStorageService: secure read failed: $e');
    }

    if (raw == null || raw.isEmpty) {
      try {
        final prefs = await SharedPreferences.getInstance();
        final backup = prefs.getString(_kAccountSessionBackupKey);
        if (backup != null && backup.isNotEmpty) {
          raw = backup;
        }
      } catch (e) {
        debugPrint('SecureStorageService: backup read failed: $e');
      }
    }

    if (raw == null || raw.isEmpty) return null;

    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final session = AccountSessionData.fromStoredJson(map);
      if (loadedFromSecure) {
        // Backfill app-private backup so subsequent APK updates never lose
        // the session if OEM Keystore / EncryptedSharedPreferences resets.
        await _writeBackupSilently(raw);
      } else {
        // Lazily heal EncryptedSharedPreferences after recovering from backup.
        await _writeSecureWithRecovery(raw);
      }
      return session;
    } catch (e) {
      debugPrint('SecureStorageService: session decode failed: $e');
      return null;
    }
  }

  Future<void> saveAccountSession(AccountSessionData session) async {
    final encoded = jsonEncode(session.toJson());
    // Persist backup in MODE_PRIVATE app storage first so an OEM Keystore
    // exception cannot leave the user unauthenticated on next launch.
    await _writeBackupSilently(encoded);
    await _writeSecureWithRecovery(encoded);
  }

  Future<void> clearAccountSession() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_kAccountSessionBackupKey);
    } catch (_) {}
    try {
      await _storage.delete(key: _kAccountSessionKey);
    } catch (_) {
      try {
        await _storage.deleteAll();
      } catch (_) {}
    }
  }

  Future<void> _writeBackupSilently(String encoded) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kAccountSessionBackupKey, encoded);
    } catch (e) {
      debugPrint('SecureStorageService: backup write failed: $e');
    }
  }

  Future<void> _writeSecureWithRecovery(String encoded) async {
    try {
      await _storage.write(key: _kAccountSessionKey, value: encoded);
    } catch (e) {
      debugPrint('SecureStorageService: secure write failed, retrying after reset: $e');
      try {
        await _storage.deleteAll();
        await _storage.write(key: _kAccountSessionKey, value: encoded);
      } catch (_) {}
    }
  }
}
