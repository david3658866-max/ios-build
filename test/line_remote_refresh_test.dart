import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vortek/core/line/line_config.dart';
import 'package:vortek/core/line/line_repository.dart';

class _MemAdapter implements HttpClientAdapter {
  _MemAdapter(this.handler);
  final ResponseBody Function(RequestOptions) handler;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async =>
      handler(options);
}

void main() {
  test('mergeWithBuiltins lets remote overwrite same id and keeps remote-only',
      () {
    final remote = [
      const LineConfig(
        id: 'line1',
        name: '线路1-远程',
        label: 'remote',
        host: 'new-main.test',
        baseUrl: 'https://new-main.test/api',
        wsUrl: 'wss://new-main.test/im',
        scanUrl: 'https://h5.test',
      ),
      const LineConfig(
        id: 'lineX',
        name: 'REMOTE_ONLY',
        label: 'added',
        host: 'x.test',
        baseUrl: 'https://x.test/api',
        wsUrl: 'wss://x.test/im',
        scanUrl: 'https://h5.test',
      ),
    ];
    final merged = LineRepository.mergeWithBuiltins(remote);
    expect(merged.map((e) => e.id).toList(), ['line1', 'lineX']);
    expect(merged.first.host, 'new-main.test');
    // Admin omitted builtins are not re-injected.
    expect(merged.any((e) => e.id == 'line2'), isFalse);
  });

  test('refreshFromRemote applies remote list (no builtin re-inject)', () async {
    final repo = LineRepository.instance;
    final dio = Dio(BaseOptions(baseUrl: 'https://example.test'));
    dio.httpClientAdapter = _MemAdapter((options) {
      final payload = {
        'configVersion': 'merge-verify-v1',
        'notModified': false,
        'lines': [
          {
            'id': 'line1',
            'name': '线路1',
            'label': 'remote-verify',
            'host': 'kivola.de010.com',
            'baseUrl': 'https://kivola.de010.com/api',
            'wsUrl': 'wss://kivola.de010.com/im',
            'scanUrl': 'https://novali.de010.com',
          },
          {
            'id': 'lineX',
            'name': 'REMOTE_VERIFY_LINE',
            'label': 'added-by-remote',
            'host': 'new.de010.com',
            'baseUrl': 'https://new.de010.com/api',
            'wsUrl': 'wss://new.de010.com/im',
            'scanUrl': 'https://novali.de010.com',
          },
        ],
      };
      return ResponseBody.fromString(
        jsonEncode(payload),
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    });

    final reached = await repo.refreshFromRemote(dio);
    expect(reached, isTrue);
    expect(repo.hasRemoteConfig, isTrue);
    expect(repo.productionLines.map((e) => e.id).toList(), ['line1', 'lineX']);
    expect(repo.productionLines.first.host, 'kivola.de010.com');
    expect(repo.probeCandidateLines.map((e) => e.id).toList(), ['line1', 'lineX']);
    expect(repo.builtinFallbackLines.map((e) => e.host), [
      'ukk.ydyss.com',
      'tara.tararaja.com',
      'baa.fbfxi.com',
      'maya.mayazozy.com',
    ]);
    expect(repo.builtinFallbackLines.map((e) => e.id), [
      'builtin-line1',
      'builtin-line2',
      'builtin-line3',
      'builtin-line4',
    ]);
    expect(repo.configPullLines.map((e) => e.host).toList(), [
      'kivola.de010.com',
      'new.de010.com',
      'ukk.ydyss.com',
      'tara.tararaja.com',
      'baa.fbfxi.com',
      'maya.mayazozy.com',
    ]);
  });

  test('refreshFromRemote uses absolute baseUrl when provided', () async {
    final repo = LineRepository.instance;
    final dio = Dio(BaseOptions(baseUrl: 'https://dead.invalid/api'));
    String? hitPath;
    dio.httpClientAdapter = _MemAdapter((options) {
      hitPath = options.path;
      final payload = {
        'configVersion': 'via-healthy-v1',
        'notModified': false,
        'lines': [
          {
            'id': 'line5',
            'name': '线路5',
            'label': 'ok',
            'host': 'breeze.bgznp.com',
            'baseUrl': 'https://breeze.bgznp.com/api',
            'wsUrl': 'wss://breeze.bgznp.com/im',
            'scanUrl': 'https://kavun.bgznp.com',
          },
        ],
      };
      return ResponseBody.fromString(
        jsonEncode(payload),
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    });

    final reached = await repo.refreshFromRemote(
      dio,
      baseUrl: 'https://breeze.bgznp.com/api',
    );
    expect(reached, isTrue);
    expect(hitPath, 'https://breeze.bgznp.com/api/line/config');
    expect(repo.productionLines.single.host, 'breeze.bgznp.com');
    expect(repo.builtinFallbackLines.map((e) => e.host), [
      'ukk.ydyss.com',
      'tara.tararaja.com',
      'baa.fbfxi.com',
      'maya.mayazozy.com',
    ]);
  });

  test('prod builtins seed four lines in emergency order', () {
    expect(kBuiltinProdLines.length, 4);
    expect(kBuiltinProdLines[0].host, 'ukk.ydyss.com');
    expect(kBuiltinProdLines[1].host, 'tara.tararaja.com');
    expect(kBuiltinProdLines[2].host, 'baa.fbfxi.com');
    expect(kBuiltinProdLines[3].host, 'maya.mayazozy.com');
    expect(kBuiltinProdLines[0].scanUrl, 'https://ukk.ydyss.com');
    expect(kBuiltinProdLines[1].scanUrl, 'https://tara.tararaja.com');
    expect(kBuiltinProdLines[2].scanUrl, 'https://baa.fbfxi.com');
    expect(kBuiltinProdLines[3].scanUrl, 'https://maya.mayazozy.com');
    expect(linePriorityTier('line1'), 1);
    expect(linePriorityTier('line2'), 2);
    expect(linePriorityTier('line3'), 3);
    expect(linePriorityTier('line4'), 4);
    expect(linePriorityTier('builtin-line1'), 1);
    expect(linePriorityTier('builtin-line3'), 3);
    expect(linePriorityTier('builtin-line4'), 4);
    expect(isActiveTierLine('line2'), isTrue);
    expect(isEmergencyTierLine('line3'), isTrue);
    expect(isEmergencyTierLine('line4'), isTrue);
    expect(kLineConfigVersion, '2026-12-12-ydyss-scan');
    final rewritten = retainBuiltinProdHosts([
      const LineConfig(
        id: 'line1',
        name: '主用线路',
        label: 'ukk.ydyss.com',
        host: 'ukk.ydyss.com',
        baseUrl: 'https://ukk.ydyss.com/api',
        wsUrl: 'wss://ukk.ydyss.com/im',
        scanUrl: 'https://jjk5.bobobo.site',
      ),
    ]);
    expect(rewritten.single.scanUrl, 'https://ukk.ydyss.com');
    expect(normalizeLegacyLineId('line448'), 'line1');
  });

  test('five server lines still keep all four builtin hosts as fallback', () async {
    final repo = LineRepository.instance;
    final dio = Dio();
    dio.httpClientAdapter = _MemAdapter((options) {
      final lines = [
        ['line1', 'jjk.hpp100.com'],
        ['line2', 'xtw.hpp100.com'],
        ['line3', 'xtwg.bobobo.site'],
        ['line4', 'jjk5.bobobo.site'],
        ['line39', 'okup.panjimaoxian.site'],
      ];
      final payload = {
        'configVersion': 'five-v1',
        'notModified': false,
        'lines': [
          for (final pair in lines)
            {
              'id': pair[0],
              'name': pair[0],
              'label': pair[1],
              'host': pair[1],
              'baseUrl': 'https://${pair[1]}/api',
              'wsUrl': 'wss://${pair[1]}/im',
              'scanUrl': 'https://${pair[1]}',
            },
        ],
      };
      return ResponseBody.fromString(
        jsonEncode(payload),
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    });

    final reached = await repo.refreshFromRemote(dio);
    expect(reached, isTrue);
    expect(repo.productionLines.map((e) => e.id), [
      'line1',
      'line2',
      'line3',
      'line4',
      'line39',
    ]);
    expect(repo.builtinFallbackLines.map((e) => e.host), [
      'ukk.ydyss.com',
      'tara.tararaja.com',
      'baa.fbfxi.com',
      'maya.mayazozy.com',
    ]);
    expect(repo.builtinFallbackLines.map((e) => e.id), [
      'builtin-line1',
      'builtin-line2',
      'builtin-line3',
      'builtin-line4',
    ]);
    expect(repo.configPullLines.map((e) => e.host), [
      'jjk.hpp100.com',
      'xtw.hpp100.com',
      'xtwg.bobobo.site',
      'jjk5.bobobo.site',
      'okup.panjimaoxian.site',
      'ukk.ydyss.com',
      'tara.tararaja.com',
      'baa.fbfxi.com',
      'maya.mayazozy.com',
    ]);
    final restored = repo.byId('builtin-line1');
    expect(restored.id, 'builtin-line1');
    expect(restored.host, 'ukk.ydyss.com');
    expect(repo.byId('line1').host, 'jjk.hpp100.com');
  });
}
