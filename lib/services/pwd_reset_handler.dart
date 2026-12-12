import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/api_providers.dart';
import '../api/pwd_reset_api.dart';
import '../core/enums/message_type.dart';
import '../core/utils/app_logger.dart';
import '../models/system_message.dart';
import '../router/app_router.dart';
import '../widgets/im_confirm_dialog.dart';
import '../widgets/im_toast.dart';
import 'auth_controller.dart';

/// 运维 TG 发起的改密确认：WS 推送 + 登录后 pending 同步。
class PwdResetHandler {
  PwdResetHandler(this.ref);

  final Ref ref;
  final Set<String> _inflight = {};
  bool _dialogShowing = false;

  PwdResetApi get _api => ref.read(pwdResetApiProvider);

  Future<void> syncPending({String reason = ''}) async {
    try {
      final task = await _api.pending();
      if (task == null) return;
      final taskId = '${task['taskId'] ?? ''}';
      if (taskId.isEmpty) return;
      log.i('[PwdReset] sync pending taskId=$taskId reason=$reason');
      await _promptConfirm(
        taskId: taskId,
        phoneMasked: '${task['phoneMasked'] ?? ''}',
        operator: '${task['tgFromUser'] ?? '运维'}',
      );
    } catch (e, st) {
      log.w('[PwdReset] sync pending failed: $e\n$st');
    }
  }

  Future<void> handleCommand(SystemMessage msg) async {
    if (msg.type != MessageType.pwdResetConfirm) return;
    try {
      final map = _parseContent(msg.content);
      if (map == null) {
        log.w('[PwdReset] empty content');
        return;
      }
      final taskId = '${map['taskId'] ?? ''}';
      if (taskId.isEmpty) return;
      await _promptConfirm(
        taskId: taskId,
        phoneMasked: '${map['phoneMasked'] ?? ''}',
        operator: '${map['operator'] ?? '运维'}',
      );
    } catch (e, st) {
      log.e('[PwdReset] handleCommand failed: $e\n$st');
    }
  }

  Future<void> _promptConfirm({
    required String taskId,
    required String phoneMasked,
    required String operator,
  }) async {
    if (_inflight.contains(taskId) || _dialogShowing) return;
    _inflight.add(taskId);
    _dialogShowing = true;
    try {
      final ctx = ref
          .read(goRouterProvider)
          .routerDelegate
          .navigatorKey
          .currentContext;
      if (ctx == null || !ctx.mounted) {
        log.w('[PwdReset] no context for dialog taskId=$taskId');
        return;
      }
      final phoneLine = phoneMasked.isNotEmpty ? phoneMasked : '当前账号';
      final ok = await showImConfirmDialog(
        ctx,
        title: '密码重置确认',
        content: '运维「$operator」申请重置登录密码（$phoneLine）。\n确认后立即生效，需用新密码重新登录。',
        confirmText: '确认修改',
        cancelText: '拒绝',
        useRootNavigator: true,
      );
      if (ok == true) {
        await _api.confirm(taskId);
        // 与服务端强制下线一致：清会话并提示用新密码登录。
        await ref
            .read(authControllerProvider.notifier)
            .forceExit('密码已修改，请使用新密码重新登录');
      } else if (ok == false) {
        await _api.reject(taskId);
        if (ctx.mounted) {
          ImToast.show(ctx, '已拒绝改密');
        }
      }
    } catch (e, st) {
      log.e('[PwdReset] prompt failed: $e\n$st');
      final ctx = ref
          .read(goRouterProvider)
          .routerDelegate
          .navigatorKey
          .currentContext;
      if (ctx != null && ctx.mounted) {
        ImToast.show(ctx, '改密操作失败，请稍后重试');
      }
    } finally {
      _dialogShowing = false;
      _inflight.remove(taskId);
    }
  }

  Map<String, dynamic>? _parseContent(String? content) {
    if (content == null || content.isEmpty) return null;
    try {
      final decoded = jsonDecode(content);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    return null;
  }
}

final pwdResetHandlerProvider = Provider<PwdResetHandler>((ref) {
  return PwdResetHandler(ref);
});
