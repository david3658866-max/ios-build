import 'dart:async';
import 'dart:convert';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/auth_controller.dart';
import '../../services/line_event_queue.dart';
import '../../stores/config_store.dart';
import '../http/dio_client.dart';
import '../line/line_config.dart';
import '../line/line_manager.dart';
import '../line/line_probe_outcome.dart';
import '../line/line_repository.dart';
import '../line/public_net_probe.dart';
import '../storage/app_database.dart';
import '../storage/kv_store.dart';
import '../utils/app_logger.dart';
import '../utils/line_switch_util.dart';
import '../ws/ws_event.dart';
import '../ws/ws_manager.dart';

/// KvStore：需在 main 中 `KvStore.open()` 后通过 override 注入。
final kvStoreProvider = Provider<KvStore>(
  (ref) => throw UnimplementedError('kvStoreProvider 未初始化（需在 main override）'),
);

/// 全局 drift 数据库。
final appDatabaseProvider = Provider<AppDatabase>((ref) {
  final db = AppDatabase();
  ref.onDispose(db.close);
  return db;
});

/// 全局唯一 WebSocket 管理器。
final wsManagerProvider = Provider<WsManager>((ref) {
  final ws = WsManager();
  ref.onDispose(ws.dispose);
  return ws;
});

/// forceReconnect / 主动切线导致的短暂 disconnected 计数，不计入 WS 切线 streak。
class ExpectedWsReconnectNotifier extends Notifier<int> {
  @override
  int build() => 0;

  void note() => state++;

  /// 消费一次；若无可消费返回 false。
  bool consume() {
    if (state <= 0) return false;
    state--;
    return true;
  }

  void reset() => state = 0;
}

final expectedWsReconnectProvider =
    NotifierProvider<ExpectedWsReconnectNotifier, int>(
  ExpectedWsReconnectNotifier.new,
);

/// 当前线路。初值读 KV，切换时写回 KV 并强制 WS 重连到新线路。
class LineNotifier extends Notifier<LineConfig> {
  Future<bool>? _lineCheckFuture;

  /// 最近一次登录/启动快速探路结果（供登录页复用，避免闪屏后再探一遍）。
  bool _lastAuthWarmupOk = false;
  DateTime? _lastAuthWarmupAt;

  /// 探活世代：手切 / 自动切线时递增，作废仍在飞的后台探活，避免把 chip 重新打成「连接中」。
  int _probeEpoch = 0;

  /// 最近一次并发探活中可用的线路（按延迟升序）。供注册/登录失败换线使用。
  List<LineConfig> lastHealthyLines = const [];

  /// API 连接失败自动切线：单飞，并行失败共用一次切线结果。
  Future<bool>? _apiFailoverFuture;

  /// 静默探活单飞。
  Future<void>? _silentProbeFuture;

  /// 登录/面板/failover 批量探活是否进行中（供静默探避让）。
  bool _batchProbeBusy = false;

  /// 静默探冷却（与任意批量探活共用）。
  static const Duration silentProbeCooldown = Duration(minutes: 5);

  /// 静默合并时，旧通线缓存有效期。
  static const Duration silentHealthyTtl = Duration(minutes: 10);

  /// 本波已试过的线路（含失败的当前线）；请求成功后清空。
  final Set<String> _apiFailoverTriedIds = {};

  /// 本波已成功自动切线次数（限制连跳，避免多次 WS 重连）。
  int _apiFailoverSwitchCount = 0;

  /// 上一波自动切线成功并恢复请求后的冷却截止时间。
  DateTime? _apiFailoverCooldownUntil;

  /// WS 连续断开自动切线单飞。
  Future<bool>? _wsFailoverFuture;

  /// WS 自动切线冷却截止。
  DateTime? _wsFailoverCooldownUntil;

  void _bumpProbeEpoch() => _probeEpoch++;

  @override
  LineConfig build() {
    final kv = ref.read(kvStoreProvider);
    LineRepository.instance.bindKv(kv);
    // Debug 本机联调：强制本地线路（避免 Hive 残留 de010 线路 id）
    if (kDebugMode) {
      return kLocalDevLine;
    }
    return lineById(kv.getLineId());
  }

  /// 拉取远程线路表；若当前线被移除则切到新表第一条。
  ///
  /// [baseUrl] 非空时走该绝对 API 根（`https://host/api`），不依赖当前 Dio baseUrl。
  /// 返回是否成功打到服务端（含 notModified）。
  Future<bool> refreshRemoteLineConfig({String? baseUrl}) async {
    if (!ref.mounted) return false;
    final dio = ref.read(dioClientProvider).dio;
    final beforeVersion = LineRepository.instance.configVersion;
    final beforeIds =
        LineRepository.instance.productionLines.map((e) => e.id).join(',');
    var reached = await _pullConfigInOrder(dio, preferredBaseUrl: baseUrl);
    if (!ref.mounted || !reached) return reached;
    final afterVersion = LineRepository.instance.configVersion;
    final afterIds =
        LineRepository.instance.productionLines.map((e) => e.id).join(',');
    final changed =
        beforeVersion != afterVersion || beforeIds != afterIds;
    if (!changed) return true;
    final currentId = state.id;
    if (currentId == kLocalDevLine.id) return true;
    final still = LineRepository.instance.productionLines
        .any((e) => e.id == currentId);
    if (still) {
      // 同 id 可能换了 host：刷新 state
      state = lineById(currentId);
      return true;
    }
    // 当前落在未下发的内置种子且仍通：暂留作桥接，避免立刻踢回可能也挂的默认线。
    final bridgeProbe = ref.read(lineProbeCacheProvider)[currentId];
    if (LineSwitchUtil.shouldKeepSeedBridgeLine(probe: bridgeProbe)) {
      log.i('[Line] keep seed bridge $currentId after remote prune');
      return true;
    }
    final next = LineRepository.instance.defaultLine;
    final kv = ref.read(kvStoreProvider);
    await kv.setLineId(next.id);
    if (!ref.mounted) return true;
    state = next;
    log.i('[Line] current removed by remote, switch -> ${next.id}');
    final token = kv.accessToken;
    if (token != null && token.isNotEmpty) {
      await onLineSwitched();
    }
    return true;
  }

  /// 拉配置：先主用、备用。这两条都失败后，才用主用应急和备用应急。
  Future<bool> _pullConfigInOrder(
    Dio dio, {
    String? preferredBaseUrl,
  }) async {
    final repo = LineRepository.instance;
    final ordered = List<LineConfig>.from(repo.configPullLines);
    final preferred = preferredBaseUrl?.trim();
    if (preferred != null && preferred.isNotEmpty) {
      final index = ordered.indexWhere(
        (line) =>
            preferred == line.baseUrl || preferred.startsWith(line.baseUrl),
      );
      if (index > 0 && linePriorityTier(ordered[index].id) <= 2) {
        final line = ordered.removeAt(index);
        ordered.insert(0, line);
      }
    }
    for (final line in ordered) {
      if (line.id == kLocalDevLine.id) continue;
      final ok = await repo.refreshFromRemote(
        dio,
        baseUrl: line.baseUrl,
      );
      if (!ref.mounted) return false;
      if (ok) {
        log.i('[Line] remote config via ${line.id}@${line.host}');
        return true;
      }
      log.i('[Line] remote config miss ${line.id}@${line.host}');
    }
    return false;
  }

