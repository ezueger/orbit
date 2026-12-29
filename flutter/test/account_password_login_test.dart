import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/common/widgets/login.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_test/flutter_test.dart';

class _Binding extends Fake implements RustdeskImpl {
  String hidePasswordLogin = '';
  String? authenticatedProvider;
  Future<String?>? loginOptionsResponse;
  String authResult = '';

  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name.replaceAll('{', '').replaceAll('}', '');

  @override
  String mainGetBuildinOption({required String key, dynamic hint}) =>
      key == kOptionHideAccountPasswordLogin ? hidePasswordLogin : '';

  @override
  String mainGetLocalOption({required String key, dynamic hint}) =>
      key == kOptionEnableFlutterHttpOnRust ? 'Y' : '';

  @override
  Future<void> mainSetLocalOption(
      {required String key, required String value, dynamic hint}) async {}

  @override
  String getLocalFlutterOption({required String k, dynamic hint}) => '';

  @override
  bool isDisableAb({dynamic hint}) => false;

  @override
  bool isDisableAccount({dynamic hint}) => false;

  @override
  bool isDisableGroupPanel({dynamic hint}) => false;

  @override
  Future<String> mainGetApiServer({dynamic hint}) async =>
      'https://example.com';

  @override
  Future<void> mainHttpRequest(
      {required String url,
      required String method,
      String? body,
      required String header,
      dynamic hint}) async {
    expectSync(Uri.parse(url).path, '/api/login-options');
  }

  @override
  Future<String?> mainGetHttpStatus(
          {required String url, dynamic hint}) async =>
      await loginOptionsResponse ??
      jsonEncode({'body': '["oidc/azure"]', 'headers': {}, 'status_code': 200});

  @override
  Future<void> mainAccountAuth(
      {required String op, required bool rememberMe, dynamic hint}) async {
    authenticatedProvider = op;
  }

  @override
  Future<void> mainAccountAuthCancel({dynamic hint}) async {}

  @override
  Future<String> mainAccountAuthResult({dynamic hint}) async => authResult;
}

