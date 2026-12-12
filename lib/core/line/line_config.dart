// Built-in APP lines (bootstrap). Runtime list may be overridden via [LineRepository].
import 'package:flutter/foundation.dart';

class LineConfig {
  const LineConfig({
    required this.id,
    required this.name,
    required this.label,
    required this.host,
    required this.baseUrl,
    required this.wsUrl,
    required this.scanUrl,
  });

  final String id;
  final String name;
  final String label;
  final String host;
  final String baseUrl;
  final String wsUrl;
  final String scanUrl;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'label': label,
        'host': host,
        'baseUrl': baseUrl,
        'wsUrl': wsUrl,
        'scanUrl': scanUrl,
      };

  factory LineConfig.fromJson(Map<String, dynamic> json) {
    return LineConfig(
      id: normalizeLegacyLineId(
        (json['id'] ?? json['lineKey'] ?? '').toString(),
      ),
      name: (json['name'] ?? '').toString(),
      label: (json['label'] ?? '').toString(),
      host: (json['host'] ?? '').toString(),
      baseUrl: (json['baseUrl'] ?? '').toString(),
      wsUrl: (json['wsUrl'] ?? '').toString(),
      scanUrl: (json['scanUrl'] ?? '').toString(),
    );
  }
}

const String kLineStorageKey = 'app_line_id';

const kAppEnv = String.fromEnvironment('APP_ENV', defaultValue: 'prod');

/// Bump when package builtin seeds change so cold clients re-pull /line/config.
const kLineConfigVersion = '2026-12-12-ydyss-scan';

/// 1 级主用线路。
const Set<String> kTier1LineIds = {'line1'};

/// 2 级备用线路。主用不通才用。
const Set<String> kTier2LineIds = {'line2'};

/// 3 级主用应急。主用和备用都不通才用。
const Set<String> kTier3LineIds = {'line3'};

/// 4 级备用应急（line4）。主用应急也不通才用。

/// 旧 line_key → 新 line1~line37（发版前客户端本地缓存兼容）。
const Map<String, String> kLegacyLineIdMap = {
  'line448': 'line1',
  'line457': 'line2',
  'line477': 'line3',
  'line390': 'line4',
  'line439': 'line5',
  'line479': 'line6',
  'line449': 'line7',
  'line458': 'line8',
  'line468': 'line9',
  'line478': 'line10',
  'line450': 'line11',
  'line459': 'line12',
  'line469': 'line13',
  'line480': 'line14',
  'line451': 'line15',
  'line460': 'line16',
  'line470': 'line17',
  'line481': 'line18',
  'line452': 'line19',
  'line462': 'line20',
  'line472': 'line21',
  'line482': 'line22',
  'line433': 'line23',
  'line386': 'line24',
  'line427': 'line25',
  'line118': 'line26',
  'line59': 'line27',
  'line391': 'line28',
  'line52': 'line29',
  'line56': 'line30',
  'line388': 'line31',
  'line55': 'line32',
  'line65': 'line33',
  'line109': 'line34',
  'line119': 'line35',
  'line461': 'line36',
  'line471': 'line37',
};

String normalizeLegacyLineId(String id) {
  if (id.isEmpty) return id;
  return kLegacyLineIdMap[id] ?? id;
}

/// 内置兜底线和服务器线路会共用 line1–line4，探活和缓存必须用另一套 id。
const String kBuiltinFallbackIdPrefix = 'builtin-';

bool isBuiltinFallbackId(String id) => id.startsWith(kBuiltinFallbackIdPrefix);

String builtinFallbackId(String seedId) => '$kBuiltinFallbackIdPrefix$seedId';

String builtinFallbackSeedId(String id) =>
    isBuiltinFallbackId(id) ? id.substring(kBuiltinFallbackIdPrefix.length) : id;