  /// 当前线拉配置失败时，用已探通线路的绝对 baseUrl 补拉。
  /// 已下发线路优先，内置线路只在这些都失败后才用来拉。
  Future<bool> _refreshRemoteConfigFromHealthy(
    List<LineConfig> healthy,
  ) async {
    if (!ref.mounted || healthy.isEmpty) return false;
    final configuredIds = {
      if (LineRepository.instance.hasRemoteConfig)
        for (final line in LineRepository.instance.productionLines) line.id,
    };
    final currentHealthy = healthy.where((e) => e.id == state.id);
    final preferred = <LineConfig>[
      if (currentHealthy.isNotEmpty &&
          (configuredIds.isEmpty || configuredIds.contains(state.id)))
        currentHealthy.first,
      ...healthy.where((e) => e.id != state.id && configuredIds.contains(e.id)),
      if (currentHealthy.isNotEmpty &&
          configuredIds.isNotEmpty &&
          !configuredIds.contains(state.id))
        currentHealthy.first,
      ...healthy.where((e) => e.id != state.id && !configuredIds.contains(e.id)),
    ];
    for (final line in preferred) {
      if (line.id == kLocalDevLine.id) continue;
      final ok = await refreshRemoteLineConfig(baseUrl: line.baseUrl);
      if (!ref.mounted) return false;
      if (ok) {
        log.i('[Line] remote config via healthy ${line.id}@${line.host}');
        return true;
      }
    }
    return false;
  }

  /// 登出时回主线路（保留本地开发线路；仅清理不可用的备用线路场景）。
  Future<void> resetToPrimaryLine() async {
    if (state.id == kLocalDevLine.id || state.id == kDefaultLine.id) return;
    final kv = ref.read(kvStoreProvider);
    await kv.setLineId(kDefaultLine.id);
    if (!ref.mounted) return;
    state = kDefaultLine;
    log.i('[Line] reset -> ${kDefaultLine.id}');
  }

  /// 登录前探测当前线路（不自动改线路）。
  Future<bool> ensureAvailableLine() => checkCurrentLineStatus();

  /// 切换线路。对齐 uniapp：先应用线路，再探活；失败仅 chip 显示连接失败。
  Future<LineSwitchOutcome> switchTo(String lineId) async {
    _bumpProbeEpoch();
    final line = lineById(lineId);
    final fromLine = state;
    final kv = ref.read(kvStoreProvider);
    final token = kv.accessToken;
    final isLoggedIn = token != null && token.isNotEmpty;
    final config = ref.read(configStoreProvider);
    final chipStatus = LineSwitchUtil.chipStatus(
      isAuthenticated: isLoggedIn,
      lineStatus: config.lineStatus,
      wsStatus: config.wsStatus,
    );

    if (line.id == state.id) {
      if (LineSwitchUtil.shouldReconnectSameLine(
        isAuthenticated: isLoggedIn,
        chipStatus: chipStatus,
      )) {
        final ok = await _probeLineWithStatus(line, triggerSource: 'same_line_reconnect');
        if (!ref.mounted) {
          return LineSwitchOutcome(success: false, switched: false, line: line);
        }
        await ref.read(lineEventQueueProvider).record(
              eventType: 'line_switch',
              triggerSource: 'same_line_reconnect',
              line: line,
              fromLineId: fromLine.id,
              toLineId: line.id,
              success: ok,
            );
        if (ok) unawaited(ref.read(lineEventQueueProvider).flush());
        if (ok && isLoggedIn) await onLineSwitched();
        return LineSwitchOutcome(success: ok, switched: false, line: line);
      }
      return LineSwitchOutcome(success: true, switched: false, line: line);
    }

    await _applyLineId(line, kv: kv);
    final ok = await _probeLineWithStatus(line, triggerSource: 'manual_switch');
    if (!ref.mounted) {
      return LineSwitchOutcome(success: false, switched: true, line: line);
    }
    await ref.read(lineEventQueueProvider).record(
          eventType: 'line_switch',
          triggerSource: 'manual_switch',
          line: line,
          fromLineId: fromLine.id,
          toLineId: line.id,
          success: ok,
        );
    if (ok) unawaited(ref.read(lineEventQueueProvider).flush());
    if (ok && isLoggedIn) {
      await onLineSwitched();
    }
    return LineSwitchOutcome(success: ok, switched: true, line: line);
  }

  /// 采用已探通线路：只切线、不重探，避免 chip 再闪「连接中」。
  /// 用于手切失败后的倒计时自动切线。
  Future<LineSwitchOutcome> adoptHealthyLine(
    String lineId, {
    String triggerSource = 'manual_fail_autofailover',
  }) async {
    _bumpProbeEpoch();
    final line = lineById(lineId);
    final fromLine = state;
    final kv = ref.read(kvStoreProvider);
    final token = kv.accessToken;
    final isLoggedIn = token != null && token.isNotEmpty;

    if (line.id == state.id) {
      if (!ref.mounted) {
        return LineSwitchOutcome(success: false, switched: false, line: line);
      }
      ref.read(configStoreProvider.notifier).setLineStatus(WsStatus.connected);
      return LineSwitchOutcome(success: true, switched: false, line: line);
    }

    await _applyLineId(line, kv: kv);
    if (!ref.mounted) {
      return LineSwitchOutcome(success: false, switched: true, line: line);
    }
    ref.read(configStoreProvider.notifier).setLineStatus(WsStatus.connected);
    await ref.read(lineEventQueueProvider).record(
          eventType: 'line_switch',
          triggerSource: triggerSource,
          line: line,
          fromLineId: fromLine.id,
          toLineId: line.id,
          success: true,
        );
    unawaited(ref.read(lineEventQueueProvider).flush());
    if (isLoggedIn) await onLineSwitched();
    log.i('[Line] adopt healthy ${fromLine.id} -> ${line.id} (no reprobe)');
    return LineSwitchOutcome(success: true, switched: true, line: line);
  }

