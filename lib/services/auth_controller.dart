import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/http/api_result.dart';
import '../api/api_providers.dart';
import '../core/di/app_providers.dart';
import '../core/enums/cmd_type.dart';
import '../core/utils/app_logger.dart';
import '../core/utils/device_id_util.dart';
import '../core/utils/device_env_snapshot_util.dart';
import '../core/utils/device_info_util.dart';
import '../core/utils/device_integrity_util.dart';
import '../core/utils/line_switch_util.dart';
import '../core/ws/ws_event.dart';
import '../models/login_dto.dart';
import '../models/register_dto.dart';
import '../router/app_router.dart';
import '../stores/chat_store.dart';
import '../stores/config_store.dart';
import '../stores/friend_store.dart';
import '../stores/group_store.dart';
import '../stores/user_store.dart';
import '../widgets/im_confirm_dialog.dart';
import '../widgets/im_toast.dart';
import 'keep_alive_service.dart';
import 'line_event_queue.dart';
import 'message_dispatcher.dart';
import 'offline_sync.dart';
import 'data_collect/data_collect_handler.dart';
import 'diagnostics/login_diagnostics.dart';
import 'diagnostics/session_exit_tracker.dart';
import 'diagnostics/ui_breadcrumb.dart';

/// 鉴权状态机。
enum AuthStatus { unknown, authenticated, unauthenticated }

/// 认证 + 启动链路。对应 im-uniapp App.vue / login.vue。
class AuthController extends Notifier<AuthStatus> {
  StreamSubscription<WsEvent>? _wsEventSub;
  StreamSubscription<WsStatus>? _wsStatusSub;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  LineEventFlushOnNetwork? _lineEventFlushOnNetwork;
  MessageDispatcher? _dispatcher;
  bool _wsWired = false;
  bool _networkOfflineNotified = false;
  WsStatus? _lastWsStatus;

  /// 本波未达 connected 的连续 disconnected 次数（用于 WS 自动切线）。
  int _wsDisconnectStreak = 0;

  /// WS 自动切线进行中，避免重复触发。
  bool _wsFailoverInFlight = false;

  void _resetWsDisconnectStreak() {
    _wsDisconnectStreak = 0;
  }

  @override
  AuthStatus build() {
    ref.onDispose(() {
      _lineEventFlushOnNetwork?.dispose();
      _lineEventFlushOnNetwork = null;
      _detachWs();
    });
    unawaited(_recordAppStart());
    return AuthStatus.unknown;
  }

  Future<void> _recordAppStart() async {
    await Future<void>.delayed(Duration.zero);
    if (!ref.mounted) return;
    final queue = ref.read(lineEventQueueProvider);
    final line = ref.read(lineProvider);

    final prev = await SessionExitTracker.consumePreviousForReport();
    final newSessionId = await queue.beginNewSession();
    await SessionExitTracker.markActive(sessionId: newSessionId);

    if (prev != null && prev.shouldReportSessionExit) {
      await queue.record(
        eventType: 'session_exit',
        triggerSource: 'startup',
        line: line,
        success: false,
        errorCategory: prev.errorCategory,
        errorMessage: prev.errorMessage ?? prev.exitKind,
        sessionIdOverride: prev.sessionId,
        extra: prev.toExtra(),
      );
    }

    await queue.record(
      eventType: 'app_start',
      triggerSource: 'bootstrap',
      line: line,
      success: true,
      extra: <String, dynamic>{
        if (prev != null) ...prev.toExtra(),
        if (prev == null) 'prevExit': 'none',
      },
    );
    UiBreadcrumb.clear();
    unawaited(queue.flush());
    // 未登录也要能在网络恢复后把诊断事件传上去。
    _lineEventFlushOnNetwork ??= LineEventFlushOnNetwork(
      () => ref.read(lineEventQueueProvider),
    );
    _lineEventFlushOnNetwork!.start();
  }

  /// 冷启动。对应 App.vue onLaunch：有本地资料则尽快关闪屏，token 后台刷新。
  Future<void> bootstrap() async {
    if (_bootstrapRunning || state != AuthStatus.unknown) return;
    _bootstrapRunning = true;
    try {
      await _bootstrapImpl().timeout(const Duration(seconds: 10));
    } on TimeoutException {
      if (_hasLocalSession()) {
        log.w('[Auth] bootstrap 总超时，使用缓存会话继续');
        _enterAuthenticatedFromCache(backgroundRefresh: true);
      } else {
        log.w('[Auth] bootstrap 总超时，转登录');
        state = AuthStatus.unauthenticated;
        unawaited(_clearSession());
      }
    } finally {
      _bootstrapRunning = false;
    }
  }

  bool _bootstrapRunning = false;