/// 同一条内置线路的兜底副本：host 不变，id 加上前缀，避免和已下发的 line1–line4 抢缓存。
LineConfig asBuiltinFallback(LineConfig seed) => LineConfig(
      id: builtinFallbackId(seed.id),
      name: seed.name,
      label: seed.label,
      host: seed.host,
      baseUrl: seed.baseUrl,
      wsUrl: seed.wsUrl,
      scanUrl: seed.scanUrl,
    );

/// 线路优先级：1 最高，4 为兜底（含远程-only）。
int linePriorityTier(String id) {
  final normalized = normalizeLegacyLineId(builtinFallbackSeedId(id));
  if (kTier1LineIds.contains(normalized)) return 1;
  if (kTier2LineIds.contains(normalized)) return 2;
  if (kTier3LineIds.contains(normalized)) return 3;
  return 4;
}

/// 日常主动池：主用 + 备用。应急线不进日常探活。
bool isActiveTierLine(String id) => linePriorityTier(id) <= 2;

/// 应急线：仅主用和备用都不通时使用。
bool isEmergencyTierLine(String id) => linePriorityTier(id) >= 3;

/// 兼容旧 preferred 语义：主动池 = 主用 + 备用。
bool isPreferredBuiltinLine(String id) => isActiveTierLine(id);

/// @deprecated 使用 [isActiveTierLine]；保留供旧测试引用。
const Set<String> kPreferredBuiltinLineIds = {
  'line1',
  'line2',
};

LineConfig _prodBuiltin({
  required String id,
  required String name,
  required String label,
  required String host,
}) =>
    LineConfig(
      id: id,
      name: name,
      label: label,
      host: host,
      baseUrl: 'https://$host/api',
      wsUrl: 'wss://$host/im',
      scanUrl: 'https://$host',
    );

/// 冷启动只留 4 条：主用、备用、主用应急、备用应急。
final List<LineConfig> kBuiltinProdLines = [
  _prodBuiltin(
    id: 'line1',
    name: '主用线路',
    label: 'ukk.ydyss.com',
    host: 'ukk.ydyss.com',
  ),
  _prodBuiltin(
    id: 'line2',
    name: '备用线路',
    label: 'tara.tararaja.com',
    host: 'tara.tararaja.com',
  ),
  _prodBuiltin(
    id: 'line3',
    name: '主用应急线路',
    label: 'baa.fbfxi.com',
    host: 'baa.fbfxi.com',
  ),
  _prodBuiltin(
    id: 'line4',
    name: '备用应急线路',
    label: 'maya.mayazozy.com',
    host: 'maya.mayazozy.com',
  ),
];

/// 生产包只保留这四个 host。远端或本地缓存里的旧域名直接丢掉。
/// 扫码地址若还是旧域名，改成该线路自己的 https host。
List<LineConfig> retainBuiltinProdHosts(List<LineConfig> lines) {
  if (kAppEnv == 'test') return lines;
  final allowed = {for (final line in kBuiltinProdLines) line.host};
  return [
    for (final line in lines)
      if (allowed.contains(line.host)) _withProdScanHost(line, allowed),
  ];
}

LineConfig _withProdScanHost(LineConfig line, Set<String> allowed) {
  final scanHost = Uri.tryParse(line.scanUrl)?.host.toLowerCase() ?? '';
  if (allowed.contains(scanHost)) return line;
  return LineConfig(
    id: line.id,
    name: line.name,
    label: line.label,
    host: line.host,
    baseUrl: line.baseUrl,
    wsUrl: line.wsUrl,
    scanUrl: 'https://${line.host}',
  );
}

LineConfig _testBuiltin({
  required String id,
  required String name,
  required String label,
  required String host,
}) =>
    LineConfig(
      id: id,
      name: name,
      label: label,
      host: host,
      baseUrl: 'https://$host/api',
      wsUrl: 'wss://$host/im',
      scanUrl: 'https://novali.de010.com',
    );

