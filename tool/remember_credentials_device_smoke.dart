import 'package:flutter/widgets.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:vortek/core/storage/kv_store.dart';

/// 真机 Keystore：记住凭证 -> 清会话 -> 冷读仍在。
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Hive.initFlutter();
  final kv = await KvStore.open();

  const phone = '15222222222';
  const password = '123456';

  print('[remember] start');
  await kv.rememberLoginCredentials(phone: phone, password: password);
  print('[remember] saved phone=${kv.loginPhone} pwdLen=${kv.savedPassword?.length}');

  await kv.clearLoginInfo();
  await kv.clearStoredPassword();
  print('[remember] cleared session (+ hive plaintext residue)');

  final kv2 = await KvStore.open();
  final phone2 = kv2.loginPhone;
  final pwd2 = kv2.savedPassword;
  print('[remember] after reopen phone=$phone2 pwd=${pwd2 == password ? "MATCH" : "MISS:$pwd2"}');

  if (phone2 == phone && pwd2 == password) {
    print('[SUITE] REMEMBER_OK');
  } else {
    print('[SUITE] REMEMBER_FAIL');
    throw StateError('remember credentials failed');
  }
}