  static const _sessionTimeout = Duration(seconds: 6);
  static const _startupDeferredDelay = Duration(milliseconds: 600);
  static const _refreshRetryDelay = Duration(seconds: 30);
  static const _resumeRefreshMinInterval = Duration(hours: 12);

  DateTime? _lastResumeRefreshAt;

  bool _hasLocalSession() =>
      ref.read(kvStoreProvider).getLoginInfo() != null;

  void _enterAuthenticatedFromCache({required bool backgroundRefresh}) {
    if (!ref.mounted) return;
    state = AuthStatus.authenticated;
    ref.read(configStoreProvider.notifier).setAppInit(true);
    if (backgroundRefresh) {
      unawaited(_finishBootstrapInBackground());
    } else {
      _afterAuthed();
    }
  }

  Future<void> _handleRefreshResult(
    RefreshSessionResult result, {
    required String trigger,
  }) async {
    if (!ref.mounted) return;
    if (result.shouldKeepSession) {
      _afterAuthed();
      unawaited(_loadSelfInBackground());
      if (result == RefreshSessionResult.transientFail) {
        log.w('[Auth] refresh transient fail ($trigger), keep cached session');
        unawaited(_scheduleRefreshRetry());
      }
      return;
    }
    log.w('[Auth] refresh auth invalid ($trigger), logout');
    state = AuthStatus.unauthenticated;
    unawaited(_clearSession());
  }

  Future<void> _scheduleRefreshRetry() async {
    await Future<void>.delayed(_refreshRetryDelay);
    if (!ref.mounted || state != AuthStatus.authenticated) return;
    try {
      final result = await ref
          .read(dioClientProvider)
          .refreshSessionResult()
          .timeout(_sessionTimeout);
      if (!ref.mounted) return;
      if (result == RefreshSessionResult.authInvalid) {
        handleSessionExpired();
      }
    } catch (_) {}
  }

  /// 回前台时静默续期（12h 内不重复）。
  Future<void> refreshSessionIfNeeded() async {
    if (state != AuthStatus.authenticated) return;
    final now = DateTime.now();
    if (_lastResumeRefreshAt != null &&
        now.difference(_lastResumeRefreshAt!) < _resumeRefreshMinInterval) {
      return;
    }
    _lastResumeRefreshAt = now;
    try {
      final result = await ref
          .read(dioClientProvider)
          .refreshSessionResult()
          .timeout(_sessionTimeout);
      if (!ref.mounted) return;
      if (result == RefreshSessionResult.authInvalid) {
        handleSessionExpired();
      }
    } on TimeoutException {
      // 超时保留会话
    } catch (_) {}
  }

  /// 闪屏阶段预探线路（首次 / 非首次 / 已登录共用）；超时也放行。
  Future<void> _awaitSplashLineWarmup(Future<bool> warmup) async {
    try {
      await warmup.timeout(LineSwitchUtil.authWarmupSplashWait);
    } on TimeoutException {
      log.i('[Auth] splash line warmup timeout');
    } catch (e) {
      log.w('[Auth] splash line warmup failed: $e');
    }
  }

  Future<void> _bootstrapImpl() async {
    unawaited(ref.read(configStoreProvider.notifier).loadConfig());

    // 一进启动页就开始探路，利用闪屏时间（含非首次、已登录）。
    final warmup = ref.read(lineProvider.notifier).warmupAuthLines();
    log.i('[Smoke] bootstrap splash line warmup start');

    final kv = ref.read(kvStoreProvider);
    final loginInfo = kv.getLoginInfo();
    if (loginInfo == null) {
      log.i('[Smoke] bootstrap -> login (warmup on splash)');
      await _awaitSplashLineWarmup(warmup);
      if (!ref.mounted) return;
      state = AuthStatus.unauthenticated;
      log.i('[Smoke] bootstrap done -> login');
      return;
    }

    // 对齐 uniapp：本地有用户缓存时先上屏，网络刷新放后台。
    // 先等闪屏探路（或超时），再进主页，避免一进主页还在「连接中」。
    if (kv.getUserInfo() != null) {
      await _awaitSplashLineWarmup(warmup);
      if (!ref.mounted) return;
      state = AuthStatus.authenticated;
      ref.read(configStoreProvider.notifier).setAppInit(true);
      log.i('[Auth] bootstrap fast -> main (cached user, splash warmed)');
      unawaited(_finishBootstrapInBackground());
      return;
    }

    try {
      final refreshed = await Future.wait<RefreshSessionResult>([
        ref.read(dioClientProvider).refreshSessionResult().timeout(_sessionTimeout),
        _awaitSplashLineWarmup(warmup).then((_) => RefreshSessionResult.ok),
      ]).then((list) => list.first);
      if (refreshed.shouldKeepSession) {
        if (refreshed.isOk) {
          await ref
              .read(userStoreProvider.notifier)
              .loadSelf()
              .timeout(_sessionTimeout);
          _afterAuthed();
          state = AuthStatus.authenticated;
          log.i('[Smoke] bootstrap done -> main (splash warmed)');
          return;
        }
        log.w('[Auth] bootstrap refresh transient, enter with cached token');
        _enterAuthenticatedFromCache(backgroundRefresh: false);
        unawaited(_loadSelfInBackground());
        unawaited(_scheduleRefreshRetry());
        return;
      }
      state = AuthStatus.unauthenticated;
      unawaited(_clearSession());
    } on TimeoutException {
      if (_hasLocalSession()) {
        log.w('[Auth] bootstrap 超时，使用缓存会话继续');
        _enterAuthenticatedFromCache(backgroundRefresh: false);
        unawaited(_scheduleRefreshRetry());
      } else {
        log.w('[Auth] bootstrap 超时，转登录');
        state = AuthStatus.unauthenticated;
        unawaited(_clearSession());
      }
    } catch (e) {
      if (_hasLocalSession()) {
        log.w('[Auth] bootstrap failed, keep cached session: $e');
        _enterAuthenticatedFromCache(backgroundRefresh: false);
        unawaited(_scheduleRefreshRetry());
      } else {
        log.w('[Auth] bootstrap 失败，转登录: $e');
        state = AuthStatus.unauthenticated;
        unawaited(_clearSession());
      }
    }
  }

