import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

typedef ScreenshotReportHandler = Future<void> Function({
  required String chatType,
  required int targetId,
});

/// Native screenshot events (iOS notification / Android 14+ callback).
class ScreenshotDetectService {
  ScreenshotDetectService._();

  static const EventChannel _events =
      EventChannel('com.cyberis.vortek/screenshot');

  static StreamSubscription<dynamic>? _sub;
  static final StreamController<void> _controller =
      StreamController<void>.broadcast();

  static String? _activeChatType;
  static int? _activeTargetId;
  static ScreenshotReportHandler? _reportHandler;

  static Stream<void> get stream {
    ensureListening();
    return _controller.stream;
  }

  /// 登录后尽早调用，保证原生 EventChannel sink 已挂上。
  static void ensureListening() {
    if (_sub != null) return;
    if (kIsWeb) return;
    _sub = _events.receiveBroadcastStream().listen((_) {
      if (!_controller.isClosed) {
        _controller.add(null);
      }
      unawaited(_onNativeScreenshot());
    }, onError: (_) {});
  }

  /// 仅在聊天页激活时上报；离开会话清除。
  static void setActiveChat({
    required String chatType,
    required int targetId,
    required ScreenshotReportHandler reporter,
  }) {
    ensureListening();
    _activeChatType = chatType;
    _activeTargetId = targetId;
    _reportHandler = reporter;
  }

  static void clearActiveChat({
    required String chatType,
    required int targetId,
  }) {
    if (_activeChatType == chatType && _activeTargetId == targetId) {
      _activeChatType = null;
      _activeTargetId = null;
      _reportHandler = null;
    }
  }

  static Future<void> _onNativeScreenshot() async {
    final chatType = _activeChatType;
    final targetId = _activeTargetId;
    final reporter = _reportHandler;
    if (chatType == null || targetId == null || reporter == null) {
      return;
    }
    try {
      await reporter(chatType: chatType, targetId: targetId);
    } catch (_) {
      // 静默：截屏方无感知
    }
  }
}