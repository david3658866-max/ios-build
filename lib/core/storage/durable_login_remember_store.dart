import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Android 跨重装尽力保留「记住的账号密码」。
///
/// 原理：写入 SharedPreferences，并由 Auto Backup / 换机传输仅备份该文件。
/// 注意：立即卸载再装、且系统尚未备份时，Android 仍会丢数据（系统限制）。
class DurableLoginRememberStore {
  static const _phoneKey = 'im_durable_login_phone';
  static const _passwordKey = 'im_durable_login_password';
  static const _enabledKey = 'im_durable_remember_enabled';
  static const _obfuscateSeed = 'XingYuRememberLoginKey2026';

  SharedPreferences? _prefs;

  Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
  }

  String? get phone => _prefs?.getString(_phoneKey);

  String? get password {
    final raw = _prefs?.getString(_passwordKey);
    if (raw == null || raw.isEmpty) return null;
    return _deobfuscate(raw);
  }

  /// null = 从未写入。
  bool? get rememberEnabled {
    if (_prefs == null || !_prefs!.containsKey(_enabledKey)) return null;
    return _prefs!.getBool(_enabledKey);
  }

  Future<void> save({
    required String phone,
    required String password,
    required bool rememberEnabled,
  }) async {
    final p = await _ensurePrefs();
    final trimmed = phone.trim();
    if (trimmed.isNotEmpty) {
      await p.setString(_phoneKey, trimmed);
    }
    if (rememberEnabled && password.isNotEmpty) {
      await p.setString(_passwordKey, _obfuscate(password));
    } else {
      await p.remove(_passwordKey);
    }
    await p.setBool(_enabledKey, rememberEnabled);
  }

  Future<void> savePhone(String phone) async {
    final p = await _ensurePrefs();
    final trimmed = phone.trim();
    if (trimmed.isEmpty) {
      await p.remove(_phoneKey);
    } else {
      await p.setString(_phoneKey, trimmed);
    }
  }

  Future<void> clearPassword() async {
    final p = await _ensurePrefs();
    await p.remove(_passwordKey);
  }

  Future<void> clearAll() async {
    final p = await _ensurePrefs();
    await p.remove(_phoneKey);
    await p.remove(_passwordKey);
    await p.setBool(_enabledKey, false);
  }

  Future<SharedPreferences> _ensurePrefs() async {
    return _prefs ??= await SharedPreferences.getInstance();
  }

  static String _obfuscate(String plain) {
    final key = utf8.encode(_obfuscateSeed);
    final data = utf8.encode(plain);
    final out = List<int>.generate(
      data.length,
      (i) => data[i] ^ key[i % key.length],
    );
    return base64Encode(out);
  }

  static String _deobfuscate(String encoded) {
    try {
      final key = utf8.encode(_obfuscateSeed);
      final data = base64Decode(encoded);
      final out = List<int>.generate(
        data.length,
        (i) => data[i] ^ key[i % key.length],
      );
      return utf8.decode(out);
    } catch (_) {
      return '';
    }
  }
}
