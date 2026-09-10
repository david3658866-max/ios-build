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
const kLineConfigVersion = '2026-08-21-prod-dl-cn';

/// 1 级主线路。
const Set<String> kTier1LineIds = {'line1'};

/// 2 级固定备用（xtwg + okup）。
const Set<String> kTier2LineIds = {'line2', 'line3'};

/// 3 级备用。
const Set<String> kTier3LineIds = {'line4', 'line5', 'line6'};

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

/// 线路优先级：1 最高，4 为兜底（含远程-only）。
int linePriorityTier(String id) {
  final normalized = normalizeLegacyLineId(id);
  if (kTier1LineIds.contains(normalized)) return 1;
  if (kTier2LineIds.contains(normalized)) return 2;
  if (kTier3LineIds.contains(normalized)) return 3;
  return 4;
}

/// 1~3 级主动池；4 级仅兜底。
bool isActiveTierLine(String id) => linePriorityTier(id) <= 3;

/// 兼容旧 preferred 语义：主动池 = tier 1~3。
bool isPreferredBuiltinLine(String id) => isActiveTierLine(id);

/// @deprecated 使用 [isActiveTierLine]；保留供旧测试引用。
const Set<String> kPreferredBuiltinLineIds = {
  'line1',
  'line2',
  'line3',
  'line4',
  'line5',
  'line6',
};

const _prodH5Scan = 'https://kavun.bgznp.com';
const _prodScanUrl = 'https://zenty.scnjrm.com';

LineConfig _prodBuiltin({
  required String id,
  required String host,
  String? scanUrl,
}) =>
    LineConfig(
      id: id,
      name: id,
      label: host,
      host: host,
      baseUrl: 'https://$host/api',
      wsUrl: 'wss://$host/im',
      scanUrl: scanUrl ?? _prodH5Scan,
    );

/// 冷启动种子：tier 1→4 共 37 条；远程 /line/config 仍覆盖启用表。
final List<LineConfig> kBuiltinProdLines = [
  for (final seed in _kProdLineHostSeeds)
    _prodBuiltin(
      id: seed.$1,
      host: seed.$2,
      scanUrl: _prodScanUrl,
    ),
];

/// (id, host) — tier1→tier4 顺序。
const List<(String, String)> _kProdLineHostSeeds = [
  ('line1', 'jjk5.bobobo.site'),
  ('line2', 'xtwg.bobobo.site'),
  ('line3', 'okup.panjimaoxian.site'),
  ('line4', 'nimbus.dvdda.com'),
  ('line5', 'emberon.bgznp.com'),
  ('line6', 'a1sv.cqtsdx.top'),
  ('line7', 'xjhk.bobobo.site'),
  ('line8', 'ob5e.wansuxinxi.site'),
  ('line9', 'zhkh.panjimaoxian.site'),
  ('line10', 'v5rh.cqtsdx.top'),
  ('line11', 'mieb.bobobo.site'),
  ('line12', 'mp68.wansuxinxi.site'),
  ('line13', 'aki8.panjimaoxian.site'),
  ('line14', 'u42o.cqtsdx.top'),
  ('line15', 'jbzx.bobobo.site'),
  ('line16', 'jivy.wansuxinxi.site'),
  ('line17', 'kv51.panjimaoxian.site'),
  ('line18', 'jpgx.cqtsdx.top'),
  ('line19', 'rlnu.bobobo.site'),
  ('line20', 'z2ga.wansuxinxi.site'),
  ('line21', 'rqoo.panjimaoxian.site'),
  ('line22', 'klal.cqtsdx.top'),
  ('line23', 'canyon.bgznp.com'),
  ('line24', 'mint.scnjrm.com'),
  ('line25', 'anvil.bgznp.com'),
  ('line26', 'sage.scnjrm.com'),
  ('line27', 'nova.dvdda.com'),
  ('line28', 'onyx.bgznp.com'),
  ('line29', 'quartz.scnjrm.com'),
  ('line30', 'prism.dvdda.com'),
  ('line31', 'nimbus.bgznp.com'),
  ('line32', 'prism.scnjrm.com'),
  ('line33', 'cedar.dvdda.com'),
  ('line34', 'oak.scnjrm.com'),
  ('line35', 'sage.dvdda.com'),
  ('line36', 'qcz0.wansuxinxi.site'),
  // line37 原 znqw 已改为国内下载页，改用 krtx 作兜底 API
  ('line37', 'krtx.panjimaoxian.site'),
];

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