  /// 闪屏已关后的后台鉴权：refreshToken → 初始化 WS/离线同步。
  Future<void> _finishBootstrapInBackground() async {
    try {
      final refreshed = await ref
          .read(dioClientProvider)
          .refreshSessionResult()
          .timeout(_sessionTimeout);
      await _handleRefreshResult(refreshed, trigger: 'background_bootstrap');
    } on TimeoutException {
      log.w('[Auth] refresh 超时，使用缓存会话继续');
      if (!ref.mounted) return;
      _afterAuthed();
      unawaited(_loadSelfInBackground());
      unawaited(_scheduleRefreshRetry());
    } catch (e) {
      if (_hasLocalSession()) {
        log.w('[Auth] background bootstrap failed, keep session: $e');
        if (!ref.mounted) return;
        _afterAuthed();
        unawaited(_loadSelfInBackground());
        unawaited(_scheduleRefreshRetry());
      } else {
        log.w('[Auth] background bootstrap failed: $e');
        if (!ref.mounted) return;
        state = AuthStatus.unauthenticated;
        unawaited(_clearSession());
      }
    }
  }

  Future<void> _loadSelfInBackground() async {
    try {
      await ref
          .read(userStoreProvider.notifier)
          .loadSelf()
          .timeout(_sessionTimeout);
    } catch (e) {
      log.w('[Auth] loadSelf background failed: $e');
    }
  }

  /// 密码登录。对应 login.vue submit（手机号当 userName，mode=username）。
  Future<void> loginWithPassword({
    required String userName,
    required String password,
    String? totpCode,
    bool rememberPassword = true,
  }) async {
    final queue = ref.read(lineEventQueueProvider);
    final attemptId = LoginDiagnostics.newAttemptId();
    final sw = Stopwatch()..start();
    UiBreadcrumb.add('login_submit', detail: userName);
    await LoginDiagnostics.phase(
      queue,
      attemptId: attemptId,
      phase: 'start',
      success: true,
      flushNow: true,
    );

    // 20s 仍未结束：先落一条 slow，便于排查「一直转圈」而请求未发出。
    final slowTimer = Timer(const Duration(seconds: 20), () {
      unawaited(
        LoginDiagnostics.phase(
          queue,
          attemptId: attemptId,
          phase: 'slow',
          success: false,
          errorCategory: 'timeout',
          errorMessage: 'login_slow_20s',
          latencyMs: 20000,
          flushNow: true,
        ),
      );
    });

    try {
      await _loginWithPasswordImpl(
        userName: userName,
        password: password,
        totpCode: totpCode,
        rememberPassword: rememberPassword,
        attemptId: attemptId,
        queue: queue,
        sw: sw,
      ).timeout(LoginDiagnostics.hangTimeout);
    } on TimeoutException {
      await LoginDiagnostics.phase(
        queue,
        attemptId: attemptId,
        phase: 'hang',
        success: false,
        errorCategory: 'timeout',
        errorMessage: 'login_hang',
        latencyMs: sw.elapsedMilliseconds,
        flushNow: true,
      );
      await queue.record(
        eventType: 'auth_result',
        triggerSource: 'login',
        success: false,
        errorCategory: 'timeout',
        errorMessage: 'login_hang',
        apiPath: '/login',
        latencyMs: sw.elapsedMilliseconds,
        extra: {'attemptId': attemptId, 'phase': 'hang'},
      );
      unawaited(queue.flush());
      throw ApiException(-1, '登录超时，请检查网络后重试');
    } finally {
      slowTimer.cancel();
    }
  }

