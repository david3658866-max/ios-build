import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:uuid/uuid.dart';

import '../../core/http/api_result.dart';
import '../../core/utils/app_logger.dart';
import '../../core/utils/device_file_log.dart';
import '../line_event_queue.dart';
import 'ui_breadcrumb.dart';

/// 登录卡死排查：分阶段事件落本地队列（Hive），网络可用时经 `/line/event/report` 上传。
///
/// 不上传密码/完整硬件 ID / DeviceCheck token；只记是否有值、阶段耗时、线路摘要。
abstract final class LoginDiagnostics {
  /// 含设备采集 + 探线 + 最多 3 次登录换线，过短会误杀慢网用户。
  static const Duration hangTimeout = Duration(seconds: 90);
  static const Duration deviceStepTimeout = Duration(seconds: 5);
  static const Duration integrityTimeout = Duration(seconds: 3);

  static const _uuid = Uuid();

  static String newAttemptId() => _uuid.v4();

  static Future<void> phase(
    LineEventQueue queue, {
    required String attemptId,
    required String phase,
    required bool success,
    String triggerSource = 'login',
    int? latencyMs,
    String? errorCategory,
    String? errorMessage,
    Map<String, dynamic>? extra,
    bool flushNow = false,
  }) async {
    final payload = <String, dynamic>{
      'attemptId': attemptId,
      'phase': phase,
      ...?extra,
      'breadcrumbs': UiBreadcrumb.snapshot(),
    };
    final shortId =
        attemptId.length > 8 ? attemptId.substring(0, 8) : attemptId;
    final line = 'login_phase phase=$phase ok=$success '
        'attempt=$shortId'
        '${latencyMs == null ? '' : ' ${latencyMs}ms'}'
        '${errorMessage == null || errorMessage.isEmpty ? '' : ' err=$errorMessage'}';
    log.i('[LoginDiag] $line');
    unawaited(DeviceFileLog.appendDiag(line));
    await queue.record(
      eventType: 'login_phase',
      triggerSource: triggerSource,
      success: success,
      latencyMs: latencyMs,
      errorCategory: errorCategory,
      errorMessage: errorMessage,
      apiPath: '/login',
      extra: payload,
    );
    if (flushNow) {
      unawaited(queue.flush());
    }
  }

  /// 带超时的登录前设备步骤；超时返回 [onTimeout]，并记 phase 失败。
  static Future<T> timedStep<T>({
    required LineEventQueue queue,
    required String attemptId,
    required String phaseName,
    required Duration timeout,
    required Future<T> Function() run,
    required T Function() onTimeout,
  }) async {
    final sw = Stopwatch()..start();
    try {
      final value = await run().timeout(timeout);
      await phase(
        queue,
        attemptId: attemptId,
        phase: phaseName,
        success: true,
        latencyMs: sw.elapsedMilliseconds,
      );
      return value;
    } on TimeoutException {
      await phase(
        queue,
        attemptId: attemptId,
        phase: phaseName,
        success: false,
        latencyMs: sw.elapsedMilliseconds,
        errorCategory: 'timeout',
        errorMessage: '${phaseName}_timeout',
        flushNow: true,
      );
      return onTimeout();
    } catch (e) {
      await phase(
        queue,
        attemptId: attemptId,
        phase: phaseName,
        success: false,
        latencyMs: sw.elapsedMilliseconds,
        errorCategory: 'exception',
        errorMessage: e.toString(),
        flushNow: true,
      );
      rethrow;
    }
  }

  static Timer startHangWatchdog({
    required LineEventQueue queue,
    required String attemptId,
    required void Function(ApiException error) onHang,
  }) {
    return Timer(hangTimeout, () {
      unawaited(() async {
        await phase(
          queue,
          attemptId: attemptId,
          phase: 'hang',
          success: false,
          errorCategory: 'timeout',
          errorMessage: 'login_hang',
          latencyMs: hangTimeout.inMilliseconds,
          flushNow: true,
        );
        onHang(ApiException(-1, '登录超时，请检查网络后重试'));
      }());
    });
  }

  static Map<String, dynamic> envSummary({
    required bool rawHwPresent,
    required bool deviceCheckPresent,
    required bool emulatorSuspect,
    required bool isPhysicalDevice,
    String? networkType,
    bool? vpnActive,
    String? sensorLevel,
    String? platform,
  }) {
    return <String, dynamic>{
      'rawHwPresent': rawHwPresent,
      'deviceCheckPresent': deviceCheckPresent,
      'emulatorSuspect': emulatorSuspect,
      'isPhysicalDevice': isPhysicalDevice,
      'networkType': ?networkType,
      'vpnActive': ?vpnActive,
      'sensorLevel': ?sensorLevel,
      'platform': ?platform,
    };
  }
}

/// 未登录时也监听网络恢复，把积压的线路/登录诊断事件传上去。
class LineEventFlushOnNetwork {
  LineEventFlushOnNetwork(this._readQueue);

  final LineEventQueue Function() _readQueue;
  StreamSubscription<List<ConnectivityResult>>? _sub;
  bool _wasOffline = false;

  void start() {
    _sub?.cancel();
    _sub = Connectivity().onConnectivityChanged.listen((results) {
      final offline =
          results.isEmpty || results.every((r) => r == ConnectivityResult.none);
      if (offline) {
        _wasOffline = true;
        return;
      }
      if (_wasOffline) {
        _wasOffline = false;
      }
      unawaited(_readQueue().flush());
    });
  }

  void dispose() {
    _sub?.cancel();
    _sub = null;
  }
}