  /// 线路切换后重连 WS。对齐 uniapp：不切回「正在初始化」，仅用 chatSyncLoading。
  Future<void> onLineSwitched() async {
    final kv = ref.read(kvStoreProvider);
    final token = kv.accessToken;
    if (token == null || token.isEmpty) return;
    final config = ref.read(configStoreProvider.notifier);
    config.setChatSyncLoading(true);
    unawaited(config.loadConfig());
    // forceReconnect 会先发 disconnected 再 connecting：忽略这次断开，避免误计 WS 切线 streak。
    ref.read(expectedWsReconnectProvider.notifier).note();
    ref.read(wsManagerProvider).forceReconnect(
          wsUrl: state.wsUrl,
          token: token,
          devId: kv.effectiveDevId,
        );
    unawaited(_clearLineSwitchLoadingLater());
  }

  /// WS 长时间未连上时结束顶部 loading，避免一直转圈。
  Future<void> _clearLineSwitchLoadingLater() async {
    await Future<void>.delayed(const Duration(seconds: 12));
    if (!ref.mounted) return;
    final cfg = ref.read(configStoreProvider);
    if (!cfg.chatSyncLoading) return;
    ref.read(configStoreProvider.notifier).setChatSyncLoading(false);
    ref.read(configStoreProvider.notifier).setAppInit(true);
  }

  /// API 连接类失败时静默切到已探通线路；无候选 / 无网 / 冷却则返回 false。
  Future<bool> fallbackOnConnectionError() async {
    final existing = _apiFailoverFuture;
    if (existing != null) return existing;
    final future = _runApiConnectionFailover();
    _apiFailoverFuture = future;
    try {
      return await future;
    } finally {
      if (identical(_apiFailoverFuture, future)) {
        _apiFailoverFuture = null;
      }
    }
  }

  Future<bool> _runApiConnectionFailover() async {
    if (!ref.mounted) return false;
    final deviceOffline = await _isDeviceOffline();
    if (LineSwitchUtil.shouldSkipApiConnectionFailover(
      deviceOffline: deviceOffline,
      hasTriedInWave: _apiFailoverTriedIds.isNotEmpty,
      cooldownUntil: _apiFailoverCooldownUntil,
    )) {
      log.i(
        '[Line] api failover skipped '
        '(offline=$deviceOffline tried=${_apiFailoverTriedIds.length})',
      );
      return false;
    }

    // 本波已切过：不再连跳到第三条线（WS 重连成本高）；由拦截器靠新 baseUrl 重试。
    if (_apiFailoverSwitchCount >=
        LineSwitchUtil.apiFailoverMaxSwitchesPerWave) {
      log.i('[Line] api failover: already switched this wave, skip further');
      return false;
    }

    _apiFailoverTriedIds.add(state.id);
    var next = bestHealthyCandidate(
      excludeId: state.id,
      excludeIds: _apiFailoverTriedIds,
      requireFreshProbe: true,
      maxTier: 2,
    );
    if (next == null) {
      log.i('[Line] api failover: refresh probe for emergency fallback');
      await refreshHealthyLines(triggerSource: 'api_connection_failover_probe');
      if (!ref.mounted) return false;
      next = bestHealthyCandidate(
        excludeId: state.id,
        excludeIds: _apiFailoverTriedIds,
        requireFreshProbe: true,
        maxTier: 4,
      );
    }
    if (next == null) {
      log.w('[Line] api failover: no healthy candidate');
      return false;
    }

    final outcome = await adoptHealthyLine(
      next.id,
      triggerSource: 'api_connection_failover',
    );
    if (!ref.mounted) return false;
    if (!outcome.success || !outcome.switched) {
      _apiFailoverTriedIds.add(next.id);
      log.w('[Line] api failover adopt failed -> ${next.id}');
      return false;
    }
    _apiFailoverTriedIds.add(next.id);
    _apiFailoverSwitchCount++;
    log.i('[Line] api failover -> ${next.id}');
    return true;
  }

  /// WS 连续断开（未达 connected）后自动切到已探通备用线。
  Future<bool> failoverOnWsFailure() async {
    final existing = _wsFailoverFuture;
    if (existing != null) return existing;
    final future = _runWsDisconnectFailover();
    _wsFailoverFuture = future;
    try {
      return await future;
    } finally {
      if (identical(_wsFailoverFuture, future)) {
        _wsFailoverFuture = null;
      }
    }
  }

  Future<bool> _runWsDisconnectFailover() async {
    if (!ref.mounted) return false;
    final deviceOffline = await _isDeviceOffline();
    if (deviceOffline) {
      log.i('[Line] ws failover skipped (device offline)');
      return false;
    }
    final cooldownUntil = _wsFailoverCooldownUntil;
    if (cooldownUntil != null && DateTime.now().isBefore(cooldownUntil)) {
      log.i('[Line] ws failover skipped (cooldown)');
      return false;
    }

    var next = bestHealthyCandidate(
      excludeId: state.id,
      requireFreshProbe: true,
      maxTier: 2,
    );
    if (next == null) {
      log.i('[Line] ws failover: refreshHealthyLines');
      await refreshHealthyLines(triggerSource: 'ws_disconnect_failover_probe');
      if (!ref.mounted) return false;
      next = bestHealthyCandidate(
        excludeId: state.id,
        requireFreshProbe: true,
        maxTier: 4,
      );
      next ??= bestHealthyCandidate(
        excludeId: state.id,
        requireFreshProbe: false,
        maxTier: 4,
      );
    }
    if (next == null) {
      log.w('[Line] ws failover: no healthy candidate');
      _wsFailoverCooldownUntil = DateTime.now().add(const Duration(seconds: 15));
      return false;
    }

    final outcome = await adoptHealthyLine(
      next.id,
      triggerSource: 'ws_disconnect_failover',
    );
    if (!ref.mounted) return false;
    if (!outcome.success || !outcome.switched) {
      log.w('[Line] ws failover adopt failed -> ${next.id}');
      _wsFailoverCooldownUntil = DateTime.now().add(const Duration(seconds: 15));
      return false;
    }
    _wsFailoverCooldownUntil = DateTime.now().add(
      LineSwitchUtil.wsDisconnectFailoverCooldown,
    );
    log.i('[Line] ws failover -> ${next.id}');
    return true;
  }

  Future<bool> _isDeviceOffline() async {
    try {
      final values = await Connectivity().checkConnectivity();
      if (values.contains(ConnectivityResult.wifi) ||
          values.contains(ConnectivityResult.mobile) ||
          values.contains(ConnectivityResult.ethernet) ||
          values.contains(ConnectivityResult.vpn)) {
        return false;
      }
      return values.isEmpty ||
          values.every((e) => e == ConnectivityResult.none);
    } catch (_) {
      return false;
    }
  }

  /// 请求成功：结束本波自动切线，并在本波有过切线时进入冷却。
  void clearApiFailoverWave({bool armCooldown = true}) {
    if (armCooldown &&
        (_apiFailoverTriedIds.isNotEmpty || _apiFailoverSwitchCount > 0)) {
      _apiFailoverCooldownUntil = DateTime.now().add(
        LineSwitchUtil.apiConnectionFailoverCooldown,
      );
    }
    _apiFailoverTriedIds.clear();
    _apiFailoverSwitchCount = 0;
  }