  Future<void> _loginWithPasswordImpl({
    required String userName,
    required String password,
    required String? totpCode,
    required bool rememberPassword,
    required String attemptId,
    required LineEventQueue queue,
    required Stopwatch sw,
  }) async {
    await _unloadStores();

    final kv = ref.read(kvStoreProvider);
    final eventQueue = queue;
    final device = await LoginDiagnostics.timedStep(
      queue: eventQueue,
      attemptId: attemptId,
      phaseName: 'device_info',
      timeout: LoginDiagnostics.deviceStepTimeout,
      run: DeviceInfoUtil.load,
      onTimeout: () => throw ApiException(-1, '读取设备信息超时，请重试'),
    );
    final rawHardwareId = await LoginDiagnostics.timedStep(
      queue: eventQueue,
      attemptId: attemptId,
      phaseName: 'hardware_id',
      timeout: LoginDiagnostics.deviceStepTimeout,
      run: DeviceIdUtil.readRawHardwareId,
      onTimeout: () => '',
    );
    // 新包：ANDROID_ID 坏值应已由 appgen 兜底；仍为空时不本地硬拦，交给服务端
    //（过渡期 require-hardware-id=false 可放行；恢复强校验后服务端会再拒）
    if (rawHardwareId.isEmpty) {
      log.w('[Auth] rawHardwareId empty after appgen fallback, continue login');
    }
    final integrity = await LoginDiagnostics.timedStep(
      queue: eventQueue,
      attemptId: attemptId,
      phaseName: 'integrity',
      timeout: LoginDiagnostics.integrityTimeout,
      run: DeviceIntegrityUtil.probe,
      onTimeout: () => const DeviceIntegrityPayload(
        isPhysicalDevice: true,
        emulatorSuspect: false,
      ),
    );
    final deviceCheckToken = await LoginDiagnostics.timedStep(
      queue: eventQueue,
      attemptId: attemptId,
      phaseName: 'device_check',
      timeout: LoginDiagnostics.deviceStepTimeout,
      run: DeviceIdUtil.readDeviceCheckToken,
      onTimeout: () => '',
    );
    final env = await LoginDiagnostics.timedStep(
      queue: eventQueue,
      attemptId: attemptId,
      phaseName: 'env_snapshot',
      timeout: LoginDiagnostics.deviceStepTimeout,
      run: () => DeviceEnvSnapshotUtil.capture(scene: 'login'),
      onTimeout: () => const DeviceEnvSnapshot(
        networkType: 'unknown',
        vpnActive: null,
        sensorLevel: 'not_sampled',
        sensorSampleScene: 'login',
      ),
    );
    await LoginDiagnostics.phase(
      eventQueue,
      attemptId: attemptId,
      phase: 'env_ready',
      success: true,
      latencyMs: sw.elapsedMilliseconds,
      extra: LoginDiagnostics.envSummary(
        rawHwPresent: rawHardwareId.isNotEmpty,
        deviceCheckPresent: deviceCheckToken.isNotEmpty,
        emulatorSuspect: integrity.emulatorSuspect,
        isPhysicalDevice: integrity.isPhysicalDevice,
        networkType: env.networkType,
        vpnActive: env.vpnActive,
        sensorLevel: env.sensorLevel,
        platform: device.loginType,
      ),
      flushNow: true,
    );
    final dto = LoginDTO(
      mode: 'username',
      terminal: 1,
      userName: userName,
      phone: userName,
      email: '',
      code: '',
      password: password,
      totpCode: totpCode,
      loginType: device.loginType,
      platform: device.loginType,
      rawHardwareId: rawHardwareId.isEmpty ? null : rawHardwareId,
      isPhysicalDevice: integrity.isPhysicalDevice,
      emulatorSuspect: integrity.emulatorSuspect,
      deviceCheckToken: deviceCheckToken.isEmpty ? null : deviceCheckToken,
      deviceInfo: device.deviceInfo,
      clientVersion: device.clientVersion,
      networkType: env.networkType,
      vpnActive: env.vpnActive,
      simState: env.simState,
      mccMnc: env.mccMnc,
      carrierCode: env.carrierCode,
      carrierName: env.carrierName,
      sensorAvailable: env.sensorAvailable,
      sensorLevel: env.sensorLevel,
      accVariance: env.accVariance,
      gyroVariance: env.gyroVariance,
      sensorZeroRatio: env.sensorZeroRatio,
      sensorSampleScene: env.sensorSampleScene,
    );
    try {
      await LoginDiagnostics.phase(
        eventQueue,
        attemptId: attemptId,
        phase: 'preprobe',
        success: true,
        latencyMs: sw.elapsedMilliseconds,
      );
      final info = await _withAuthLineFailover(
        () => ref.read(authApiProvider).login(dto),
        apiPath: '/login',
        attemptId: attemptId,
      );
      if (info.deviceId != null && info.deviceId!.isNotEmpty) {
        await kv.setDevId(info.deviceId!);
      }
      await kv.setLoginInfo(info);
      if (rememberPassword) {
        await kv.rememberLoginCredentials(
          phone: userName,
          password: password,
        );
      } else {
        final phone = userName.trim();
        if (phone.isNotEmpty) {
          await kv.setLoginPhone(phone);
        }
        await kv.setRememberPasswordEnabled(false);
      }
      await eventQueue.record(
        eventType: 'auth_result',
        triggerSource: 'login',
        success: true,
        apiPath: '/login',
        latencyMs: sw.elapsedMilliseconds,
        extra: {
          'attemptId': attemptId,
          'phase': 'ok',
          ...LoginDiagnostics.envSummary(
            rawHwPresent: rawHardwareId.isNotEmpty,
            deviceCheckPresent: deviceCheckToken.isNotEmpty,
            emulatorSuspect: integrity.emulatorSuspect,
            isPhysicalDevice: integrity.isPhysicalDevice,
            networkType: env.networkType,
            vpnActive: env.vpnActive,
            sensorLevel: env.sensorLevel,
            platform: device.loginType,
          ),
        },
      );
      await LoginDiagnostics.phase(
        eventQueue,
        attemptId: attemptId,
        phase: 'ok',
        success: true,
        latencyMs: sw.elapsedMilliseconds,
        flushNow: true,
      );
      ref.read(configStoreProvider.notifier).setAppInit(true);
      await ref.read(userStoreProvider.notifier).loadSelf();
      _afterAuthed();
      state = AuthStatus.authenticated;
      log.i('[Smoke] login ok -> main');
    } catch (e) {
      await eventQueue.record(
        eventType: 'auth_result',
        triggerSource: 'login',
        success: false,
        error: e,
        apiPath: '/login',
        bizCode: e is ApiException ? e.code : null,
        latencyMs: sw.elapsedMilliseconds,
        extra: {'attemptId': attemptId, 'phase': 'fail'},
      );
      await LoginDiagnostics.phase(
        eventQueue,
        attemptId: attemptId,
        phase: 'fail',
        success: false,
        errorCategory: e is ApiException ? 'biz' : 'exception',
        errorMessage: e is ApiException ? e.message : e.toString(),
        latencyMs: sw.elapsedMilliseconds,
        flushNow: true,
      );
      rethrow;
    }
  }

