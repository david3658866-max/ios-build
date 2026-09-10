import 'dart:async';

import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../widgets/im_confirm_dialog.dart';

/// 系统权限引导。对齐 im-uniapp `permission-ios.js` `showPermissionGuide`。
abstract final class PermissionGuideUtil {
  static const contactsPermissionName = '通讯录';
  static const contactsPermissionPurpose = '访问通讯录用于快速添加好友';
  static const contactsPermissionDeniedHint = '请在系统设置中开启通讯录权限';

  static String contactsPermissionGuideTitle(String permissionName) =>
      '需要$permissionName权限';

  static String contactsPermissionGuideBody(
    String permissionName,
    String description,
  ) =>
      '$description，请在系统设置中开启该权限。';

  /// 弹窗引导去系统设置；用户点「去设置」返回 true。
  static Future<bool> showContactsPermissionGuide(BuildContext context) async {
    final go = await showImConfirmDialog(
      context,
      title: contactsPermissionGuideTitle(contactsPermissionName),
      content: contactsPermissionGuideBody(
        contactsPermissionName,
        contactsPermissionPurpose,
      ),
      confirmText: '去设置',
    );
    if (go == true) {
      await openAppSystemSettings();
      return true;
    }
    return false;
  }

  static Future<bool> openAppSystemSettings() => openAppSettings();

  /// 打开系统设置后，等用户回到 App 再判定权限。
  ///
  /// 只把 [AppLifecycleState.paused] / [AppLifecycleState.hidden] 当成「已进入设置」。
  /// 不要把 [AppLifecycleState.inactive] 算进去：iOS 弹系统授权框/关闭自定义 Dialog
  /// 也会 inactive，误判会导致设置页还没开完就提前复检失败。
  static Future<void> waitUntilReturnedFromSettings({
    // 部分机型 openAppSettings 到真正 paused 较慢；过短会误判「没进设置」并提前复检失败。
    Duration leaveTimeout = const Duration(seconds: 10),
    Duration resumeTimeout = const Duration(minutes: 5),
  }) async {
    final binding = WidgetsBinding.instance;
    var leftToSettings = _isInSettings(binding.lifecycleState);
    final left = Completer<void>();
    final returned = Completer<void>();

    late final _SettingsLifecycleHook observer;
    observer = _SettingsLifecycleHook((state) {
      if (_isInSettings(state)) {
        leftToSettings = true;
        if (!left.isCompleted) left.complete();
      }
      if (leftToSettings &&
          state == AppLifecycleState.resumed &&
          !returned.isCompleted) {
        returned.complete();
      }
    });
    binding.addObserver(observer);

    try {
      if (!leftToSettings) {
        try {
          await left.future.timeout(leaveTimeout);
        } on TimeoutException {
          // openAppSettings 失败或未真正离开：直接用当前权限复检。
        }
      }
      if (!leftToSettings) return;
      if (binding.lifecycleState == AppLifecycleState.resumed) return;
      await returned.future.timeout(resumeTimeout);
    } on TimeoutException {
      // 超时后仍用当前权限状态判定。
    } finally {
      binding.removeObserver(observer);
    }
  }

  static bool _isInSettings(AppLifecycleState? state) {
    return state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden;
  }
}

class _SettingsLifecycleHook with WidgetsBindingObserver {
  _SettingsLifecycleHook(this.onState);

  final void Function(AppLifecycleState state) onState;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => onState(state);
}
