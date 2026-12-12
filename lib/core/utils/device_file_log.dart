import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../config/env.dart';

/// 真机调试文件日志。adb 掉线时仍可 `tool/pull_device_logs.ps1` 拉取分析。
///
/// 正式包也会写精简诊断文件 `vortek_diag.log`（登录阶段 / 线路），便于卡死排查。
abstract final class DeviceFileLog {
  static const _fileName = 'vortek_debug.log';
  static const _diagFileName = 'vortek_diag.log';
  static const _maxBytes = 2 * 1024 * 1024;
  static const _diagMaxBytes = 512 * 1024;

  static File? _file;
  static File? _diagFile;
  static bool _ready = false;
  static bool _diagReady = false;

  static Future<void> init() async {
    if (kIsWeb) return;
    await _initDiag();
    if (!Env.isDebug) return;
    try {
      final dir = await getApplicationDocumentsDirectory();
      _file = File('${dir.path}/$_fileName');
      if (await _file!.exists() && await _file!.length() > _maxBytes) {
        final backup = File('${dir.path}/vortek_debug.old.log');
        if (await backup.exists()) await backup.delete();
        await _file!.rename(backup.path);
        _file = File('${dir.path}/$_fileName');
      }
      if (!await _file!.exists()) {
        await _file!.writeAsString('');
      }
      _ready = true;
      await append('=== Vortek log session ${DateTime.now().toIso8601String()} ===');
    } catch (e) {
      debugPrint('[DeviceFileLog] init failed: $e');
    }
  }

  static Future<void> _initDiag() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      _diagFile = File('${dir.path}/$_diagFileName');
      if (await _diagFile!.exists() &&
          await _diagFile!.length() > _diagMaxBytes) {
        final backup = File('${dir.path}/vortek_diag.old.log');
        if (await backup.exists()) await backup.delete();
        await _diagFile!.rename(backup.path);
        _diagFile = File('${dir.path}/$_diagFileName');
      }
      if (!await _diagFile!.exists()) {
        await _diagFile!.writeAsString('');
      }
      _diagReady = true;
      await appendDiag(
        '=== Vortek diag session ${DateTime.now().toIso8601String()} ===',
      );
    } catch (e) {
      debugPrint('[DeviceFileLog] diag init failed: $e');
    }
  }

  static Future<void> append(String line) async {
    if (!_ready || _file == null) return;
    try {
      final ts = DateTime.now().toIso8601String();
      await _file!.writeAsString('$ts $line\n', mode: FileMode.append, flush: true);
    } catch (_) {}
  }

  /// 正式包也写：登录阶段 / 线路卡死排查；不含密码与完整设备指纹。
  static Future<void> appendDiag(String line) async {
    if (!_diagReady || _diagFile == null) {
      await _initDiag();
    }
    if (!_diagReady || _diagFile == null) return;
    try {
      final ts = DateTime.now().toIso8601String();
      await _diagFile!
          .writeAsString('$ts $line\n', mode: FileMode.append, flush: true);
    } catch (_) {}
  }

  /// 供 adb pull 脚本读取的路径提示（Android debug 包）。
  static String get androidRelativePath => 'app_flutter/$_fileName';

  static String get androidDiagRelativePath => 'app_flutter/$_diagFileName';
}
