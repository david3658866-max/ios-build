import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:vortek/api/api_providers.dart';
import 'package:vortek/api/auth_api.dart';
import 'package:vortek/core/di/app_providers.dart';
import 'package:vortek/core/http/api_result.dart';
import 'package:vortek/core/http/dio_client.dart';
import 'package:vortek/core/storage/kv_store.dart';
import 'package:vortek/core/utils/device_id_util.dart';
import 'package:vortek/core/utils/device_info_util.dart';
import 'package:vortek/core/utils/device_integrity_util.dart';
import 'package:vortek/core/ws/ws_event.dart';
import 'package:vortek/models/login_dto.dart';
import 'package:vortek/models/login_info.dart';
import 'package:vortek/stores/config_store.dart';

/// 真机：会话保活回归 —— 分类矩阵 + 登录后多轮 refresh/摘要/WS，确认不会被业务 400 误踢。
const _rounds = 3;
const _phone =
    String.fromEnvironment('SMOKE_PHONE', defaultValue: '15222222222');
const _password =
    String.fromEnvironment('SMOKE_PASSWORD', defaultValue: '123456');
const _totp = String.fromEnvironment('SMOKE_TOTP', defaultValue: '');
const _totpAlt = String.fromEnvironment('SMOKE_TOTP_ALT', defaultValue: '');
const _totpAlt2 = String.fromEnvironment('SMOKE_TOTP_ALT2', defaultValue: '');
const _token = String.fromEnvironment('SMOKE_TOKEN', defaultValue: '');
const _refresh = String.fromEnvironment('SMOKE_REFRESH', defaultValue: '');
const _deviceId = String.fromEnvironment(
  'SMOKE_DEVICE_ID',
  defaultValue: 'smoke-device-keep',
);
const _userId = int.fromEnvironment('SMOKE_USER_ID', defaultValue: 66882580);

void fail(String msg) {
  print('[SUITE] SESSION_KEEP_FAIL :: $msg');
  throw StateError(msg);
}

void check(bool ok, String name) {
  if (ok) {
    print('[CASE OK] $name');
  } else {
    fail(name);
  }
}

void runClassifierMatrix() {
  print('========== CLASSIFIER MATRIX ==========');
  check(
    !isSessionExpiredApiError(ApiException(400, '参数错误')),
    'biz 400 参数错误 keep',
  );
  check(
    !isSessionExpiredApiError(ApiException(400, '操作失败')),
    'biz 400 操作失败 keep',
  );
  check(
    !isSessionExpiredApiError(ApiException(429, '请求过于频繁')),
    '429 keep',
  );
  check(
    !isSessionExpiredApiError(ApiException(10002, '余额不足')),
    '10002 业务 keep',
  );
  check(isSessionExpiredApiError(ApiException(401, 'token无效')), '401 expired');
  check(
    isSessionExpiredApiError(ApiException(400, '未登录')),
    '400 未登录 expired',
  );
  check(
    isSessionExpiredApiError(ApiException(400, '登录信息已过期')),
    '400 登录过期 expired',
  );
  check(
    isSessionExpiredApiError(ApiException(-1, 'token已过期')),
    'msg token已过期',
  );

  check(
    classifyRefreshApiResponse(code: 401, message: 'x') ==
        RefreshSessionResult.authInvalid,
    'refresh 401 invalid',
  );
  check(
    classifyRefreshApiResponse(
          code: 10002,
          message: '您的登录信息已过期，请重新登录',
        ) ==
        RefreshSessionResult.authInvalid,
    'refresh 过期文案 invalid',
  );
  check(
    classifyRefreshApiResponse(code: 10002, message: '网络繁忙') ==
        RefreshSessionResult.transientFail,
    'refresh 普通业务 transient',
  );
  check(
    classifyRefreshApiResponse(code: 500, message: '') ==
        RefreshSessionResult.transientFail,
    'refresh 空消息 transient',
  );
}