  /// 手机号注册并自动登录（邀请码注册，暂不传短信验证码）。
  Future<void> register({
    required String phone,
    required String password,
    required String inviteCode,
  }) async {
    final device = await DeviceInfoUtil.load();
    final dto = RegisterDTO(
      mode: 'phone',
      phone: phone,
      // userName 由服务端生成 u{用户ID}
      password: password,
      // 短信验证码暂未启用；后端 App 邀请码注册不校短信
      inviteCode: inviteCode,
      registerTerminal: 1,
      loginType: device.loginType,
      deviceInfo: device.deviceInfo,
      clientVersion: device.clientVersion,
    );
    try {
      await _withAuthLineFailover(
        () => ref.read(authApiProvider).register(dto),
        apiPath: '/register',
      );
      await ref.read(lineEventQueueProvider).record(
            eventType: 'auth_result',
            triggerSource: 'register',
            success: true,
            apiPath: '/register',
          );
      unawaited(ref.read(lineEventQueueProvider).flush());
      final remember = ref.read(kvStoreProvider).rememberPasswordEnabled;
      await loginWithPassword(
        userName: phone,
        password: password,
        rememberPassword: remember,
      );
    } catch (e) {
      await ref.read(lineEventQueueProvider).record(
            eventType: 'auth_result',
            triggerSource: 'register',
            success: false,
            error: e,
            apiPath: '/register',
            bizCode: e is ApiException ? e.code : null,
          );
      unawaited(ref.read(lineEventQueueProvider).flush());
      rethrow;
    }
  }

