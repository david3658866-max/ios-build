import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:vortek/core/di/app_providers.dart';
import 'package:vortek/core/http/dio_client.dart';
import 'package:vortek/core/storage/kv_store.dart';

Future<Map<String, dynamic>> postJson(
  Dio dio,
  String path,
  Map<String, dynamic> data, {
  String? token,
}) async {
  final res = await dio.post<Map<String, dynamic>>(
    path,
    data: data,
    options: Options(
      headers: token == null
          ? null
          : {'accessToken': Uri.encodeComponent(token)},
      validateStatus: (_) => true,
    ),
  );
  return Map<String, dynamic>.from(res.data ?? {});
}

Future<void> tryCreate({
  required Dio dio,
  required String label,
  required String user,
  required String password,
}) async {
  final phone =
      '18888${DateTime.now().millisecondsSinceEpoch.toString().substring(7)}';
  print('[invite] try $label user=$user phone=$phone base=${dio.options.baseUrl}');
  final login = await postJson(dio, '/login', {
    'userName': user,
    'password': password,
    'terminal': 0,
    'deviceInfo': 'Web|Chrome|Win',
    'deviceId': 'dev_create_invite_test',
    'clientVersion': '1.0.0',
    'loginType': 'web',
  });
  print('[invite] login@$label => ${login['code']} ${login['message']}');
  if (login['code'] != 200) return;
  final token = (login['data'] as Map)['accessToken'] as String;
  final create = await postJson(
    dio,
    '/invite-code',
    {
      'customerPhone': phone,
      'customerNickHint': '真机注册测试',
      'includeCreator': true,
      'remark': 'agent-flutter-reg-test',
    },
    token: token,
  );
  print('[invite] create@$label => ${create['code']} ${create['message']}');
  if (create['code'] == 200) {
    final data = Map<String, dynamic>.from(create['data'] as Map);
    print(
      '[SUITE] INVITE_OK code=${data['code']} phone=$phone line=$label',
    );
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Hive.initFlutter();
  final kv = await KvStore.open();
  final container = ProviderContainer(overrides: [
    kvStoreProvider.overrideWithValue(kv),
  ]);

  await container
      .read(lineProvider.notifier)
      .checkCurrentLineStatus(allowFallback: true);
  final line = container.read(lineProvider);
  print('[invite] current line=${line.id} ${line.baseUrl}');

  final bases = <String>{
    line.baseUrl,
    'https://kivola.de010.com/api',
    'https://jjk5.bobobo.site/api',
  };

  final accounts = <(String, String, String)>[
    ('152', '15222222222', '123456'),
    ('134', '13444444444', '123456'),
    ('cs', '17010300001', '888999'),
  ];

  try {
    for (final base in bases) {
      final dio = Dio(
        BaseOptions(
          baseUrl: base,
          connectTimeout: const Duration(seconds: 12),
          receiveTimeout: const Duration(seconds: 20),
        ),
      );
      for (final a in accounts) {
        try {
          await tryCreate(dio: dio, label: '$base/${a.$1}', user: a.$2, password: a.$3);
        } catch (e) {
          print('[invite] err@$base/${a.$1}: $e');
        }
      }
    }
    print('[SUITE] INVITE_DONE');
  } finally {
    container.dispose();
  }
}