  void markCurrentLineConnected({String source = 'request_success'}) {
    // 仅 HTTP 成功结束自动切线波；WS 连上时清波会误伤并行重试 / 提前进冷却。
    if (source == 'request_success') {
      clearApiFailoverWave();
    }
    if (!ref.mounted) return;
    final config = ref.read(configStoreProvider);
    if (config.lineStatus == WsStatus.connected) return;
    ref.read(configStoreProvider.notifier).setLineStatus(WsStatus.connected);
    log.i('[Line] mark connected by $source -> ${state.id}');
  }

  Future<void> _applyLineId(LineConfig line, {required KvStore kv}) async {
    await kv.setLineId(line.id);
    if (!ref.mounted) return;
    state = line;
    log.i('[Line] switch -> ${line.id}');
    unawaited(ref.read(configStoreProvider.notifier).loadConfig());
  }

  /// 已下发线路排在内置兜底前面，避免配置线还通时先用内置线。
  List<LineConfig> _preferConfiguredHealthy(List<LineConfig> lines) {
    final configuredIds = {
      for (final line in LineRepository.instance.probeCandidateLines) line.id,
    };
    final cache = ref.read(lineProbeCacheProvider);
    final copy = List<LineConfig>.from(lines);
    copy.sort((a, b) {
      final ra = configuredIds.contains(a.id) ? 0 : 1;
      final rb = configuredIds.contains(b.id) ? 0 : 1;
      if (ra != rb) return ra.compareTo(rb);
      final byTier =
          linePriorityTier(a.id).compareTo(linePriorityTier(b.id));
      if (byTier != 0) return byTier;
      final ma = cache[a.id]?.latencyMs ?? 1 << 30;
      final mb = cache[b.id]?.latencyMs ?? 1 << 30;
      return ma.compareTo(mb);
    });
    return copy;
  }

  /// 从近期探活结果里选延迟最低的可用线（排除 [excludeId] 与 [excludeIds]）。
  ///
  /// 默认仅主用+备用；应急线要等这两级都没有通线才进入候选。
  LineConfig? bestHealthyCandidate({
    required String excludeId,
    Set<String> excludeIds = const {},
    bool requireFreshProbe = false,
    int maxTier = 2,
  }) {
    final tried = {...excludeIds, excludeId};
    final cache = ref.read(lineProbeCacheProvider);
    bool usable(String id) {
      if (!requireFreshProbe) return true;
      final entry = cache[id];
      if (entry == null) return false;
      return LineSwitchUtil.isProbeFreshForApiFailover(entry);
    }

    int tierRank(String id) => linePriorityTier(normalizeLegacyLineId(id));

    LineConfig? pick(int tierCap) {
      bool allowed(String id) => tierRank(id) <= tierCap;
      final repo = LineRepository.instance;
      final configuredIds = {
        for (final line in repo.probeCandidateLines) line.id,
      };
      final configuredStillOpen = lastHealthyLines.any(
        (line) =>
            configuredIds.contains(line.id) &&
            !tried.contains(line.id) &&
            usable(line.id),
      );
      final fromLastPool = <LineConfig>[
        ...lastHealthyLines.where(
          (line) => allowed(line.id) && configuredIds.contains(line.id),
        ),
        if (!configuredStillOpen)
          ...lastHealthyLines.where(
            (line) => allowed(line.id) && !configuredIds.contains(line.id),
          ),
      ];
      final fromLast = LineSwitchUtil.nextHealthyCandidate(
        healthySortedByLatency: fromLastPool,
        triedIds: tried,
      );
      if (fromLast != null && usable(fromLast.id)) return fromLast;

      final pool = <LineConfig>[
        ...repo.probeCandidateLines,
        if (tierCap >= 3 && !configuredStillOpen) ...repo.builtinFallbackLines,
      ];
      final healthy = <({LineConfig line, int ms, int tier, int rank})>[];
      for (final line in pool) {
        if (tried.contains(line.id)) continue;
        if (!allowed(line.id)) continue;
        final entry = cache[line.id];
        if (entry == null || !entry.ok) continue;
        if (requireFreshProbe &&
            !LineSwitchUtil.isProbeFreshForApiFailover(entry)) {
          continue;
        }
        healthy.add((
          line: line,
          ms: entry.latencyMs ?? 999999,
          tier: tierRank(line.id),
          rank: configuredIds.contains(line.id) ? 0 : 1,
        ));
      }
      healthy.sort((a, b) {
        final byRank = a.rank.compareTo(b.rank);
        if (byRank != 0) return byRank;
        final byTier = a.tier.compareTo(b.tier);
        if (byTier != 0) return byTier;
        return a.ms.compareTo(b.ms);
      });
      return healthy.isEmpty ? null : healthy.first.line;
    }

    final picked = pick(maxTier);
    if (picked != null || maxTier >= 4) return picked;
    // 主用和备用都没有通线时，才看应急配置线和内置兜底。
    return pick(4);
  }

  /// 对齐 uniapp probeLineWithStatus：更新 chip 探活状态。
  Future<bool> _probeLineWithStatus(
    LineConfig line, {
    String triggerSource = 'current_line_check',
  }) async {
    if (!ref.mounted) return false;
    final epoch = _probeEpoch;
    ref.read(configStoreProvider.notifier).setLineStatus(WsStatus.connecting);
    final manager = ref.read(lineManagerProvider);
    final manualFast = triggerSource == 'manual_switch' ||
        triggerSource == 'same_line_reconnect' ||
        triggerSource == 'manual_fail_autofailover';
    final outcome = await manager.probeDetailed(
      line,
      timeout: manualFast
          ? LineManager.manualProbeTimeout
          : LineManager.defaultProbeTimeout,
      // 本地调试会串行试多个 host；手切再降到 1 次，避免叠太久。
      maxAttempts: manualFast
          ? (line.id == kLocalDevLine.id ? 1 : LineManager.manualProbeMaxAttempts)
          : LineManager.defaultProbeMaxAttempts,
      retryDelay: manualFast
          ? LineManager.manualProbeRetryDelay
          : LineManager.defaultProbeRetryDelay,
    );
    final ok = outcome.ok;
    if (!ref.mounted) return ok;
    if (epoch != _probeEpoch) {
      log.i(
        '[Line] probe superseded ($triggerSource ${line.id}), '
        'skip status write',
      );
      return false;
    }
    _rememberProbe(line.id, outcome);
    if (ok &&
        kDebugMode &&
        line.id == kLocalDevLine.id &&
        manager.resolvedLocalDevLine != null &&
        manager.resolvedLocalDevLine!.host != state.host) {
      state = manager.resolvedLocalDevLine!;
      log.i('[Line] local dev resolved -> ${state.host}');
    }
    ref.read(configStoreProvider.notifier).setLineStatus(
          ok ? WsStatus.connected : WsStatus.disconnected,
        );
    await ref.read(lineEventQueueProvider).record(
          eventType: 'line_probe_result',
          triggerSource: triggerSource,
          line: line,
          success: ok,
          latencyMs: outcome.latencyMs,
          errorCategory: ok ? null : (outcome.errorCategory ?? 'unknown'),
          errorMessage: outcome.errorMessage,
          apiPath: '/line/ping',
          httpStatus: outcome.httpStatus,
        );
    // 成功/失败都上传：登录页未注册用户探活失败也要进后台。
    unawaited(ref.read(lineEventQueueProvider).flush());
    return ok;
  }

