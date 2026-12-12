import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:im_device_id/im_device_id.dart';
import 'package:sensors_plus/sensors_plus.dart';

import '../utils/app_logger.dart';

/// Login-time env snapshot: VPN, network, carrier, sensor summary.
class DeviceEnvSnapshot {
  const DeviceEnvSnapshot({
    this.networkType,
    this.vpnActive,
    this.simState,
    this.mccMnc,
    this.carrierCode,
    this.carrierName,
    this.sensorAvailable,
    this.sensorLevel,
    this.accVariance,
    this.gyroVariance,
    this.sensorZeroRatio,
    this.sensorSampleScene,
  });

  final String? networkType;
  final bool? vpnActive;
  final String? simState;
  final String? mccMnc;
  final String? carrierCode;
  final String? carrierName;
  final bool? sensorAvailable;
  final String? sensorLevel;
  final double? accVariance;
  final double? gyroVariance;
  final double? sensorZeroRatio;
  final String? sensorSampleScene;
}

abstract final class DeviceEnvSnapshotUtil {
  static const _channel = MethodChannel(kImDeviceInfoChannel);
  static const _sampleMs = 1500;
  static const _nearZero = 0.02;

  static Future<DeviceEnvSnapshot> capture({String scene = 'login'}) async {
    if (kIsWeb) {
      return const DeviceEnvSnapshot(
        networkType: 'unknown',
        vpnActive: null,
        sensorLevel: 'not_sampled',
        sensorSampleScene: 'login',
      );
    }
    try {
      final network = await _readNetworkEnv();
      final sim = await _readSimInfo();
      final sensor = await _sampleSensors();
      final mccMnc = (sim['mccMnc'] as String?)?.trim();
      final mapped = mapCarrier(mccMnc, sim['carrierName'] as String?);
      return DeviceEnvSnapshot(
        networkType: network['networkType'] as String? ?? 'unknown',
        vpnActive: network['vpnActive'] as bool?,
        simState: sim['simState'] as String?,
        mccMnc: mccMnc,
        carrierCode: mapped.code,
        carrierName: mapped.name,
        sensorAvailable: sensor.available,
        sensorLevel: sensor.level,
        accVariance: sensor.accVariance,
        gyroVariance: sensor.gyroVariance,
        sensorZeroRatio: sensor.zeroRatio,
        sensorSampleScene: scene,
      );
    } catch (e) {
      log.w('[DeviceEnv] capture failed: $e');
      return DeviceEnvSnapshot(
        networkType: 'unknown',
        vpnActive: null,
        sensorLevel: 'not_sampled',
        sensorSampleScene: scene,
      );
    }
  }

  static Future<Map<String, dynamic>> _readNetworkEnv() async {
    Map<String, dynamic> native = {};
    try {
      final raw = await _channel.invokeMethod<dynamic>('readNetworkEnv');
      if (raw is Map) {
        native = Map<String, dynamic>.from(raw);
      }
    } catch (e) {
      log.w('[DeviceEnv] readNetworkEnv native failed: $e');
    }

    String? networkType = (native['networkType'] as String?)?.trim();
    bool? vpnActive = native['vpnActive'] is bool ? native['vpnActive'] as bool : null;

    try {
      final values = await Connectivity().checkConnectivity();
      if (networkType == null || networkType.isEmpty || networkType == 'unknown') {
        if (values.contains(ConnectivityResult.wifi)) {
          networkType = 'wifi';
        } else if (values.contains(ConnectivityResult.mobile)) {
          networkType = 'mobile';
        } else if (values.contains(ConnectivityResult.ethernet)) {
          networkType = 'ethernet';
        } else if (values.isEmpty ||
            values.every((e) => e == ConnectivityResult.none)) {
          networkType = 'none';
        } else {
          networkType = 'unknown';
        }
      }
      if (vpnActive == null && values.contains(ConnectivityResult.vpn)) {
        vpnActive = true;
      } else if (vpnActive == null) {
        vpnActive = false;
      }
    } catch (e) {
      log.w('[DeviceEnv] connectivity fallback failed: $e');
      networkType ??= 'unknown';
    }

    return {
      'networkType': networkType ?? 'unknown',
      'vpnActive': vpnActive,
    };
  }

  static Future<Map<String, dynamic>> _readSimInfo() async {
    try {
      final raw = await _channel.invokeMethod<dynamic>('readSimInfo');
      if (raw is Map) {
        return Map<String, dynamic>.from(raw);
      }
    } catch (e) {
      log.w('[DeviceEnv] readSimInfo failed: $e');
    }
    return {};
  }

