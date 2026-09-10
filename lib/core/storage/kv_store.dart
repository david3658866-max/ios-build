import 'dart:convert';

import 'package:hive/hive.dart';

import '../config/app_constants.dart';
import '../line/line_config.dart';
import '../../models/login_info.dart';
import 'durable_login_remember_store.dart';
import 'secure_credential_store.dart';

/// 轻量键值存储封装（Hive）。
///
/// Token 存 [SecureCredentialStore]；Hive 仅保留会话元数据。
/// 记住的账号/密码：Secure（iOS 重装可留）+ Durable SharedPreferences（Android 备份尽力）。
/// 消息、会话、好友、群等重数据走 drift（见 app_database.dart）。
class KvStore {
  KvStore(this._box, this._secure, this._durable);

  static const String boxName = 'app_kv';

  final Box _box;
  final SecureCredentialStore _secure;
  final DurableLoginRememberStore _durable;

  SecureCredentialStore get secureCredentials => _secure;

  /// 打开 Hive box + 安全存储，并完成旧凭证迁移 / 重装回填。
  static Future<KvStore> open() async {
    Box box;
    try {
      box = await Hive.openBox(boxName).timeout(const Duration(seconds: 5));
    } catch (_) {
      try {
        await Hive.deleteBoxFromDisk(boxName);
      } catch (_) {}
      box = await Hive.openBox(boxName).timeout(const Duration(seconds: 8));
    }
    final secure = SecureCredentialStore();
    await secure.init();
    final durable = DurableLoginRememberStore();
    await durable.init();
    final store = KvStore(box, secure, durable);
    await store.migrateLegacyCredentials();
    await store.reconcileRememberedLoginAcrossReinstall();
    return store;
  }