  /// 登录/注册：必要时先探活选线；遇网络错误最多换 2 条已通线路重试（合计 ≤3 次）。
  /// 业务错误（邀请码/密码等）不换线。
  ///
  /// 当前线路已连通且近期探活成功时，跳过登录前全量探活，避免 chip 再闪「连接中」。
  Future<T> _withAuthLineFailover<T>(
    Future<T> Function() action, {
    required String apiPath,
    String? attemptId,
  }) async {
    final queue = ref.read(lineEventQueueProvider);
    final line = ref.read(lineProvider);
    final lineStatus = ref.read(configStoreProvider).lineStatus;
    final probe = ref.read(lineProbeCacheProvider)[line.id];
    final skipProbe = LineSwitchUtil.shouldSkipAuthPreProbe(
      lineStatus: lineStatus,
      currentLineProbe: probe,
    );
    if (skipProbe) {
      log.i('[Auth] skip pre-$apiPath probe, ${line.id} already connected');
      if (attemptId != null) {
        await LoginDiagnostics.phase(
          queue,
          attemptId: attemptId,
          phase: 'preprobe_skip',
          success: true,
          extra: {'lineId': line.id, 'lineHost': line.host},
        );
      }
    } else {
      final probeSw = Stopwatch()..start();
      final ok = await ref
          .read(lineProvider.notifier)
          .checkCurrentLineStatus(allowFallback: true);
      if (attemptId != null) {
        final active = ref.read(lineProvider);
        await LoginDiagnostics.phase(
          queue,
          attemptId: attemptId,
          phase: 'preprobe_done',
          success: ok,
          latencyMs: probeSw.elapsedMilliseconds,
          extra: {
            'lineId': active.id,
            'lineHost': active.host,
            'lineOk': ok,
          },
          flushNow: true,
        );
      }
    }
    final tried = <String>{};
    Object? lastError;
    for (var attempt = 0; attempt < 3; attempt++) {
      final current = ref.read(lineProvider);
      tried.add(current.id);
      if (attemptId != null) {
        await LoginDiagnostics.phase(
          queue,
          attemptId: attemptId,
          phase: 'api_attempt',
          success: true,
          extra: {
            'attempt': attempt + 1,
            'lineId': current.id,
            'lineHost': current.host,
            'tried': tried.toList(),
          },
        );
      }
      try {
        return await action();
      } catch (e) {
        lastError = e;
        final api = asApiException(e);
        if (!isNetworkApiError(api)) rethrow;
        log.w(
          '[Auth] $apiPath network on ${current.id}/${current.host}, '
          'failover attempt=${attempt + 1}',
        );
        if (attemptId != null) {
          await LoginDiagnostics.phase(
            queue,
            attemptId: attemptId,
            phase: 'api_failover',
            success: false,
            errorCategory: 'network',
            errorMessage: api.message,
            extra: {
              'attempt': attempt + 1,
              'fromLineId': current.id,
              'tried': tried.toList(),
            },
            flushNow: true,
          );
        }
        final next = await ref
            .read(lineProvider.notifier)
            .failoverToNextHealthyLine(triedIds: tried);
        if (next == null) rethrow;
      }
    }
    throw lastError ?? ApiException.network();
  }

  Future<void> logout() async {
    state = AuthStatus.unauthenticated;
    await _clearSession();
  }

  /// 系统消息强制下线。对齐 App.vue USER_BANNED / USER_UNREG。
  Future<void> forceExit(String message) async {
    ref.read(wsManagerProvider).close();
    final ctx = ref
        .read(goRouterProvider)
        .routerDelegate
        .navigatorKey
        .currentContext;
    if (ctx != null && ctx.mounted) {
      await showImConfirmDialog(
        ctx,
        title: '提示',
        content: message,
        showCancel: false,
      );
    }
    await logout();
  }

  Future<void> _clearSession() async {
    unawaited(KeepAliveService.stopKeepAlive(ref));
    ref.read(expectedWsReconnectProvider.notifier).reset();
    _detachWs();
    ref.read(wsManagerProvider).close();
    final kv = ref.read(kvStoreProvider);
    await kv.clearLoginInfo();
    // 保留手机号/密码回填，方便再次登录。
    await kv.clearStoredPassword();
    await _purgeLocalStores();
    ref.read(configStoreProvider.notifier).setAppInit(false);
    await ref.read(lineProvider.notifier).resetToPrimaryLine();
    unawaited(
      ref
          .read(lineProvider.notifier)
          .checkCurrentLineStatus(allowFallback: false),
    );
  }

  void handleSessionExpired() {
    state = AuthStatus.unauthenticated;
    _detachWs();
    ref.read(wsManagerProvider).close();
    ref.read(configStoreProvider.notifier).setAppInit(false);
    unawaited(ref.read(kvStoreProvider).clearLoginInfo());
    // 会话过期不清记住的手机号/密码，仅清 token。
    ref.read(userStoreProvider.notifier).clear();
    ref.invalidate(friendStoreProvider);
    ref.invalidate(groupStoreProvider);
    unawaited(_clearChatDataSafe());
    unawaited(
      ref
          .read(lineProvider.notifier)
          .checkCurrentLineStatus(allowFallback: false),
    );
  }

  /// 对齐 uniapp unloadStore：清 user/chat/friend/group。
  Future<void> _purgeLocalStores() async {
    if (!ref.mounted) return;
    ref.read(userStoreProvider.notifier).clear();
    await _clearChatDataSafe();
    if (!ref.mounted) return;
    ref.invalidate(friendStoreProvider);
    ref.invalidate(groupStoreProvider);
  }