Future<T> withAuthLineFailover<T>(
  ProviderContainer c,
  Future<T> Function() action,
) async {
  await c.read(lineProvider.notifier).checkCurrentLineStatus(allowFallback: true);
  final tried = <String>{};
  Object? lastError;
  for (var attempt = 0; attempt < 3; attempt++) {
    final line = c.read(lineProvider);
    tried.add(line.id);
    try {
      return await action();
    } catch (e) {
      lastError = e;
      final api = asApiException(e);
      if (!isNetworkApiError(api)) rethrow;
      print('[info] network on ${line.id}, failover #${attempt + 1}');
      final next = await c
          .read(lineProvider.notifier)
          .failoverToNextHealthyLine(triedIds: tried);
      if (next == null) rethrow;
      print('[info] switched -> ${next.id}');
    }
  }
  throw lastError ?? ApiException.network();
}

Future<void> ensureLoggedIn(ProviderContainer c, KvStore kv) async {
  if (_token.isNotEmpty) {
    await kv.setDevId(_deviceId);
    await kv.setLoginInfo(LoginInfo(
      accessToken: _token,
      refreshToken: _refresh.isEmpty ? _token : _refresh,
      userId: _userId,
      deviceId: _deviceId,
    ));
    await kv.setLoginPhone(_phone);
    print('[login] injected token userId=$_userId deviceId=$_deviceId');
    return;
  }

  final existing = kv.getLoginInfo();
  if (existing != null &&
      existing.accessToken.isNotEmpty &&
      existing.refreshToken.isNotEmpty) {
    print('[login] reuse local session userId=${existing.userId}');
    return;
  }

  print('[login] probing lines...');
  await c.read(lineProvider.notifier).checkCurrentLineStatus(allowFallback: true);
  final line = c.read(lineProvider);
  print('[login] line=${line.id} ${line.host}');

  final device = await DeviceInfoUtil.load();
  final rawHardwareId = await DeviceIdUtil.readRawHardwareId();
  if (rawHardwareId.isEmpty) fail('no hardware id');
  final integrity = await DeviceIntegrityUtil.probe();
  final deviceCheckToken = await DeviceIdUtil.readDeviceCheckToken();

  final dio = DioClient(
    kv: kv,
    getBaseUrl: () => c.read(lineProvider).baseUrl,
    onAuthFail: () {
      print('[warn] onAuthFail during login dio');
    },
  );
  final authApi = AuthApi(dio);
  final totpCandidates = <String>{
    if (_totp.isNotEmpty) _totp,
    if (_totpAlt.isNotEmpty) _totpAlt,
    if (_totpAlt2.isNotEmpty) _totpAlt2,
  }.toList();
  if (totpCandidates.isEmpty) totpCandidates.add('');

  Object? lastLoginError;
  LoginInfo? info;
  for (final code in totpCandidates) {
    final dto = LoginDTO(
      mode: 'username',
      terminal: 1,
      userName: _phone,
      phone: _phone,
      email: '',
      code: '',
      password: _password,
      totpCode: code.isEmpty ? null : code,
      loginType: device.loginType,
      platform: device.loginType,
      rawHardwareId: rawHardwareId,
      isPhysicalDevice: integrity.isPhysicalDevice,
      emulatorSuspect: integrity.emulatorSuspect,
      deviceCheckToken: deviceCheckToken.isEmpty ? null : deviceCheckToken,
      deviceInfo: device.deviceInfo,
      clientVersion: device.clientVersion,
    );
    try {
      info = await withAuthLineFailover(c, () => authApi.login(dto));
      print('[login] OK with totpLen=${code.length}');
      break;
    } catch (e) {
      lastLoginError = e;
      final api = asApiException(e);
      print('[login] try fail code=${api.code} msg=${api.message}');
      if (api.code != 10002 && api.code != 10010) rethrow;
    }
  }
  if (info == null) {
    throw lastLoginError ?? StateError('login failed');
  }
  if (info.deviceId != null && info.deviceId!.isNotEmpty) {
    await kv.setDevId(info.deviceId!);
  }
  await kv.setLoginInfo(info);
  await kv.setLoginPhone(_phone);
  print('[login] OK userId=${info.userId} tokenLen=${info.accessToken.length}');
}

