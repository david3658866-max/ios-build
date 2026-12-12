import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vortek/core/config/app_constants.dart';
import 'package:vortek/core/line/line_config.dart';
import 'package:vortek/core/storage/kv_store.dart';
import 'package:vortek/services/diagnostics/login_diagnostics.dart';
import 'package:vortek/services/line_event_queue.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory hiveDir;
  late KvStore kv;
  late LineEventQueue queue;

  setUpAll(() {
    PackageInfo.setMockInitialValues(
      appName: 'vortek',
      packageName: 'com.vortek.test',
      version: '9.9.9',
      buildNumber: '1',
      buildSignature: '',
    );
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    hiveDir = await Directory.systemTemp.createTemp('login_diag_');
    Hive.init(hiveDir.path);
    kv = await KvStore.open();
    queue = LineEventQueue(
      kv: kv,
      getLine: () => kDefaultLine,
      getBaseUrl: () => 'http://127.0.0.1',
    );
  });

  tearDown(() async {
    await Hive.close();
    if (hiveDir.existsSync()) {
      await hiveDir.delete(recursive: true);
    }
  });

  List<Map<String, dynamic>> loadEvents() {
    final raw = kv.get<String>(StorageKeys.lineEventQueue);
    if (raw == null || raw.isEmpty) return [];
    return (jsonDecode(raw) as List)
        .whereType<Map>()
        .map((e) => e.cast<String, dynamic>())
        .toList();
  }

  test('login_phase 写入本地队列并带 attemptId/phase', () async {
    final attemptId = LoginDiagnostics.newAttemptId();
    await LoginDiagnostics.phase(
      queue,
      attemptId: attemptId,
      phase: 'start',
      success: true,
    );
    await LoginDiagnostics.phase(
      queue,
      attemptId: attemptId,
      phase: 'hang',
      success: false,
      errorCategory: 'timeout',
      errorMessage: 'login_hang',
    );

    final events = loadEvents();
    expect(events.length, 2);
    expect(events.every((e) => e['eventType'] == 'login_phase'), isTrue);
    final hang = events.last;
    final extra = jsonDecode(hang['extraJson'] as String) as Map;
    expect(extra['attemptId'], attemptId);
    expect(extra['phase'], 'hang');
    expect(hang['success'], isFalse);
    expect(hang['errorCategory'], 'timeout');
  });

  test('队列满时优先保留 login_phase hang', () async {
    for (var i = 0; i < 1000; i++) {
      await queue.record(
        eventType: 'line_probe_result',
        success: true,
        latencyMs: 10,
      );
    }
    await LoginDiagnostics.phase(
      queue,
      attemptId: 'attempt-keep',
      phase: 'hang',
      success: false,
      errorCategory: 'timeout',
      errorMessage: 'login_hang',
    );
    for (var i = 0; i < 50; i++) {
      await queue.record(
        eventType: 'line_probe_result',
        success: true,
        latencyMs: 1,
      );
    }

    final events = loadEvents();
    final hasHang = events.any((e) {
      if (e['eventType'] != 'login_phase') return false;
      final extra = jsonDecode(e['extraJson'] as String) as Map;
      return extra['phase'] == 'hang';
    });
    expect(hasHang, isTrue);
  });

  test('timedStep 超时走 onTimeout 并记 phase', () async {
    final attemptId = LoginDiagnostics.newAttemptId();
    final value = await LoginDiagnostics.timedStep<String>(
      queue: queue,
      attemptId: attemptId,
      phaseName: 'device_check',
      timeout: const Duration(milliseconds: 30),
      run: () async {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        return 'late';
      },
      onTimeout: () => 'fallback',
    );
    expect(value, 'fallback');
    final events = loadEvents();
    expect(events, isNotEmpty);
    final last = events.last;
    final extra = jsonDecode(last['extraJson'] as String) as Map;
    expect(extra['phase'], 'device_check');
    expect(last['success'], isFalse);
    expect(last['errorCategory'], 'timeout');
  });
}
