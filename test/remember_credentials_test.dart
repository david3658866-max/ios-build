import 'package:flutter_test/flutter_test.dart';
import 'package:vortek/core/storage/secure_credential_store.dart';

void main() {
  test('remember password readable after save; clear tokens keep it', () async {
    final store = SecureCredentialStore();
    await store.saveRememberedPassword('123456');
    expect(store.rememberedPassword, '123456');

    await store.saveTokens(accessToken: 'a', refreshToken: 'r');
    expect(store.accessToken, 'a');
    await store.clear();
    expect(store.accessToken, isNull);
    expect(store.refreshToken, isNull);
    expect(store.rememberedPassword, '123456');
  });

  test('empty password clears remembered', () async {
    final store = SecureCredentialStore();
    await store.saveRememberedPassword('x');
    await store.saveRememberedPassword('');
    expect(store.rememberedPassword, isNull);
  });

  test('password not trimmed', () async {
    final store = SecureCredentialStore();
    await store.saveRememberedPassword('  ab  ');
    expect(store.rememberedPassword, '  ab  ');
  });

  test('phone and remember flag survive token clear', () async {
    final store = SecureCredentialStore();
    await store.saveRememberedPhone('13800138000');
    await store.saveRememberPasswordEnabled(true);
    await store.saveRememberedPassword('secret');
    await store.saveTokens(accessToken: 'a', refreshToken: 'r');
    await store.clear();
    expect(store.accessToken, isNull);
    expect(store.rememberedPhone, '13800138000');
    expect(store.rememberPasswordEnabled, isTrue);
    expect(store.rememberedPassword, 'secret');
  });
}