  /// 清理 Hive 明文密码；将旧 loginInfo 内的 token 迁入安全存储。
  Future<void> migrateLegacyCredentials() async {
    await _box.delete(StorageKeys.password);

    final raw = _box.get(StorageKeys.loginInfo);
    if (raw is! String || raw.isEmpty) return;
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final access = (map['accessToken'] as String?)?.trim() ?? '';
      final refresh = (map['refreshToken'] as String?)?.trim() ?? '';
      if (refresh.isNotEmpty || access.isNotEmpty) {
        await _secure.saveTokens(
          accessToken: access.isNotEmpty
              ? access
              : (_secure.accessToken ?? ''),
          refreshToken: refresh.isNotEmpty
              ? refresh
              : (_secure.refreshToken ?? ''),
        );
      }
      map['accessToken'] = '';
      map['refreshToken'] = '';
      await _box.put(StorageKeys.loginInfo, jsonEncode(map));
    } catch (_) {}
  }

  /// 重装后 Hive 为空但 Keychain/备份可能仍有数据：清会话 token，回填账号密码。
  ///
  /// 注意：升级安装时 Hive 仍在，不可清 token（否则会整批被迫重新登录）。
  Future<void> reconcileRememberedLoginAcrossReinstall() async {
    final installed = _box.get(StorageKeys.appInstallMarker) == true;
    if (!installed) {
      final hiveHasSessionMeta = _box.get(StorageKeys.loginInfo) != null ||
          getLoginInfo() != null;
      if (!hiveHasSessionMeta) {
        // 新装或重装：iOS Keychain 可能残留旧 token，清掉以免误自动登录。
        await _secure.clear();
        await _box.delete(StorageKeys.loginInfo);
        await _box.delete(StorageKeys.devId);
      }
      await _box.put(StorageKeys.appInstallMarker, true);
    }
    await _hydrateRememberedLogin();
  }

  /// 从 Secure / Durable / Hive 合并记住的登录信息，并双写对齐。
  Future<void> _hydrateRememberedLogin() async {
    final hivePhone = (loginPhone ?? '').trim();
    final securePhone = (_secure.rememberedPhone ?? '').trim();
    final durablePhone = (_durable.phone ?? '').trim();
    final phone = hivePhone.isNotEmpty
        ? hivePhone
        : (securePhone.isNotEmpty ? securePhone : durablePhone);

    final remember = _secure.rememberPasswordEnabled ??
        _durable.rememberEnabled ??
        (_box.get(StorageKeys.rememberPassword) as bool?) ??
        true;

    String password = '';
    if (remember) {
      final fromSecure = _secure.rememberedPassword ?? '';
      final fromDurable = _durable.password ?? '';
      password = fromSecure.isNotEmpty ? fromSecure : fromDurable;
    }

    if (phone.isNotEmpty) {
      await _box.put(StorageKeys.loginPhone, phone);
    }
    await _box.put(StorageKeys.rememberPassword, remember);

    if (phone.isNotEmpty) {
      await _secure.saveRememberedPhone(phone);
    }
    await _secure.saveRememberPasswordEnabled(remember);

    if (remember && password.isNotEmpty) {
      await _secure.saveRememberedPassword(password);
      await _durable.save(
        phone: phone,
        password: password,
        rememberEnabled: true,
      );
    } else {
      if (!remember) {
        await _secure.clearRememberedPassword();
      }
      await _durable.save(
        phone: phone,
        password: '',
        rememberEnabled: remember,
      );
    }
  }

  // ---- 登录信息 ----

  LoginInfo? getLoginInfo() {
    final access = _secure.accessToken?.trim() ?? '';
    final refresh = _secure.refreshToken?.trim() ?? '';
    final raw = _box.get(StorageKeys.loginInfo);

    Map<String, dynamic> meta = {};
    if (raw is String && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          meta = Map<String, dynamic>.from(decoded);
        }
      } catch (_) {}
    }

    // 兼容未迁移的旧数据：Hive 里仍可能短暂带有 token。
    final hiveAccess = (meta['accessToken'] as String?)?.trim() ?? '';
    final hiveRefresh = (meta['refreshToken'] as String?)?.trim() ?? '';
    final resolvedAccess = access.isNotEmpty ? access : hiveAccess;
    final resolvedRefresh = refresh.isNotEmpty ? refresh : hiveRefresh;
    if (resolvedAccess.isEmpty && resolvedRefresh.isEmpty) {
      return null;
    }

    return LoginInfo(
      accessToken: resolvedAccess,
      refreshToken: resolvedRefresh,
      userId: _asInt(meta['userId']),
      accessTokenExpiresIn: _asInt(meta['accessTokenExpiresIn']),
      refreshTokenExpiresIn: _asInt(meta['refreshTokenExpiresIn']),
      deviceId: meta['deviceId']?.toString(),
    );
  }

  Future<void> setLoginInfo(LoginInfo info) async {
    await _secure.saveTokens(
      accessToken: info.accessToken,
      refreshToken: info.refreshToken,
    );
    final meta = <String, dynamic>{
      'accessToken': '',
      'refreshToken': '',
      'userId': info.userId,
      'accessTokenExpiresIn': info.accessTokenExpiresIn,
      'refreshTokenExpiresIn': info.refreshTokenExpiresIn,
      if (info.deviceId != null) 'deviceId': info.deviceId,
    };
    await _box.put(StorageKeys.loginInfo, jsonEncode(meta));
    await syncDevIdFromLoginInfo();
  }

  Future<void> clearLoginInfo() async {
    await _secure.clear();
    await _box.delete(StorageKeys.loginInfo);
    await _box.delete(StorageKeys.devId);
  }

  String? get accessToken => getLoginInfo()?.accessToken;

  // ---- 设备唯一标识（仅服务端登录后写入，禁止客户端自造） ----

  Future<void> setDevId(String deviceId) async {
    if (deviceId.isEmpty) return;
    await _box.put(StorageKeys.devId, deviceId);
  }

  String get devId => (_box.get(StorageKeys.devId) as String?) ?? '';

  String get effectiveDevId {
    final stored = devId.trim();
    if (stored.isNotEmpty) return stored;
    return getLoginInfo()?.deviceId?.trim() ?? '';
  }

  Future<void> syncDevIdFromLoginInfo() async {
    final fromLogin = getLoginInfo()?.deviceId?.trim();
    if (fromLogin != null && fromLogin.isNotEmpty) {
      await setDevId(fromLogin);
    }
  }

  // ---- 当前线路 ----

  String getLineId() {
    final raw = (_box.get(StorageKeys.lineId) as String?) ?? kDefaultLine.id;
    return normalizeLegacyLineId(raw);
  }

  Future<void> setLineId(String lineId) =>
      _box.put(StorageKeys.lineId, lineId);

  String? get lineConfigVersion =>
      _box.get(StorageKeys.lineConfigVersion) as String?;

  String? get lineConfigJson =>
      _box.get(StorageKeys.lineConfigJson) as String?;

  Future<void> setLineConfigCache({
    required String version,
    required String linesJson,
  }) async {
    await _box.put(StorageKeys.lineConfigVersion, version);
    await _box.put(StorageKeys.lineConfigJson, linesJson);
  }

  /// 线路探活健康记忆（跨启动：通优先、失败降级）。
  Map<String, dynamic> get lineProbeHealthRaw {
    final raw = _box.get(StorageKeys.lineProbeHealth);
    if (raw is! String || raw.isEmpty) return const {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return Map<String, dynamic>.from(decoded);
      }
    } catch (_) {}
    return const {};
  }

  Future<void> setLineProbeHealthJson(String json) async {
    await _box.put(StorageKeys.lineProbeHealth, json);
    await flush();
  }

  int? get lastBatchProbeAtMs {
    final v = _box.get(StorageKeys.lastBatchProbeAtMs);
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v);
    return null;
  }

  Future<void> setLastBatchProbeAtMs(int ms) async {
    await _box.put(StorageKeys.lastBatchProbeAtMs, ms);
  }

  // ---- 当前用户缓存 ----

  Map<String, dynamic>? getUserInfo() {
    final raw = _box.get(StorageKeys.userInfo);
    if (raw is! String || raw.isEmpty) return null;
    try {
      return jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  Future<void> setUserInfo(Map<String, dynamic> info) =>
      _box.put(StorageKeys.userInfo, jsonEncode(info));

  Future<void> clearUserInfo() => _box.delete(StorageKeys.userInfo);

  // ---- 登录页回填：手机号 Hive+Secure+Durable；密码 Secure/Durable ----

  String? get loginPhone {
    final hive = (_box.get(StorageKeys.loginPhone) as String?)?.trim() ?? '';
    if (hive.isNotEmpty) return hive;
    final secure = (_secure.rememberedPhone ?? '').trim();
    if (secure.isNotEmpty) return secure;
    final durable = (_durable.phone ?? '').trim();
    return durable.isEmpty ? null : durable;
  }

  /// 记住的密码（Keystore/Keychain / 备份恢复后可读）。
  String? get savedPassword {
    final secure = _secure.rememberedPassword ?? '';
    if (secure.isNotEmpty) return secure;
    final durable = _durable.password ?? '';
    return durable.isEmpty ? null : durable;
  }

  /// 登录页「记住密码」：从未写过时默认勾选。
  bool get rememberPasswordEnabled {
    final v = _box.get(StorageKeys.rememberPassword);
    if (v == null) return true;
    return v == true;
  }

  Future<void> setRememberPasswordEnabled(bool enabled) async {
    await _box.put(StorageKeys.rememberPassword, enabled);
    await _secure.saveRememberPasswordEnabled(enabled);
    final phone = (loginPhone ?? '').trim();
    if (!enabled) {
      await _secure.clearRememberedPassword();
      await _box.delete(StorageKeys.password);
      await _durable.save(
        phone: phone,
        password: '',
        rememberEnabled: false,
      );
    } else {
      final pwd = savedPassword ?? '';
      await _durable.save(
        phone: phone,
        password: pwd,
        rememberEnabled: true,
      );
    }
  }

  Future<void> setLoginPhone(String phone) async {
    final p = phone.trim();
    await _box.put(StorageKeys.loginPhone, p);
    await _secure.saveRememberedPhone(p);
    await _durable.savePhone(p);
  }

  /// 登录/注册成功后记住账号，退出登录仍保留以便回填。
  Future<void> rememberLoginCredentials({
    required String phone,
    required String password,
  }) async {
    final p = phone.trim();
    if (p.isNotEmpty) {
      await _box.put(StorageKeys.loginPhone, p);
      await _secure.saveRememberedPhone(p);
    }
    await _box.put(StorageKeys.rememberPassword, true);
    await _secure.saveRememberPasswordEnabled(true);
    await _secure.saveRememberedPassword(password);
    await _durable.save(
      phone: p,
      password: password,
      rememberEnabled: true,
    );
    // 禁止 Hive 明文残留。
    await _box.delete(StorageKeys.password);
  }

  /// 改密后同步本机记住的密码（含 Android 备份副本）。
  Future<void> setPassword(String pwd) async {
    await _secure.saveRememberedPassword(pwd);
    if (!rememberPasswordEnabled) return;
    await _durable.save(
      phone: (loginPhone ?? '').trim(),
      password: pwd,
      rememberEnabled: true,
    );
  }

  Future<void> clearCredentials() async {
    await _box.delete(StorageKeys.loginPhone);
    await _box.delete(StorageKeys.password);
    await _secure.clearRememberedLogin();
    await _durable.clearAll();
  }

  /// 仅清 Hive 明文密码残留；记住密码走 [clearCredentials] / secure clear。
  Future<void> clearStoredPassword() => _box.delete(StorageKeys.password);

  // ---- 首次引导 ----

  bool get hasSeenOnboarding =>
      _box.get(StorageKeys.hasSeenOnboarding) == true;

  Future<void> setHasSeenOnboarding(bool value) =>
      _box.put(StorageKeys.hasSeenOnboarding, value);

  int? get onboardingInstallMs {
    final v = _box.get(StorageKeys.onboardingInstallMs);
    if (v is int) return v;
    if (v is num) return v.toInt();
    return null;
  }

  /// 绑定当前安装：安装时间变化或不一致时清空「已看引导」（防备份误恢复）。
  Future<void> syncOnboardingForInstall(int installMs) async {
    if (installMs <= 0) return;
    final prev = onboardingInstallMs;
    if (prev == installMs) return;
    await _box.put(StorageKeys.onboardingInstallMs, installMs);
    await _box.put(StorageKeys.hasSeenOnboarding, false);
  }

  // ---- 通用 ----

  T? get<T>(String key) => _box.get(key) as T?;

  Future<void> set(String key, Object value) => _box.put(key, value);

  /// 强制刷盘，避免 kill -9 / 闪退时诊断标记仍停在内存。
  Future<void> flush() => _box.flush();

  Future<void> remove(String key) => _box.delete(key);

  static int _asInt(dynamic v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v) ?? 0;
    return 0;
  }
}
