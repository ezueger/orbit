import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/widgets/account_button.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_test/flutter_test.dart';

class _Client extends Fake implements RustdeskImpl {
  final options = <String, String>{};

  @override
  bool isDisableAb({dynamic hint}) => true;
  @override
  bool isDisableGroupPanel({dynamic hint}) => true;
  @override
  bool mainIsOptionFixed({required String key, dynamic hint}) => false;
  @override
  String getLocalFlutterOption({required String k, dynamic hint}) => '';
  @override
  Future<void> setLocalFlutterOption(
      {required String k, required String v, dynamic hint}) async {}
  @override
  Future<String> mainGetCommon({required String key, dynamic hint}) async =>
      'true';
  @override
  String mainGetLocalOption({required String key, dynamic hint}) =>
      options[key] ?? '';
  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;
}

void main() {
  test('plan and profile come from the server and are kept', () {
    final user = UserPayload.fromJson({
      'name': 'jo@example.com',
      'plan': 'Team',
      'profile_url': 'https://example.com/profile'
    });
    expect(UserPayload.fromJson(user.toJson()).plan, 'Team');
    expect(UserPayload.fromJson(user.toJson()).profileUrl,
        'https://example.com/profile');
    expect(UserPayload.fromJson({'name': 'jo', 'plan': null}).plan, '');
  });

  testWidgets('the menu shows the account, its plan and what one can do',
      (tester) async {
    isTest = true;
    final client = _Client();
    platformFFI.setBindingForTesting(client);
    await initGlobalFFI();
    final user = gFFI.userModel;

    Future<void> open() async {
      await tester.pumpWidget(MaterialApp(
        key: UniqueKey(),
        theme: MyTheme.lightTheme,
        home: const Scaffold(
          body: Align(alignment: Alignment.topRight, child: AccountButton()),
        ),
      ));
      await tester.tap(find.byType(AccountButton));
      await tester.pumpAndSettle();
    }

    user.userName.value = 'jo@example.com';
    user.displayName.value = 'Jo Doe';
    user.plan.value = 'Team';
    user.profileUrl.value = 'https://example.com/profile';
    await open();
    for (final text in [
      'Jo Doe',
      'jo@example.com',
      'Plan: Team',
      'Profile',
      'Logout'
    ]) {
      expect(find.text(text), findsOneWidget, reason: text);
    }

    // Nothing to open or to show from a server that does not know it.
    user.displayName.value = '';
    user.plan.value = '';
    user.profileUrl.value = 'http://example.com/profile';
    await open();
    expect(find.text('jo@example.com'), findsOneWidget);
    expect(find.textContaining('Plan'), findsNothing);
    expect(find.text('Profile'), findsNothing);
    expect(find.text('Logout'), findsOneWidget);

    // Signed in for one step only, that is not a sign-in to show.
    client.options[kOptionTemporarySignIn] = 'Y';
    await tester.pumpWidget(MaterialApp(
      key: UniqueKey(),
      theme: MyTheme.lightTheme,
      home: const Scaffold(body: AccountButton()),
    ));
    expect(find.byIcon(Icons.person_outline), findsOneWidget);
    expect(find.byIcon(Icons.person_rounded), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