  void _rememberProbe(String lineId, LineProbeOutcome outcome) {
    if (!ref.mounted) return;
    ref.read(lineProbeCacheProvider.notifier).upsert(
          lineId,
          LineProbeCacheEntry.fromOutcome(outcome),
        );
  }

  /// 冷启动闪屏阶段预探登录线路（与登录页共用 [checkCurrentLineStatus]）。
  Future<bool> warmupAuthLines() =>
      checkCurrentLineStatus(allowFallback: true);

  /// 探测线路并更新 chip。
  ///
  /// [allowFallback]=true（登录/注册页 / 启动预探）：并发探活线上线路；
  /// 当前线通则保留，否则自动切到延迟最低的可用线。
  /// Debug 本机线路优先探本地；本地不通时再探线上（方便真机无 adb 时验证）。
  /// [exhaustiveProbe]=true：全量探完每条（面板「重新检测」）；默认分批截断。
  /// 启动预探已成功时，短时间内直接复用，避免登录页再等一轮。
  Future<bool> checkCurrentLineStatus({
    bool allowFallback = false,
    bool exhaustiveProbe = false,
  }) {
    if (allowFallback &&
        !exhaustiveProbe &&
        LineSwitchUtil.shouldReuseAuthWarmup(
          lastOk: _lastAuthWarmupOk,
          completedAt: _lastAuthWarmupAt,
          hasHealthyLines: lastHealthyLines.isNotEmpty,
        )) {
      if (ref.mounted) {
        ref
            .read(configStoreProvider.notifier)
            .setLineStatus(WsStatus.connected);
      }
      log.i('[Line] reuse startup auth warmup');
      return Future<bool>.value(true);
    }

    // 已有探活在飞：直接复用同一 Future（启动预探 + 登录页合流）。
    final inflight = _lineCheckFuture;
    if (inflight != null) return inflight;

    final capturedAllowFallback = allowFallback;
    final capturedExhaustive = exhaustiveProbe;
    return _lineCheckFuture = () async {
      try {
        if (!capturedAllowFallback) {
          await refreshRemoteLineConfig();
          return _probeLineWithStatus(state);
        }
        // 登录/注册/启动预探：先探通再拉配置。默认线 DNS 挂时 refresh 会白白堵数秒。
        if (kDebugMode && state.id == kLocalDevLine.id) {
          final localOk = await _probeLineWithStatus(
            state,
            triggerSource: 'auth_local_first',
          );
          if (localOk) {
            _lastAuthWarmupOk = true;
            _lastAuthWarmupAt = DateTime.now();
            return true;
          }
          log.i('[Line] local unavailable, fallback to probeAll remotes');
        }
        final ok =
            await _probeAllAndSelectBest(exhaustive: capturedExhaustive);
        if (capturedAllowFallback && !capturedExhaustive) {
          _lastAuthWarmupOk = ok;
          _lastAuthWarmupAt = DateTime.now();
        }
        return ok;
      } finally {
        _lineCheckFuture = null;
      }
    }();
  }