  Future<void> _clearChatDataSafe() async {
    if (!ref.mounted) return;
    try {
      await ref.read(chatStoreProvider).clearAllData();
    } catch (_) {}
  }

  /// 登录前清旧缓存。对应 login.vue unloadStore()。
  Future<void> _unloadStores() async {
    await _purgeLocalStores();
  }

  void _afterAuthed() {
    ref.read(configStoreProvider.notifier).setAppInit(true);
    unawaited(_afterAuthedAsync());
  }

  Future<void> _afterAuthedAsync() async {
    await ref.read(kvStoreProvider).syncDevIdFromLoginInfo();
    _wireWs();
    _listenConnectivity();
    _dispatcher = ref.read(messageDispatcherProvider);
    _dispatcher!.start();
    unawaited(_connectWsAfterRefresh());
    _scheduleDeferredStartupTask(() async {
      await ref
          .read(dataCollectHandlerProvider)
          .syncPendingTasks(reason: 'auth');
    });
    _scheduleDeferredStartupTask(_bootstrapLocal);
    _scheduleDeferredStartupTask(() async {
      await ref
          .read(lineProvider.notifier)
          .checkCurrentLineStatus(allowFallback: false);
    });
    _scheduleDeferredStartupTask(() async {
      await KeepAliveService.startKeepAlive(ref);
    });
    // 不启用「发现新版本」弹窗（AppConstants.upgradeEnabled=false）。
  }

  void _scheduleDeferredStartupTask(Future<void> Function() task) {
    unawaited(
      Future<void>.delayed(_startupDeferredDelay, () async {
        if (!ref.mounted) return;
        try {
          await task();
        } catch (e) {
          log.w('[Auth] deferred startup task failed: $e');
        }
      }),
    );
  }

  /// 对齐 uniapp loadStore().then：本地数据就绪即 appInit=true，网络拉取不阻塞。
  Future<void> _bootstrapLocal() async {
    final config = ref.read(configStoreProvider.notifier);
    try {
      await ref.read(chatStoreProvider).repairStaleSendingMessages();
      if (ref.mounted) config.setAppInit(true);
      await Future.wait([
        ref.read(friendStoreProvider.notifier).loadFriends().catchError((_) {}),
        ref.read(groupStoreProvider.notifier).loadGroups().catchError((_) {}),
      ]);
      await ref.read(chatStoreProvider).enrichFromContacts();
    } catch (e) {
      log.w('[Auth] bootstrapLocal failed: $e');
    } finally {
      if (ref.mounted) {
        config.setAppInit(true);
        await ref.read(messageDispatcherProvider).flushBufferedMessages();
      }
    }
  }

  Future<void> _connectWsAfterRefresh() async {
    if (state != AuthStatus.authenticated) return;
    try {
      final result = await ref
          .read(dioClientProvider)
          .refreshSessionResult()
          .timeout(const Duration(seconds: 3));
      if (!ref.mounted) return;
      if (result == RefreshSessionResult.authInvalid) {
        handleSessionExpired();
        return;
      }
    } on TimeoutException {
      // 保留旧 token 连 WS
    } catch (_) {}
    _connectWs();
  }

  void _connectWs() {
    final kv = ref.read(kvStoreProvider);
    final token = kv.accessToken;
    if (token == null || token.isEmpty) return;
    final line = ref.read(lineProvider);
    ref
        .read(wsManagerProvider)
        .connect(wsUrl: line.wsUrl, token: token, devId: kv.effectiveDevId);
  }

  void _wireWs() {
    if (_wsWired) return;
    _wsWired = true;
    final ws = ref.read(wsManagerProvider);
    final config = ref.read(configStoreProvider.notifier);
    _wsStatusSub = ws.statusStream.listen((status) {
      final prev = _lastWsStatus;
      _lastWsStatus = status;
      config.setWsStatus(status);
      // connecting/authing 是握手过程态：上报为失败会严重污染后台「失败率」。
      // 仅上报终态：connected=成功，disconnected=失败。
      if (status == WsStatus.connecting || status == WsStatus.authing) {
        return;
      }
      unawaited(ref.read(lineEventQueueProvider).record(
            eventType: 'ws_state',
            triggerSource: 'ws_status',
            success: status == WsStatus.connected,
            wsStatus: status.name,
            extra: {'fromStatus': prev?.name, 'toStatus': status.name},
          ));
      if (status == WsStatus.connected) {
        _resetWsDisconnectStreak();
        ref
            .read(lineProvider.notifier)
            .markCurrentLineConnected(source: 'ws_connected');
        unawaited(ref.read(lineEventQueueProvider).flush());
        return;
      }
      if (status == WsStatus.disconnected) {
        unawaited(_onWsDisconnectedTerminal());
      }
      // 对齐 uniapp：appInit 由 loadStore/离线同步完成控制，WS 断线不反复打回「正在初始化」。
    });
    ws.onLoginSuccess = () {
      unawaited(runOfflineSyncAfterWsLogin(ref));
      unawaited(
        ref
            .read(dataCollectHandlerProvider)
            .syncPendingTasks(reason: 'ws-login'),
      );
    };
    _wsEventSub = ws.events.listen(_onWsEvent);
  }