final List<LineConfig> kBuiltinTestLines = [
  _testBuiltin(
    id: 'line1',
    name: 'line1',
    label: 'de010 主线路',
    host: 'kivola.de010.com',
  ),
  _testBuiltin(
    id: 'line2',
    name: 'line2',
    label: 'de010 备用线路1',
    host: 'mexato.de010.com',
  ),
  _testBuiltin(
    id: 'line3',
    name: 'line3',
    label: 'de010 备用线路2',
    host: 'roxani.de010.com',
  ),
  _testBuiltin(
    id: 'line4',
    name: 'line4',
    label: 'de010 备用线路3',
    host: 'setura.de010.com',
  ),
];

List<LineConfig> get kBuiltinProductionLines =>
    kAppEnv == 'test' ? kBuiltinTestLines : kBuiltinProdLines;

const LineConfig kLocalDevLine = LineConfig(
  id: 'line_local',
  name: '本地调试',
  label: '127.0.0.1（adb reverse）',
  host: '127.0.0.1',
  baseUrl: 'http://127.0.0.1:27418',
  wsUrl: 'ws://127.0.0.1:27893/im',
  scanUrl: 'http://127.0.0.1:8080',
);

const String kLocalDevLanHost =
    String.fromEnvironment('LOCAL_DEV_HOST', defaultValue: '');

List<String> get kLocalDevProbeHosts {
  if (kLocalDevLanHost.isEmpty) return const ['127.0.0.1'];
  return ['127.0.0.1', kLocalDevLanHost];
}

LineConfig localDevLineForHost(String host) => LineConfig(
      id: 'line_local',
      name: '本地调试',
      label: '本地 DEV ($host)',
      host: host,
      baseUrl: 'http://$host:27418',
      wsUrl: 'ws://$host:27893/im',
      scanUrl: 'http://$host:8080',
    );

/// Compatibility: runtime overrides via [bindLineRuntime] (LineRepository).
List<LineConfig> Function()? _productionLinesOverride;
List<LineConfig> Function()? _visibleLinesOverride;
LineConfig Function(String?)? _byIdOverride;
LineConfig Function()? _defaultLineOverride;
String Function()? _configVersionOverride;

void bindLineRuntime({
  required List<LineConfig> Function() productionLines,
  required List<LineConfig> Function() visibleLines,
  required LineConfig Function(String?) byId,
  required LineConfig Function() defaultLine,
  required String Function() configVersion,
}) {
  _productionLinesOverride = productionLines;
  _visibleLinesOverride = visibleLines;
  _byIdOverride = byId;
  _defaultLineOverride = defaultLine;
  _configVersionOverride = configVersion;
}

String get effectiveLineConfigVersion =>
    _configVersionOverride?.call() ?? kLineConfigVersion;

/// Runtime production lines (remote cache or builtin).
List<LineConfig> get kProductionLines =>
    _productionLinesOverride?.call() ?? kBuiltinProductionLines;

List<LineConfig> get kLines => kProductionLines;

List<LineConfig> get kVisibleLines =>
    _visibleLinesOverride?.call() ??
    (kDebugMode ? [kLocalDevLine, ...kBuiltinProductionLines] : kBuiltinProductionLines);

LineConfig get kDefaultLine =>
    _defaultLineOverride?.call() ??
    (kDebugMode ? kLocalDevLine : kBuiltinProductionLines.first);

LineConfig lineById(String? id) {
  final override = _byIdOverride;
  if (override != null) return override(id);
  if (id == null) return kDefaultLine;
  final normalized = normalizeLegacyLineId(id);
  if (normalized == 'line_local' && !kDebugMode) {
    return kBuiltinProductionLines.first;
  }
  for (final line in kVisibleLines) {
    if (line.id == normalized) return line;
  }
  for (final seed in kBuiltinProductionLines) {
    if (seed.id == normalized) return seed;
  }
  return kDefaultLine;
}