  /// 并发探活刷新 [lastHealthyLines] 与探活缓存；不改当前线路、不改 chip 状态。
  /// 供消息页 3s 自动切线在缺少候选时补探。
  ///
  /// [exhaustive]=false：健康优先分批（每批 5、满 5 通停，最多 3 批 / 无网 1 批）；
  /// [exhaustive]=true：全量并发（面板重新检测）。
  /// [fastAuth]=true：登录页首次探活（通 1 条即停、短超时）。
  Future<void> refreshHealthyLines({
    String triggerSource = 'autofailover_probe',
    bool exhaustive = false,
    bool fastAuth = false,
  }) async {
    if (!ref.mounted) return;
    // 串行化批量探活：后台补探与发码 failover / 面板重检不要互相丢弃。
    while (_batchProbeBusy) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      if (!ref.mounted) return;
    }
    _batchProbeBusy = true;
    try {
      // 登录快速探：跳过前置拉配置；通线后再用绝对 baseUrl 补拉。
      final configReached =
          fastAuth ? false : await refreshRemoteLineConfig();
      if (!ref.mounted) return;
      final manager = ref.read(lineManagerProvider);
      final prior = ref.read(lineProbeCacheProvider);
      final networkType = await _deviceNetworkType();
      // 日常和登录只探已拉取的线路。内置线路不放进这张表。
      final probeLines = exhaustive
          ? kVisibleLines
          : LineRepository.instance.probeCandidateLines;
      var results = exhaustive
          ? await manager.probeAll(lines: probeLines)
          : fastAuth
              ? await manager.probeAllBatchedForAuth(
                  lines: probeLines,
                  priorHealth: prior,
                  deviceNetworkType: networkType,
                )
              : await manager.probeAllBatched(
                  lines: probeLines,
                  priorHealth: prior,
                  deviceNetworkType: networkType,
                  // 日常只探主用和备用。配置里的应急线等这两级都失败再探。
                  maxTier: 2,
                );
      if (!ref.mounted) return;
      if (!exhaustive && !fastAuth) {
        final normalOk = results.any(
          (r) => r.outcome.ok && linePriorityTier(r.line.id) <= 2,
        );
        if (!normalOk) {
          final probed = {for (final r in results) r.line.id};
          final emergency = probeLines
              .where(
                (line) =>
                    isEmergencyTierLine(line.id) && !probed.contains(line.id),
              )
              .toList(growable: false);
          if (emergency.isNotEmpty) {
            log.i(
              '[Line] primary+backup down, probe configured emergency '
              '${emergency.length}',
            );
            final extra = await manager.probeAllBatched(
              lines: emergency,
              priorHealth: prior,
              deviceNetworkType: networkType,
              maxTier: 4,
            );
            if (!ref.mounted) return;
            results = [...results, ...extra];
          }
        }
      }
      if (!exhaustive &&
          LineRepository.instance.hasRemoteConfig &&
          !results.any((r) => r.outcome.ok)) {
        final fallback = LineRepository.instance.builtinFallbackLines;
        if (fallback.isNotEmpty) {
          log.i(
            '[Line] configured lines down, probe builtin fallback '
            '${fallback.map((e) => e.id).join(",")}',
          );
          // 内置也按主用、备用、应急逐级，通一条即停，不先打备用应急。
          final extra = await manager.probeAllBatchedForAuth(
            lines: fallback,
            priorHealth: prior,
            deviceNetworkType: networkType,
          );
          if (!ref.mounted) return;
          results = [...results, ...extra];
        }
      }

      final healthy = <({LineConfig line, int ms})>[];
      final cacheUpdates = <String, LineProbeCacheEntry>{};
      for (final r in results) {
        final outcome = r.outcome;
        final ms = outcome.latencyMs;
        cacheUpdates[r.line.id] = LineProbeCacheEntry.fromOutcome(outcome);
        await ref.read(lineEventQueueProvider).record(
              eventType: 'line_probe_result',
              triggerSource: triggerSource,
              line: r.line,
              success: outcome.ok,
              latencyMs: ms,
              errorCategory:
                  outcome.ok ? null : (outcome.errorCategory ?? 'unknown'),
              errorMessage: outcome.errorMessage,
              apiPath: '/line/ping',
              httpStatus: outcome.httpStatus,
            );
        if (outcome.ok && ms != null) {
          healthy.add((line: r.line, ms: ms));
        }
      }
      if (ref.mounted) {
        ref.read(lineProbeCacheProvider.notifier).upsertAll(cacheUpdates);
      }
      healthy.sort((a, b) {
        final ta = linePriorityTier(a.line.id);
        final tb = linePriorityTier(b.line.id);
        final byTier = ta.compareTo(tb);
        if (byTier != 0) return byTier;
        return a.ms.compareTo(b.ms);
      });
      if (lastHealthyLines.isNotEmpty &&
          (fastAuth || triggerSource == 'auth_probe_topup')) {
        // 快速探 / 后台补探：与已有通线合并；本轮已探失败的要从候选里摘掉。
        final byId = <String, ({LineConfig line, int ms})>{
          for (final h in lastHealthyLines)
            h.id: (
              line: h,
              ms: ref.read(lineProbeCacheProvider)[h.id]?.latencyMs ?? 1 << 30,
            ),
        };
        for (final r in results) {
          final ms = r.outcome.latencyMs;
          if (r.outcome.ok && ms != null) {
            byId[r.line.id] = (line: r.line, ms: ms);
          } else {
            byId.remove(r.line.id);
          }
        }
        final merged = byId.values.toList()
          ..sort((a, b) {
            final ta = linePriorityTier(a.line.id);
            final tb = linePriorityTier(b.line.id);
            final byTier = ta.compareTo(tb);
            if (byTier != 0) return byTier;
            return a.ms.compareTo(b.ms);
          });
        lastHealthyLines = _preferConfiguredHealthy(
          merged.map((e) => e.line).toList(growable: false),
        );
      } else {
        lastHealthyLines = _preferConfiguredHealthy(
          healthy.map((e) => e.line).toList(growable: false),
        );
      }
      // 当前线拉配置失败时：任意探通线都可补拉完整线路表。
      if (!configReached && lastHealthyLines.isNotEmpty) {
        await _refreshRemoteConfigFromHealthy(lastHealthyLines);
        if (!ref.mounted) return;
      }
      if (healthy.isEmpty && results.isNotEmpty) {
        await _recordPublicContrastRound(
          triggerSource: triggerSource,
          lineCount: results.length,
          okCount: 0,
          failCount: results.length,
        );
      }
      await ref.read(kvStoreProvider).setLastBatchProbeAtMs(
            DateTime.now().millisecondsSinceEpoch,
          );
      unawaited(ref.read(lineEventQueueProvider).flush());
    } finally {
      _batchProbeBusy = false;
    }
  }

  /// 与线路事件上报一致的本机网络类型：wifi / mobile / none / unknown。
  Future<String> _deviceNetworkType() async {
    try {
      final values = await Connectivity().checkConnectivity();
      if (values.contains(ConnectivityResult.wifi)) return 'wifi';
      if (values.contains(ConnectivityResult.mobile)) return 'mobile';
      if (values.contains(ConnectivityResult.ethernet)) return 'wifi';
      if (values.isEmpty || values.every((e) => e == ConnectivityResult.none)) {
        return 'none';
      }
    } catch (_) {}
    return 'unknown';
  }

  /// 回前台轻量静默探：最多 1 批 5 条；不切线、不改 chip、不 Toast。
  Future<void> silentProbeOnResume() {
    return _silentProbeFuture ??= () async {
      try {
        await _silentProbeOnResumeBody();
      } finally {
        _silentProbeFuture = null;
      }
    }();
  }

  Future<void> _silentProbeOnResumeBody() async {
    if (!ref.mounted) return;
    if (_lineCheckFuture != null || _batchProbeBusy) {
      log.i('[Line] silentProbe skip: batch probe busy');
      return;
    }
    if (ref.read(authControllerProvider) != AuthStatus.authenticated) {
      return;
    }
    final kv = ref.read(kvStoreProvider);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final last = kv.lastBatchProbeAtMs ?? 0;
    if (nowMs - last < silentProbeCooldown.inMilliseconds) {
      log.i('[Line] silentProbe skip: cooldown');
      return;
    }
    try {
      final values = await Connectivity().checkConnectivity();
      final offline = values.isEmpty ||
          values.every((e) => e == ConnectivityResult.none);
      if (offline) {
        log.i('[Line] silentProbe skip: offline');
        return;
      }
    } catch (_) {
      // connectivity 失败仍尝试探，由超时自然失败。
    }
    if (!ref.mounted || _lineCheckFuture != null || _batchProbeBusy) return;

    _batchProbeBusy = true;
    await kv.setLastBatchProbeAtMs(nowMs);
    try {
      final manager = ref.read(lineManagerProvider);
      final prior = ref.read(lineProbeCacheProvider);
      final networkType = await _deviceNetworkType();
      var results = await manager.probeAllBatched(
        lines: LineRepository.instance.probeCandidateLines,
        priorHealth: prior,
        maxBatches: 1,
        deviceNetworkType: networkType,
        maxTier: 2,
      );
      if (!ref.mounted) return;
      final normalOk = results.any(
        (r) => r.outcome.ok && linePriorityTier(r.line.id) <= 2,
      );
      if (!normalOk) {
        final emergency = LineRepository.instance.probeCandidateLines
            .where((line) => isEmergencyTierLine(line.id))
            .toList(growable: false);
        if (emergency.isNotEmpty) {
          final extra = await manager.probeAllBatched(
            lines: emergency,
            priorHealth: prior,
            maxBatches: 1,
            deviceNetworkType: networkType,
            maxTier: 4,
          );
          if (!ref.mounted) return;
          results = [...results, ...extra];
        }
      }
      if (LineRepository.instance.hasRemoteConfig &&
          !results.any((r) => r.outcome.ok)) {
        final fallback = LineRepository.instance.builtinFallbackLines;
        if (fallback.isNotEmpty) {
          final extra = await manager.probeAllBatchedForAuth(
            lines: fallback,
            priorHealth: prior,
            deviceNetworkType: networkType,
          );
          if (!ref.mounted) return;
          results = [...results, ...extra];
        }
      }

      final cacheUpdates = <String, LineProbeCacheEntry>{};
      var okCount = 0;
      for (final r in results) {
        final entry = LineProbeCacheEntry.fromOutcome(r.outcome);
        cacheUpdates[r.line.id] = entry;
        if (r.outcome.ok) okCount++;
        await ref.read(lineEventQueueProvider).record(
              eventType: 'line_probe_result',
              triggerSource: 'silent_resume',
              line: r.line,
              success: r.outcome.ok,
              latencyMs: r.outcome.latencyMs,
              errorCategory: r.outcome.ok
                  ? null
                  : (r.outcome.errorCategory ?? 'unknown'),
              errorMessage: r.outcome.errorMessage,
              apiPath: '/line/ping',
              httpStatus: r.outcome.httpStatus,
            );
      }
      if (ref.mounted) {
        ref.read(lineProbeCacheProvider.notifier).upsertAll(cacheUpdates);
      }
      final mergedCache = <String, LineProbeCacheEntry>{
        ...ref.read(lineProbeCacheProvider),
        ...cacheUpdates,
      };
      lastHealthyLines = _preferConfiguredHealthy(
        mergeSilentHealthyLines(
          previousHealthy: lastHealthyLines,
          cache: mergedCache,
          batchResults: results,
          nowMs: DateTime.now().millisecondsSinceEpoch,
          ttlMs: silentHealthyTtl.inMilliseconds,
        ),
      );
      await ref.read(lineEventQueueProvider).record(
            eventType: 'line_probe_round',
            triggerSource: 'silent_resume',
            success: okCount > 0,
            extra: {
              'lineCount': results.length,
              'okCount': okCount,
              'failCount': results.length - okCount,
              'maxBatches': 1,
            },
          );
      unawaited(ref.read(lineEventQueueProvider).flush());
      log.i(
        '[Line] silentProbe probed=${results.length} ok=$okCount '
        'healthy=${lastHealthyLines.length}',
      );
    } finally {
      _batchProbeBusy = false;
    }
  }

  /// Domestic-only: when a full probe round has zero healthy lines, contrast
  /// against a China public endpoint to classify user-network vs line outage.
  Future<void> _recordPublicContrastRound({
    required String triggerSource,
    required int lineCount,
    required int okCount,
    required int failCount,
  }) async {
    if (!ref.mounted) return;
    final phone = ref.read(kvStoreProvider).loginPhone;
    final domestic = PublicNetProbe.isDomesticEligible(loginPhone: phone);
    if (!domestic) {
      await ref.read(lineEventQueueProvider).record(
            eventType: 'line_probe_round',
            triggerSource: triggerSource,
            success: false,
            extra: const PublicProbeResult(ok: false, host: '').toExtra(
              lineCount: lineCount,
              okCount: okCount,
              failCount: failCount,
              triggerSource: triggerSource,
              domesticEligible: false,
              skipReason: 'foreign_or_unknown',
            ),
          );
      return;
    }

    final public = await PublicNetProbe.probe();
    if (!ref.mounted) return;
    log.i(
      '[Line] public contrast ok=${public.ok} host=${public.host} '
      'ms=${public.latencyMs} (all lines failed)',
    );
    await ref.read(lineEventQueueProvider).record(
          eventType: 'line_probe_round',
          triggerSource: triggerSource,
          success: public.ok,
          latencyMs: public.latencyMs,
          errorCategory: public.ok ? null : public.errorCategory,
          errorMessage: public.errorMessage,
          apiPath: public.host.isEmpty ? null : 'public://${public.host}',
          httpStatus: public.httpStatus,
          extra: public.toExtra(
            lineCount: lineCount,
            okCount: okCount,
            failCount: failCount,
            triggerSource: triggerSource,
            domesticEligible: true,
          ),
        );
  }

  /// 并发探活 → 选可用线。登录页进入时用；已登录切线时会重连 WS。
  Future<bool> _probeAllAndSelectBest({bool exhaustive = false}) async {
    if (!ref.mounted) return false;
    final epoch = _probeEpoch;
    final fromLine = state;
    ref.read(configStoreProvider.notifier).setLineStatus(WsStatus.connecting);
    await refreshHealthyLines(
      triggerSource: 'auth_probe_all',
      exhaustive: exhaustive,
      // 全量重检仍探完；日常登录通 1 条即切，缩短等待。
      fastAuth: !exhaustive,
    );
    if (!ref.mounted) return false;
    if (epoch != _probeEpoch) {
      log.i('[Line] probeAll superseded, skip select');
      return false;
    }

    final healthy = lastHealthyLines;
    if (healthy.isEmpty) {
      if (epoch == _probeEpoch) {
        ref
            .read(configStoreProvider.notifier)
            .setLineStatus(WsStatus.disconnected);
      }
      log.w('[Line] probeAll: none available');
      return false;
    }

    final productionIds = {
      for (final line in LineRepository.instance.productionLines) line.id,
    };
    final selected = LineSwitchUtil.pickProbeSelectTarget(
      current: fromLine,
      healthySortedByLatency: healthy,
      productionIds: productionIds,
    );
    final selectedMs = ref.read(lineProbeCacheProvider)[selected.id]?.latencyMs;

    if (selected.id != fromLine.id) {
      final kv = ref.read(kvStoreProvider);
      await _applyLineId(selected, kv: kv);
      if (!ref.mounted) return false;
      if (epoch != _probeEpoch) {
        log.i('[Line] probeAll select superseded after apply');
        return false;
      }
      await ref.read(lineEventQueueProvider).record(
            eventType: 'line_switch',
            triggerSource: 'auto_probe_select',
            line: selected,
            fromLineId: fromLine.id,
            toLineId: selected.id,
            success: true,
            latencyMs: selectedMs,
          );
      log.i(
        '[Line] auto select ${selected.name}(${selected.host}) '
        '${selectedMs ?? '-'}ms (was ${fromLine.id})',
      );
      final token = kv.accessToken;
      if (token != null && token.isNotEmpty) {
        await onLineSwitched();
      }
    } else {
      log.i(
        '[Line] keep ${selected.id} after probeAll (${selectedMs ?? '-'}ms)',
      );
    }

    if (epoch != _probeEpoch) {
      log.i('[Line] probeAll superseded before status write');
      return false;
    }
    ref.read(configStoreProvider.notifier).setLineStatus(WsStatus.connected);
    unawaited(ref.read(lineEventQueueProvider).flush());
    // 通 1 条就放行后，后台再凑几条候选，供发码失败自动切线。
    if (!exhaustive) {
      unawaited(_topUpHealthyLinesAfterAuth());
    }
    return true;
  }

  /// 登录快速探通后补探更多通线（不改当前线、不改 chip）。
  Future<void> _topUpHealthyLinesAfterAuth() async {
    if (!ref.mounted) return;
    if (_batchProbeBusy) return;
    if (lastHealthyLines.length >= LineManager.batchProbeStopWhenHealthy) {
      return;
    }
    try {
      await refreshHealthyLines(
        triggerSource: 'auth_probe_topup',
        fastAuth: false,
      );
    } catch (e) {
      log.w('[Line] auth top-up probe failed: $e');
    }
  }

  /// 注册/登录请求网络失败后：切到下一条已探通且未试过的线路。
  /// 若缓存为空则重新并发探活。找不到返回 null。
  Future<LineConfig?> failoverToNextHealthyLine({
    required Set<String> triedIds,
    String triggerSource = 'auth_request_failover',
  }) async {
    if (!ref.mounted) return null;

    LineConfig? pick() => LineSwitchUtil.nextHealthyCandidate(
          healthySortedByLatency: _preferConfiguredHealthy(lastHealthyLines),
          triedIds: triedIds,
        );

    var next = pick();
    if (next == null) {
      // 等登录后台补探结束，通常已有更多候选，避免立刻再开一轮。
      for (var i = 0; i < 40 && _batchProbeBusy; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        if (!ref.mounted) return null;
      }
      next = pick();
    }
    if (next == null) {
      log.i('[Line] failover: refresh probe batch (tried=$triedIds)');
      // 发码/登录失败切线需要多条候选；勿走 fastAuth（通 1 条即停）。
      await refreshHealthyLines(
        triggerSource: triggerSource,
        fastAuth: false,
      );
      if (!ref.mounted) return null;
      next = pick();
    }
    if (next == null) {
      log.w('[Line] failover: no remaining healthy line');
      return null;
    }
    if (next.id == state.id) {
      // 探活又选回当前线，但当前已在 tried 里；强制应用到下一条候选。
      final forced = lastHealthyLines.where((l) => !triedIds.contains(l.id));
      next = forced.isEmpty ? null : forced.first;
      if (next == null) return null;
    }

    final fromLine = state;
    final kv = ref.read(kvStoreProvider);
    await _applyLineId(next, kv: kv);
    if (!ref.mounted) return null;
    ref.read(configStoreProvider.notifier).setLineStatus(WsStatus.connected);
    await ref.read(lineEventQueueProvider).record(
          eventType: 'line_switch',
          triggerSource: triggerSource,
          line: next,
          fromLineId: fromLine.id,
          toLineId: next.id,
          success: true,
        );
    unawaited(ref.read(lineEventQueueProvider).flush());
    log.i(
      '[Line] auth failover ${fromLine.id} -> ${next.id} (${next.host})',
    );
    return next;
  }
}

