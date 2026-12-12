import '../../models/friend.dart';

/// 会话/好友搜索关键字匹配。对齐 im-web `chatSearch.js`：昵称/备注 + 手机号。
bool keywordMatchesText(String? text, String keyword) {
  final kw = keyword.trim();
  if (kw.isEmpty) return true;
  if (text == null || text.isEmpty) return false;
  return text.contains(kw);
}

bool keywordMatchesPhone(String? phone, String keyword) {
  final kw = keyword.trim();
  if (kw.isEmpty) return true;
  final p = (phone ?? '').trim();
  if (p.isEmpty) return false;
  if (p.contains(kw)) return true;
  final kwDigits = kw.replaceAll(RegExp(r'\D'), '');
  if (kwDigits.length < 4) return false;
  final phoneDigits = p.replaceAll(RegExp(r'\D'), '');
  return phoneDigits.contains(kwDigits);
}

bool matchFriendKeyword(Friend friend, String keyword) {
  final kw = keyword.trim();
  if (kw.isEmpty) return true;
  if (friend.deleted) return false;
  if (keywordMatchesText(friend.showNickName, kw) ||
      keywordMatchesText(friend.nickName, kw) ||
      keywordMatchesText(friend.remarkNickName, kw)) {
    return true;
  }
  return keywordMatchesPhone(friend.phone, kw);
}

/// 私聊会话是否命中关键字（展示名或对方手机号）。
bool matchPrivateChatKeyword({
  required String? showName,
  required String keyword,
  String? peerPhone,
}) {
  final kw = keyword.trim();
  if (kw.isEmpty) return true;
  if (keywordMatchesText(showName, kw)) return true;
  return keywordMatchesPhone(peerPhone, kw);
}