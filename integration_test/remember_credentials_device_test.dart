import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:vortek/main.dart' as app;

/// 真机 UI：冷启动登录页应回填已记住的手机号/密码（由 smoke 预置）。
const _phone = '15222222222';
const _password = '123456';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('login page prefills remembered phone+password', (tester) async {
    app.main();
    await _reachLoginOrMain(tester);
    await _dismissPolicyIfNeeded(tester);

    if (_onMain()) {
      await _logoutIfNeeded(tester);
      await _waitUntil(
        tester,
        const Duration(seconds: 40),
        () => find.byKey(const Key('login_phone_field')).evaluate().isNotEmpty,
      );
      await _dismissPolicyIfNeeded(tester);
    }

    expect(find.byKey(const Key('login_phone_field')), findsOneWidget);
    expect(find.byKey(const Key('login_password_field')), findsOneWidget);

    // 等待 LoginPage postFrameCallback 回填
    await tester.pump(const Duration(milliseconds: 1500));
    await tester.pump(const Duration(seconds: 1));

    final phoneTf = tester.widget<TextField>(
      find.descendant(
        of: find.byKey(const Key('login_phone_field')),
        matching: find.byType(TextField),
      ),
    );
    final pwdTf = tester.widget<TextField>(
      find.descendant(
        of: find.byKey(const Key('login_password_field')),
        matching: find.byType(TextField),
      ),
    );
    expect(phoneTf.controller?.text, _phone);
    expect(pwdTf.controller?.text, _password);
  });
}

bool _onMain() =>
    find.text('消息').evaluate().isNotEmpty ||
    find.text('我的').evaluate().isNotEmpty;

Future<void> _reachLoginOrMain(WidgetTester tester) async {
  final deadline = DateTime.now().add(const Duration(seconds: 90));
  while (DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 400));
    await _dismissPolicyIfNeeded(tester);
    if (_onMain() ||
        find.byKey(const Key('login_phone_field')).evaluate().isNotEmpty) {
      return;
    }
    if (find.text('下一步').evaluate().isNotEmpty) {
      await tester.ensureVisible(find.text('下一步').first);
      await tester.tap(find.text('下一步').first, warnIfMissed: false);
      await tester.pump(const Duration(seconds: 2));
      continue;
    }
    if (find.text('进入').evaluate().isNotEmpty) {
      await tester.ensureVisible(find.text('进入').first);
      await tester.tap(find.text('进入').first, warnIfMissed: false);
      await tester.pump(const Duration(seconds: 3));
      continue;
    }
  }
}

Future<void> _waitUntil(
  WidgetTester tester,
  Duration maxWait,
  bool Function() condition,
) async {
  final deadline = DateTime.now().add(maxWait);
  while (DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 400));
    if (condition()) return;
  }
}

Future<void> _dismissPolicyIfNeeded(WidgetTester tester) async {
  final agree = find.textContaining('同意');
  if (agree.evaluate().isEmpty) return;
  await tester.tap(agree.first, warnIfMissed: false);
  await tester.pump(const Duration(seconds: 2));
}

Future<void> _logoutIfNeeded(WidgetTester tester) async {
  if (!_onMain()) return;
  final mine = find.text('我的');
  await tester.tap(mine.first, warnIfMissed: false);
  await tester.pump(const Duration(seconds: 2));

  if (find.text('设置').evaluate().isEmpty) {
    final scrollables = find.byType(Scrollable);
    if (scrollables.evaluate().isNotEmpty) {
      await tester.drag(scrollables.first, const Offset(0, -500));
      await tester.pump(const Duration(seconds: 1));
    }
  }
  if (find.text('设置').evaluate().isNotEmpty) {
    await tester.tap(find.text('设置').first, warnIfMissed: false);
    await tester.pump(const Duration(seconds: 2));
  }

  final logout = find.text('退出登录');
  if (logout.evaluate().isEmpty) return;
  await tester.tap(logout.first, warnIfMissed: false);
  await tester.pump(const Duration(seconds: 2));
  final confirm = find.text('确定');
  if (confirm.evaluate().isNotEmpty) {
    await tester.tap(confirm.first, warnIfMissed: false);
    await tester.pump(const Duration(seconds: 3));
  }
}