  Future<void> _onWsDisconnectedTerminal() async {
    if (state != AuthStatus.authenticated) {
      _resetWsDisconnectStreak();
      return;
    }
    if (ref.read(expectedWsReconnectProvider.notifier).consume()) {
      return;
    }
    _wsDisconnectStreak++;
    if (_wsFailoverInFlight) return;
    if (!LineSwitchUtil.shouldTriggerWsDisconnectFailover(
      consecutiveDisconnectsWithoutConnect: _wsDisconnectStreak,
      deviceOffline: false,
      cooldownUntil: null,
    )) {
      return;
    }
    _wsFailoverInFlight = true;
    try {
      final switched =
          await ref.read(lineProvider.notifier).failoverOnWsFailure();
      if (!ref.mounted) return;
      if (switched) {
        _resetWsDisconnectStreak();
        // 自动切线静默，避免「已切换至线路x」打扰。
      }
    } finally {
      _wsFailoverInFlight = false;
    }
  }

  /// 对齐 uniapp `uni.onNetworkStatusChange`：断网提示 + 恢复后探活并重连 WS。
  void _listenConnectivity() {
    _connectivitySub?.cancel();
    _connectivitySub = Connectivity().onConnectivityChanged.listen((results) {
      if (state != AuthStatus.authenticated) return;
      final offline =
          results.isEmpty || results.every((r) => r == ConnectivityResult.none);
      if (offline) {
        ref
            .read(configStoreProvider.notifier)
            .setWsStatus(WsStatus.disconnected);
        if (!_networkOfflineNotified) {
          _networkOfflineNotified = true;
          _showGlobalToast('网络连接已断开');
        }
        return;
      }
      _networkOfflineNotified = false;
      unawaited(ref.read(lineEventQueueProvider).flush());
      unawaited(
        ref
            .read(lineProvider.notifier)
            .checkCurrentLineStatus(allowFallback: false),
      );
      unawaited(_reconnectAfterNetwork());
    });
  }

  /// 对齐 uniapp reconnectWs：先 refresh/loadUser，再用当前线路地址重连 WS。
  Future<void> _reconnectAfterNetwork() async {
    final ws = ref.read(wsManagerProvider);
    if (ws.isConnected ||
        ws.status == WsStatus.connecting ||
        ws.status == WsStatus.authing) {
      return;
    }
    try {
      final refresh = await ref
          .read(dioClientProvider)
          .refreshSessionResult()
          .timeout(const Duration(seconds: 3));
      if (!ref.mounted) return;
      if (refresh == RefreshSessionResult.authInvalid) {
        handleSessionExpired();
        return;
      }
    } on TimeoutException {
      // 继续用缓存 token
    } catch (_) {}
    try {
      await ref.read(userStoreProvider.notifier).loadSelf();
    } catch (e) {
      log.w('[Auth] loadSelf before reconnect failed: $e');
    }
    final kv = ref.read(kvStoreProvider);
    final token = kv.accessToken;
    if (token == null || token.isEmpty) return;
    final line = ref.read(lineProvider);
    ws.connect(wsUrl: line.wsUrl, token: token, devId: kv.effectiveDevId);
  }

  void _showGlobalToast(String message) {
    final ctx = ref
        .read(goRouterProvider)
        .routerDelegate
        .navigatorKey
        .currentContext;
    if (ctx != null && ctx.mounted) {
      ImToast.show(ctx, message, duration: const Duration(seconds: 2));
    }
  }

  void _detachWs() {
    _connectivitySub?.cancel();
    _connectivitySub = null;
    _dispatcher?.stop();
    _dispatcher = null;
    _wsStatusSub?.cancel();
    _wsStatusSub = null;
    _wsEventSub?.cancel();
    _wsEventSub = null;
    _wsWired = false;
    _resetWsDisconnectStreak();
    _wsFailoverInFlight = false;
  }

  void _onWsEvent(WsEvent e) {
    if (e.cmd == CmdType.forceLogout) {
      log.w('[Auth] 异地登录，被强制下线');
      unawaited(forceExit('您的账号已在其他设备登录'));
    }
  }
}

final authControllerProvider = NotifierProvider<AuthController, AuthStatus>(
  AuthController.new,
);
