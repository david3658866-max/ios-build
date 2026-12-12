import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:vortek/core/enums/chat_type.dart';
import 'package:vortek/core/enums/message_status.dart';
import 'package:vortek/core/enums/message_type.dart';
import 'package:vortek/core/storage/app_database.dart';
import 'package:vortek/models/private_message.dart';

void main() {
  late AppDatabase db;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
  });

  tearDown(() async {
    await db.close();
  });

  test('listMessages beforeMessageId 按 id 取更早消息（不依赖 sendTime）', () async {
    final dao = db.messageDao;
    // 同秒三条：仅靠 sendTime 无法区分先后，必须按 id
    const t = 1700000000000;
    for (final id in [101, 102, 103]) {
      await dao.insertPrivate(
        PrivateMessage(
          id: id,
          sendId: 2,
          recvId: 1,
          content: 'm$id',
          type: MessageType.text,
          status: MessageStatus.readed,
          sendTime: t,
        ),
        selfSend: false,
      );
    }

    final older = await dao.listMessages(
      ChatType.private,
      2,
      limit: 10,
      beforeMessageId: 103,
    );
    expect(older.map((m) => m.id).toList(), [101, 102]);
  });

  test('listMessages beforeSendTime 仍可用', () async {
    final dao = db.messageDao;
    await dao.insertPrivate(
      PrivateMessage(
        id: 1,
        sendId: 2,
        recvId: 1,
        content: 'old',
        type: MessageType.text,
        status: MessageStatus.readed,
        sendTime: 100,
      ),
      selfSend: false,
    );
    await dao.insertPrivate(
      PrivateMessage(
        id: 2,
        sendId: 2,
        recvId: 1,
        content: 'new',
        type: MessageType.text,
        status: MessageStatus.readed,
        sendTime: 200,
      ),
      selfSend: false,
    );

    final older = await dao.listMessages(
      ChatType.private,
      2,
      limit: 10,
      beforeSendTime: 200,
    );
    expect(older.length, 1);
    expect(older.first.id, 1);
  });
}