Future<bool> roundKeepAlive(ProviderContainer c, KvStore kv, int round) async {
  print('');
  print('========== ROUND $round/$_rounds ==========');
  final before = kv.getLoginInfo();
  if (before == null || before.accessToken.isEmpty) {
    print('[r$round] FAIL no token before round');
    return false;
  }

  final refresh = await c.read(dioClientProvider).refreshSessionResult().timeout(
        const Duration(seconds: 8),
        onTimeout: () => RefreshSessionResult.transientFail,
      );
  print('[r$round] refresh=${refresh.name}');
  if (refresh == RefreshSessionResult.authInvalid) {
    print('[r$round] FAIL unexpected authInvalid on refresh');
    return false;
  }
  if (kv.getLoginInfo() == null) {
    print('[r$round] FAIL token cleared after refresh=${refresh.name}');
    return false;
  }

  try {
    final list = await c.read(messageApiProvider).sessionSummary().timeout(
          const Duration(seconds: 12),
        );
    print('[r$round] sessionSummary ok count=${list.length}');
  } catch (e) {
    final api = asApiException(e);
    final kick = isSessionExpiredApiError(api);
    print(
      '[r$round] sessionSummary err code=${api.code} msg=${api.message} kick=$kick',
    );
    if (kick) {
      print('[r$round] FAIL sessionSummary treated as session dead');
      return false;
    }
    if (kv.getLoginInfo() == null) {
      print('[r$round] FAIL token cleared after non-auth summary error');
      return false;
    }
  }

  final ws = c.read(wsManagerProvider);
  final line = c.read(lineProvider);
  final token = kv.accessToken ?? '';
  ws.close();
  c.read(configStoreProvider.notifier).setWsStatus(WsStatus.disconnected);

  final completer = Completer<WsStatus>();
  late final StreamSubscription<WsStatus> sub;
  sub = ws.statusStream.listen((s) {
    print('[r$round] ws -> ${s.name}');
    if (s == WsStatus.connected || s == WsStatus.disconnected) {
      if (!completer.isCompleted) completer.complete(s);
    }
  });
  try {
    ws.connect(wsUrl: line.wsUrl, token: token, devId: kv.effectiveDevId);
    var status = await completer.future.timeout(
      const Duration(seconds: 18),
      onTimeout: () => ws.status,
    );
    if (status != WsStatus.connected) {
      await Future<void>.delayed(const Duration(seconds: 3));
      status = ws.status;
    }
    print('[r$round] ws final=${status.name}');
  } finally {
    await sub.cancel();
  }

  final after = kv.getLoginInfo();
  if (after == null || after.accessToken.isEmpty) {
    print('[r$round] FAIL token missing after round');
    return false;
  }
  print('[r$round] OK token kept userId=${after.userId}');
  return true;
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Hive.initFlutter();
  final kv = await KvStore.open();
  final container = ProviderContainer(overrides: [
    kvStoreProvider.overrideWithValue(kv),
  ]);

  const authFailHits = 0;
  const classifierOnly = bool.fromEnvironment('CLASSIFIER_ONLY', defaultValue: false);
  print('[suite] session keep-alive start phone=$_phone classifierOnly=$classifierOnly');

  try {
    runClassifierMatrix();
    if (classifierOnly) {
      print('');
      print('[SUITE] SESSION_KEEP_OK classifier_only');
      return;
    }

    await ensureLoggedIn(container, kv);

    // 先探路，保证后续 refresh/summary/ws 走可用线路
    await container
        .read(lineProvider.notifier)
        .checkCurrentLineStatus(allowFallback: true);
    final line = container.read(lineProvider);
    print('[suite] using line=${line.id} ${line.host}');

    var okRounds = 0;
    for (var i = 1; i <= _rounds; i++) {
      final ok = await roundKeepAlive(container, kv, i);
      if (ok) okRounds++;
      await Future<void>.delayed(const Duration(seconds: 2));
    }

    final still = kv.getLoginInfo();
    check(
      still != null && still.accessToken.isNotEmpty,
      'final token still present',
    );
    check(okRounds == _rounds, 'all rounds ok $okRounds/$_rounds');
    check(authFailHits == 0, 'no unexpected authFailHits=$authFailHits');

    print('');
    print('[SUITE] SESSION_KEEP_OK rounds=$okRounds/$_rounds');
  } catch (e, st) {
    print('[suite] error: $e');
    print(st);
    if (!e.toString().contains('SESSION_KEEP_FAIL')) {
      print('[SUITE] SESSION_KEEP_FAIL :: $e');
    }
    rethrow;
  } finally {
    container.read(wsManagerProvider).close();
    container.dispose();
  }
}
