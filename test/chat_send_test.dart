import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:vortek/core/di/app_providers.dart';
import 'package:vortek/core/line/line_config.dart';
import 'package:vortek/core/enums/chat_type.dart';
import 'package:vortek/core/enums/message_status.dart';
import 'package:vortek/core/enums/message_type.dart';
import 'package:vortek/core/storage/app_database.dart';
import 'package:vortek/models/private_message.dart';
import 'package:vortek/models/user.dart';
import 'package:vortek/stores/chat_store.dart';
import 'package:vortek/stores/user_store.dart';

void main() {
  late AppDatabase db;
  late ProviderContainer container;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(db),
        userStoreProvider.overrideWith(
          () => _FakeUserStore(const User(id: 1, userName: 'u1', nickName: '我')),
        ),
        lineProvider.overrideWith(_FixedLine.new),
      ],
    );
  });

  tearDown(() {
    container.dispose();
    db.close();
  });

  test('sendPrivateText 网络失败时保持 sending 供出站重试', () async {
    final store = container.read(chatStoreProvider);
    // 无 network → API 会失败；应保持 sending，不立刻打红感叹号
    await store.sendPrivateText(friendId: 2, content: 'hi');
    final msgs = await db.messageDao
        .watchMessages(ChatType.private, 2)
        .first;
    expect(msgs.length, 1);
    expect(msgs.first.content, 'hi');
    expect(msgs.first.status, MessageStatus.sending);
    expect(msgs.first.tmpId, isNotEmpty);
  });

  test('sendGroupText 网络失败时保持 sending', () async {
    final store = container.read(chatStoreProvider);
    await store.sendGroupText(groupId: 10, content: '群消息');
    final msgs = await db.messageDao
        .watchMessages(ChatType.group, 10)
        .first;
    expect(msgs.length, 1);
    expect(msgs.first.type, MessageType.text);
    expect(msgs.first.content, '群消息');
    expect(msgs.first.status, MessageStatus.sending);
  });

  test('超时 SENDING 才标 failed；tmpId 回写入库可纠偏', () async {
    final store = container.read(chatStoreProvider);
    final old = DateTime.now()
        .subtract(const Duration(minutes: 10))
        .millisecondsSinceEpoch;
    await db.messageDao.insertPrivate(
      PrivateMessage(
        tmpId: 'tmp-old',
        sendId: 1,
        recvId: 2,
        content: 'stale',
        type: MessageType.text,
        status: MessageStatus.sending,
        sendTime: old,
      ),
      selfSend: true,
    );
    await store.repairStaleSendingMessages();
    var msgs = await db.messageDao.listMessages(ChatType.private, 2);
    expect(msgs.single.status, MessageStatus.failed);

    await db.messageDao.insertPrivate(
      PrivateMessage(
        id: 99,
        tmpId: 'tmp-old',
        sendId: 1,
        recvId: 2,
        content: 'stale',
        type: MessageType.text,
        status: MessageStatus.pending,
        sendTime: old,
      ),
      selfSend: true,
    );
    msgs = await db.messageDao.listMessages(ChatType.private, 2);
    expect(msgs.single.status, MessageStatus.pending);
    expect(msgs.single.id, 99);
  });
}

class _FakeUserStore extends UserStore {
  _FakeUserStore(this._user);

  final User _user;

  @override
  User? build() => _user;
}

class _FixedLine extends LineNotifier {
  @override
  LineConfig build() => kDefaultLine;
}