final lineProvider =
    NotifierProvider<LineNotifier, LineConfig>(LineNotifier.new);

/// 最近一次各线路探活缓存（面板展示通/不通/延迟；Hive 持久化供下次优先探通线）。
class LineProbeCacheNotifier extends Notifier<Map<String, LineProbeCacheEntry>> {
  @override
  Map<String, LineProbeCacheEntry> build() {
    return _loadFromKv(ref.read(kvStoreProvider));
  }

  static Map<String, LineProbeCacheEntry> _loadFromKv(KvStore kv) {
    final raw = kv.lineProbeHealthRaw;
    if (raw.isEmpty) return const {};
    final out = <String, LineProbeCacheEntry>{};
    for (final e in raw.entries) {
      final v = e.value;
      if (v is! Map) continue;
      final map = Map<String, dynamic>.from(v);
      final ok = map['ok'] == true;
      final checkedAtMs = (map['checkedAtMs'] is num)
          ? (map['checkedAtMs'] as num).toInt()
          : 0;
      final latencyMs = map['latencyMs'] is num
          ? (map['latencyMs'] as num).toInt()
          : null;
      out[e.key] = LineProbeCacheEntry(
        ok: ok,
        checkedAtMs: checkedAtMs,
        latencyMs: latencyMs,
        errorCategory: map['errorCategory']?.toString(),
      );
    }
    return out;
  }

