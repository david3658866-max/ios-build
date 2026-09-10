import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Platform secure storage for tokens + remembered login credentials
/// (Android Keystore / iOS Keychain).
///
/// In-memory cache keeps KvStore getters synchronous after [init].
///
/// 重装差异：
/// - iOS Keychain 默认会保留本类写入的账号/密码，会话 token 在首启会被主动清掉。
/// - Android 卸载会清 Keystore；跨重装依赖 [DurableLoginRememberStore] + 系统备份。
class SecureCredentialStore {
  SecureCredentialStore({FlutterSecureStorage? storage})
      : _storage = storage ?? const FlutterSecureStorage();

  static const String _accessKey = 'im_access_token';
  static const String _refreshKey = 'im_refresh_token';
  static const String _rememberedPasswordKey = 'im_remembered_password';
  static const String _rememberedPhoneKey = 'im_remembered_phone';
  static const String _rememberEnabledKey = 'im_remember_password_enabled';

  final FlutterSecureStorage _storage;
  String? _accessToken;
  String? _refreshToken;
  String? _rememberedPassword;
  String? _rememberedPhone;
  bool? _rememberPasswordEnabled;

  String? get accessToken => _accessToken;
  String? get refreshToken => _refreshToken;
  String? get rememberedPassword => _rememberedPassword;
  String? get rememberedPhone => _rememberedPhone;

  /// null 表示从未写过，业务层按默认勾选 true 处理。
  bool? get rememberPasswordEnabled => _rememberPasswordEnabled;

  bool get hasRefreshToken =>
      _refreshToken != null && _refreshToken!.trim().isNotEmpty;

  Future<void> init() async {
    try {
      _accessToken = await _storage.read(key: _accessKey);
      _refreshToken = await _storage.read(key: _refreshKey);
      _rememberedPassword = await _storage.read(key: _rememberedPasswordKey);
      _rememberedPhone = await _storage.read(key: _rememberedPhoneKey);
      final enabledRaw = await _storage.read(key: _rememberEnabledKey);
      if (enabledRaw == '1') {
        _rememberPasswordEnabled = true;
      } else if (enabledRaw == '0') {
        _rememberPasswordEnabled = false;
      } else {
        _rememberPasswordEnabled = null;
      }
    } catch (_) {
      _accessToken = null;
      _refreshToken = null;
      _rememberedPassword = null;
      _rememberedPhone = null;
      _rememberPasswordEnabled = null;
    }
  }

  Future<void> saveTokens({
    required String accessToken,
    required String refreshToken,
  }) async {
    _accessToken = accessToken;
    _refreshToken = refreshToken;
    try {
      await _storage.write(key: _accessKey, value: accessToken);
      await _storage.write(key: _refreshKey, value: refreshToken);
    } catch (_) {
      // 单测无插件、或系统 Keystore 异常时，仍保留内存中的会话 token。
    }
  }

  Future<void> saveRememberedPhone(String phone) async {
    final p = phone.trim();
    if (p.isEmpty) {
      _rememberedPhone = null;
      try {
        await _storage.delete(key: _rememberedPhoneKey);
      } catch (_) {}
      return;
    }
    _rememberedPhone = p;
    try {
      await _storage.write(key: _rememberedPhoneKey, value: p);
    } catch (_) {}
  }

  /// 登录成功后记住密码，供登录页回填；登出不清。
  /// 不 trim：与登录提交使用的原文一致。
  Future<void> saveRememberedPassword(String password) async {
    if (password.isEmpty) {
      await clearRememberedPassword();
      return;
    }
    _rememberedPassword = password;
    try {
      await _storage.write(key: _rememberedPasswordKey, value: password);
    } catch (_) {
      // Keystore 异常时仍保留内存值，本会话可回填。
    }
  }

  Future<void> saveRememberPasswordEnabled(bool enabled) async {
    _rememberPasswordEnabled = enabled;
    try {
      await _storage.write(
        key: _rememberEnabledKey,
        value: enabled ? '1' : '0',
      );
    } catch (_) {}
  }

  Future<void> clearRememberedPassword() async {
    _rememberedPassword = null;
    try {
      await _storage.delete(key: _rememberedPasswordKey);
    } catch (_) {}
  }

  Future<void> clearRememberedLogin() async {
    _rememberedPhone = null;
    _rememberedPassword = null;
    _rememberPasswordEnabled = false;
    try {
      await _storage.delete(key: _rememberedPhoneKey);
      await _storage.delete(key: _rememberedPasswordKey);
      await _storage.write(key: _rememberEnabledKey, value: '0');
    } catch (_) {}
  }

  /// 仅清会话 token，不影响记住的账号/密码。
  Future<void> clear() async {
    _accessToken = null;
    _refreshToken = null;
    try {
      await _storage.delete(key: _accessKey);
      await _storage.delete(key: _refreshKey);
    } catch (_) {}
  }
}
