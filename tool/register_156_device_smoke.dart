import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:vortek/api/auth_api.dart';
import 'package:vortek/core/di/app_providers.dart';
import 'package:vortek/core/http/api_result.dart';
import 'package:vortek/core/http/dio_client.dart';
import 'package:vortek/core/storage/kv_store.dart';
import 'package:vortek/core/utils/device_info_util.dart';
import 'package:vortek/models/register_dto.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Hive.initFlutter();
  final kv = await KvStore.open();
  final c = ProviderContainer(overrides: [
    kvStoreProvider.overrideWithValue(kv),
  ]);

  print('[reg-smoke] probe lines...');
  await c.read(lineProvider.notifier).checkCurrentLineStatus(allowFallback: true);
  final line = c.read(lineProvider);
  print('[reg-smoke] current line=${line.id} host=${line.host} base=${line.baseUrl}');

  final device = await DeviceInfoUtil.load();
  final dto = RegisterDTO(
    mode: 'phone',
    phone: '15666666666',
    password: '123456',
    inviteCode: '149382',
    registerTerminal: 1,
    loginType: device.loginType,
    deviceInfo: device.deviceInfo,
    clientVersion: device.clientVersion,
  );

  final tried = <String>{};
  Object? last;
  for (var i = 0; i < 3; i++) {
    final cur = c.read(lineProvider);
    tried.add(cur.id);
    print('[reg-smoke] attempt#$i line=${cur.id} ${cur.baseUrl}/register');
    try {
      final dio = DioClient(
        kv: kv,
        getBaseUrl: () => c.read(lineProvider).baseUrl,
        onAuthFail: () {},
      );
      final api = AuthApi(dio);
      await api.register(dto);
      print('[reg-smoke] OK unexpected success');
      c.dispose();
      return;
    } catch (e, st) {
      last = e;
      final apiErr = asApiException(e);
      print('[reg-smoke] FAIL code=${apiErr.code} msg=${apiErr.message} raw=$e');
      print('[reg-smoke] stack=${st.toString().split("\n").take(8).join(" | ")}');
      if (!isNetworkApiError(apiErr)) {
        print('[reg-smoke] RESULT_BUSINESS code=${apiErr.code} msg=${apiErr.message}');
        c.dispose();
        return;
      }
      final next = await c
          .read(lineProvider.notifier)
          .failoverToNextHealthyLine(triedIds: tried);
      if (next == null) break;
      print('[reg-smoke] failover -> ${next.id}');
    }
  }
  final api = asApiException(last ?? 'none');
  print('[reg-smoke] RESULT_FINAL code=${api.code} msg=${api.message}');
  c.dispose();
}