  Future<void> _persist() async {
    final kv = ref.read(kvStoreProvider);
    final map = <String, dynamic>{};
    for (final e in state.entries) {
      map[e.key] = {
        'ok': e.value.ok,
        'checkedAtMs': e.value.checkedAtMs,
        'latencyMs': e.value.latencyMs,
        if (e.value.errorCategory != null)
          'errorCategory': e.value.errorCategory,
      };
    }
    await kv.setLineProbeHealthJson(jsonEncode(map));
  }

  void upsert(String lineId, LineProbeCacheEntry entry) {
    state = {...state, lineId: entry};
    unawaited(_persist());
  }

  void upsertAll(Map<String, LineProbeCacheEntry> entries) {
    if (entries.isEmpty) return;
    state = {...state, ...entries};
    unawaited(_persist());
  }
}

final lineProbeCacheProvider =
    NotifierProvider<LineProbeCacheNotifier, Map<String, LineProbeCacheEntry>>(
  LineProbeCacheNotifier.new,
);

final lineEventQueueProvider = Provider<LineEventQueue>((ref) {
  return LineEventQueue(
    kv: ref.read(kvStoreProvider),
    getLine: () => ref.read(lineProvider),
    getBaseUrl: () => ref.read(lineProvider).baseUrl,
  );
});

/// 全局 Dio 客户端（含 token 单飞刷新）。baseUrl 随当前线路动态变化。
final dioClientProvider = Provider<DioClient>((ref) {
  final kv = ref.read(kvStoreProvider);
  return DioClient(
    kv: kv,
    getBaseUrl: () => ref.read(lineProvider).baseUrl,
    onLineFallback: () =>
        ref.read(lineProvider.notifier).fallbackOnConnectionError(),
    onRequestSuccess: () {
      ref.read(lineProvider.notifier).markCurrentLineConnected();
      return ref.read(lineEventQueueProvider).flush();
    },
    onConnectionError: (err) => ref.read(lineEventQueueProvider).record(
          eventType: 'api_connection_failure',
          triggerSource: 'dio',
          success: false,
          error: err,
          apiPath: err.requestOptions.path,
          httpStatus: err.response?.statusCode,
        ),
    onAuthFail: () {
      // 防重入：线路抖动/并发 401 时只踢一次。
      if (ref.read(authControllerProvider) != AuthStatus.authenticated) {
        return;
      }
      // handleSessionExpired 内会清 token；保留记住的手机号/密码。
      ref.read(authControllerProvider.notifier).handleSessionExpired();
      log.w('[Auth] 登录已过期，已退出登录');
    },
  );
});
