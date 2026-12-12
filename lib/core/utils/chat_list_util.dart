import '../../core/enums/chat_type.dart';
import '../../core/storage/app_database.dart';
import '../../core/ws/ws_event.dart';
import 'chat_search_util.dart';

/// 会话列表展示过滤。对齐 chat.vue / im-web：昵称备注 + 私聊手机号。
bool matchesChatSearch(
  Chat chat,
  String searchText, {
  String? peerPhone,
}) {
  return matchPrivateChatKeyword(
    showName: chat.showName,
    keyword: searchText,
    peerPhone: chat.type == ChatType.private ? peerPhone : null,
  );
}

List<Chat> filterChatsForDisplay(
  List<Chat> chats,
  String searchText, {
  int limit = 30,
  String? Function(Chat chat)? peerPhoneOf,
}) {
  return chats
      .where(
        (c) => matchesChatSearch(
          c,
          searchText,
          peerPhone: peerPhoneOf?.call(c),
        ),
      )
      .take(limit)
      .toList();
}

/// 消息 Tab 顶部状态条：仅离线同步时显示同步进度。
/// 已登录/本地有会话时不显示「正在初始化」（与线路 chip 探活解耦）。
String? messagesTabStatusMessage({
  required bool chatSyncLoading,
  bool isAuthenticated = false,
  // 保留参数供调用方传入，便于日志诊断；不再用于展示「正在初始化」。
  bool appInit = true,
  WsStatus? wsStatus,
  WsStatus? lineStatus,
}) {
  if (chatSyncLoading) return '正在同步最近消息…';
  return null;
}