  static Future<
      ({
        bool? available,
        String level,
        double? accVariance,
        double? gyroVariance,
        double? zeroRatio
      })> _sampleSensors() async {
    final accSamples = <List<double>>[];
    final gyroSamples = <List<double>>[];
    StreamSubscription<AccelerometerEvent>? accSub;
    StreamSubscription<GyroscopeEvent>? gyroSub;
    try {
      accSub = accelerometerEventStream().listen((e) {
        accSamples.add([e.x, e.y, e.z]);
      });
      gyroSub = gyroscopeEventStream().listen((e) {
        gyroSamples.add([e.x, e.y, e.z]);
      });
      await Future<void>.delayed(const Duration(milliseconds: _sampleMs));
    } catch (e) {
      log.w('[DeviceEnv] sensor sample failed: $e');
      return (
        available: false,
        level: 'missing',
        accVariance: null,
        gyroVariance: null,
        zeroRatio: null
      );
    } finally {
      await accSub?.cancel();
      await gyroSub?.cancel();
    }

    if (accSamples.isEmpty && gyroSamples.isEmpty) {
      return (
        available: false,
        level: 'missing',
        accVariance: null,
        gyroVariance: null,
        zeroRatio: null
      );
    }

    final accVar = _magnitudeVariance(accSamples);
    final gyroVar = _magnitudeVariance(gyroSamples);
    final zeroRatio = _zeroRatio(accSamples, gyroSamples);
    final level = _resolveSensorLevel(
      available: true,
      accVar: accVar,
      gyroVar: gyroVar,
      zeroRatio: zeroRatio,
    );
    return (
      available: true,
      level: level,
      accVariance: accVar,
      gyroVariance: gyroVar,
      zeroRatio: zeroRatio,
    );
  }

  static String _resolveSensorLevel({
    required bool available,
    required double? accVar,
    required double? gyroVar,
    required double? zeroRatio,
  }) {
    if (!available) return 'missing';
    final zr = zeroRatio ?? 0;
    final av = accVar ?? 0;
    final gv = gyroVar ?? 0;
    if (zr >= 0.92 && av < 1e-6 && gv < 1e-6) {
      return 'zero';
    }
    if (av < 0.0008 && gv < 0.0003) {
      return 'too_still';
    }
    return 'normal';
  }

  static double? _magnitudeVariance(List<List<double>> samples) {
    if (samples.length < 3) return null;
    final mags = samples
        .map((s) => math.sqrt(s[0] * s[0] + s[1] * s[1] + s[2] * s[2]))
        .toList();
    final mean = mags.reduce((a, b) => a + b) / mags.length;
    var sum = 0.0;
    for (final m in mags) {
      final d = m - mean;
      sum += d * d;
    }
    return sum / mags.length;
  }

  static double? _zeroRatio(List<List<double>> acc, List<List<double>> gyro) {
    final all = <List<double>>[...acc, ...gyro];
    if (all.isEmpty) return null;
    var near = 0;
    for (final s in all) {
      final mag = math.sqrt(s[0] * s[0] + s[1] * s[1] + s[2] * s[2]);
      if (mag < _nearZero) near++;
    }
    return near / all.length;
  }

  static ({String code, String name}) mapCarrier(String? mccMnc, String? rawName) {
    final code = (mccMnc ?? '').trim();
    if (code.startsWith('46000') ||
        code.startsWith('46002') ||
        code.startsWith('46004') ||
        code.startsWith('46007') ||
        code.startsWith('46008') ||
        code.startsWith('46013')) {
      return (code: 'cmcc', name: '中国移动');
    }
    if (code.startsWith('46001') ||
        code.startsWith('46006') ||
        code.startsWith('46009') ||
        code.startsWith('46010')) {
      return (code: 'cucc', name: '中国联通');
    }
    if (code.startsWith('46003') ||
        code.startsWith('46005') ||
        code.startsWith('46011') ||
        code.startsWith('46012')) {
      return (code: 'ctcc', name: '中国电信');
    }
    if (code.startsWith('46015')) {
      return (code: 'cbn', name: '中国广电');
    }
    if (code.startsWith('460') && code.length >= 5) {
      return (code: 'other', name: '其他运营商');
    }
    final name = (rawName ?? '').trim();
    if (name.contains('移动') || name.toLowerCase().contains('cmcc')) {
      return (code: 'cmcc', name: '中国移动');
    }
    if (name.contains('联通') || name.toLowerCase().contains('unicom')) {
      return (code: 'cucc', name: '中国联通');
    }
    if (name.contains('电信') || name.toLowerCase().contains('telecom')) {
      return (code: 'ctcc', name: '中国电信');
    }
    if (name.isNotEmpty) {
      return (code: 'other', name: name);
    }
    return (code: 'unknown', name: Platform.isIOS ? '系统未提供' : '未知');
  }
}