void main() {
  final binding = _Binding();

  setUpAll(() async {
    isTest = true;
    platformFFI.setBindingForTesting(binding);
    await initGlobalFFI();
  });

  Future<void> openLogin(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      navigatorKey: globalKey,
      home: const Scaffold(),
    ));
    loginDialog();
    addTearDown(gFFI.dialogManager.dismissAll);
    await tester.pumpAndSettle();
  }

  for (final option in ['', 'N']) {
    testWidgets('account password visibility with option "$option"',
        (tester) async {
      binding.hidePasswordLogin = option;
      binding.authenticatedProvider = null;
      await openLogin(tester);
      expect(find.byType(TextField), findsNWidgets(2));
      expect(find.widgetWithText(ElevatedButton, 'Login'), findsOneWidget);
      expect(find.text('or'), findsOneWidget);
      expect(find.text('Continue with Microsoft'), findsOneWidget);
      expect(binding.authenticatedProvider, isNull);
      final dialog =
          tester.widget<CustomAlertDialog>(find.byType(CustomAlertDialog));
      expect(dialog.onSubmit, isNotNull);
      await tester.tap(find.text('Continue with Microsoft'));
      await tester.pump();
      expect(binding.authenticatedProvider, 'azure');
      gFFI.dialogManager.dismissAll();
      await tester.pumpAndSettle();
    });
  }

  testWidgets('the only way to sign in starts on its own', (tester) async {
    binding.hidePasswordLogin = 'Y';
    binding.authenticatedProvider = null;
    addTearDown(() => binding.authResult = '');
    await openLogin(tester);
    expect(find.byType(TextField), findsNothing);
    expect(find.text('Continue with Microsoft'), findsNothing);
    expect(binding.authenticatedProvider, 'azure');
    final dialog =
        tester.widget<CustomAlertDialog>(find.byType(CustomAlertDialog));
    expect(dialog.onSubmit, isNull);

    // After a failure it takes a click to try again.
    binding.authenticatedProvider = null;
    binding.authResult =
        jsonEncode({'state_msg': '', 'failed_msg': 'timeout', 'url': null});
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.text('timeout'), findsOneWidget);
    expect(binding.authenticatedProvider, isNull);
    binding.authResult = '';
    await tester.tap(find.text('Continue with Microsoft'));
    await tester.pumpAndSettle();
    expect(binding.authenticatedProvider, 'azure');
    expect(find.text('Continue with Microsoft'), findsNothing);
    gFFI.dialogManager.dismissAll();
    await tester.pumpAndSettle();
  });

  late Future<bool> result;

  /// Starts [signInWithBrowser] while the server offers [options].
  Future<void> signIn(WidgetTester tester,
      {String options = '["oidc/azure"]'}) async {
    binding.hidePasswordLogin = 'Y';
    binding.authenticatedProvider = null;
    binding.authResult = '';
    binding.loginOptionsResponse = Future.value(
        jsonEncode({'body': options, 'headers': {}, 'status_code': 200}));
    addTearDown(() {
      binding.authResult = '';
      binding.loginOptionsResponse = null;
    });
    await tester.pumpWidget(MaterialApp(
        navigatorKey: globalKey,
        theme: MyTheme.lightTheme,
        home: const Scaffold()));
    result = signInWithBrowser();
    // Whoever does not wait for it yet has not missed an error.
    result.ignore();
    await tester.pump(const Duration(milliseconds: 400));
  }

  Map<String, dynamic> authState({String failed = '', dynamic body}) => {
        'state_msg': '',
        'failed_msg': failed,
        'url': 'https://example.com/sign-in',
        'url_launched': true,
        'auth_body': body,
      };

  testWidgets('the browser needs no dialog', (tester) async {
    await signIn(tester);
    expect(binding.authenticatedProvider, 'azure');
    expect(waitingForBrowser.value, true);
    binding.authResult = jsonEncode(authState());
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(CustomAlertDialog), findsNothing);

    // Nobody signs in a second time meanwhile.
    expect(await loginDialog(), isNull);
    await tester.pump();
    expect(find.byType(CustomAlertDialog), findsNothing);

    binding.authResult = jsonEncode(authState(body: {
      'type': 'access_token',
      'access_token': 'token',
      'user': {'name': 'jo'}
    }));
    await tester.pump(const Duration(seconds: 1));
    expect(await result, true);
    expect(waitingForBrowser.value, false);
    expect(gFFI.userModel.userName.value, 'jo');
    gFFI.userModel.userName.value = '';
    // The toast.
    await tester.pumpAndSettle(const Duration(seconds: 4));
  });

  testWidgets('waiting for the browser can be cancelled', (tester) async {
    await signIn(tester);
    cancelBrowserSignIn();
    await tester.pump(const Duration(milliseconds: 400));
    expect(await result, false);
    expect(waitingForBrowser.value, false);
    expect(find.byType(CustomAlertDialog), findsNothing);
  });

  testWidgets('a failure in the browser is told, silence is not',
      (tester) async {
    await signIn(tester);
    binding.authResult = jsonEncode(authState(failed: 'No.'));
    await tester.pump(const Duration(milliseconds: 400));
    await expectLater(
        result,
        throwsA(isA<RequestException>()
            .having((e) => e.cause, 'cause', 'No.')));
    expect(waitingForBrowser.value, false);

    await signIn(tester);
    binding.authResult = jsonEncode(authState(failed: 'timeout'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(await result, false);
    expect(find.byType(CustomAlertDialog), findsNothing);
  });

  testWidgets('with a choice of providers the dialog asks', (tester) async {
    await signIn(tester, options: '["oidc/azure", "oidc/github"]');
    await tester.pumpAndSettle();
    expect(find.byType(CustomAlertDialog), findsOneWidget);
    expect(find.text('Continue with GitHub'), findsOneWidget);
    expect(waitingForBrowser.value, false);
    gFFI.dialogManager.dismissAll();
    await tester.pumpAndSettle();
  });

  testWidgets('a choice of providers waits for a click', (tester) async {
    binding.hidePasswordLogin = 'Y';
    binding.authenticatedProvider = null;
    binding.loginOptionsResponse = Future.value(jsonEncode({
      'body': '["oidc/azure", "oidc/github"]',
      'headers': {},
      'status_code': 200
    }));
    addTearDown(() => binding.loginOptionsResponse = null);
    await openLogin(tester);
    expect(find.text('Continue with Microsoft'), findsOneWidget);
    expect(find.text('Continue with GitHub'), findsOneWidget);
    expect(binding.authenticatedProvider, isNull);
    gFFI.dialogManager.dismissAll();
    await tester.pumpAndSettle();
  });

  testWidgets('OIDC-only login shows loading before an empty provider response',
      (tester) async {
    binding.hidePasswordLogin = 'Y';
    final response = Completer<String?>();
    binding.loginOptionsResponse = response.future;
    addTearDown(() async {
      binding.loginOptionsResponse = null;
      gFFI.dialogManager.dismissAll();
      await tester.pumpAndSettle();
    });
    await tester.pumpWidget(MaterialApp(
      navigatorKey: globalKey,
      home: const Scaffold(),
    ));
    loginDialog();
    final unavailable = find.text('username-login-disabled-oidc-unavailable');

    // Render the first frame before the zero-delay fetch timer runs.
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(unavailable, findsNothing);

    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(unavailable, findsNothing);

    response.complete(
        jsonEncode({'body': '[]', 'headers': {}, 'status_code': 200}));
    await tester.pumpAndSettle();
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(unavailable, findsOneWidget);
    expect(find.text('Retry'), findsNothing);
  });
}
