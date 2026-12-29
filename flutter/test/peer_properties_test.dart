import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/peer_properties.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _Binding extends Fake implements RustdeskImpl {
  final options = <String, String>{};

  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;
  @override
  String mainGetLocalOption({required String key, dynamic hint}) =>
      key == kOptionEnableFlutterHttpOnRust ? 'N' : '';
  @override
  String getLocalFlutterOption({required String k, dynamic hint}) => '';
  @override
  bool isDisableAb({dynamic hint}) => true;
  @override
  bool isDisableAccount({dynamic hint}) => false;
  @override
  bool isDisableGroupPanel({dynamic hint}) => true;
  @override
  bool isOutgoingOnly({dynamic hint}) => false;
  @override
  bool isIncomingOnly({dynamic hint}) => false;
  @override
  Future<bool> mainGetProxyStatus({dynamic hint}) async => false;
  @override
  Future<String> mainGetApiServer({dynamic hint}) async => 'https://example';
  @override
  Future<bool> mainPeerExists({required String id, dynamic hint}) async => true;
  @override
  Future<void> mainSetPeerOption(
          {required String id,
          required String key,
          required String value,
          dynamic hint}) async =>
      options[key] = value;
  @override
  Future<void> mainSetPeerAlias(
          {required String id, required String alias, dynamic hint}) async =>
      options['alias'] = alias;
}

Map<String, dynamic> _device(
        {String name = 'Left', bool mine = true, bool shared = true}) =>
    {
      'name': name,
      'may_change': mine,
      'team': 'ACME',
      'shared_with_team': shared,
      'details': [
        {'name': 'Operating system', 'value': 'Windows 11 Pro'},
        {'name': 'Permanent password', 'value': false},
        {'name': 'Last seen', 'time': 1798495200},
      ],
    };

void main() {
  final binding = _Binding();
  final asked = <(String, dynamic)>[];
  var changed = 0;

  setUpAll(() async {
    isTest = true;
    platformFFI.setBindingForTesting(binding);
    await initGlobalFFI();
  });

  /// Opens the dialog of a device while the server answers with [answer], then runs [body].
  void testDialog(
          String description,
          http.Response Function(String path) answer,
          Future<void> Function(WidgetTester) body) =>
      testWidgets(description, (tester) async {
        asked.clear();
        binding.options.clear();
        changed = 0;
        gFFI.userModel.userName.value = 'jo';
        await http.runWithClient(() async {
          await tester.pumpWidget(MaterialApp(
              navigatorKey: globalKey,
              theme: MyTheme.lightTheme,
              home: const Scaffold()));
          peerPropertiesDialog(
              Peer.fromJson({
                'id': '123456789',
                'hostname': 'MEDIA-1',
                'platform': 'Windows',
                'alias': 'A name that is far too long for a card',
              }),
              onChanged: () => changed++);
          await tester.pumpAndSettle();
          await body(tester);
          gFFI.dialogManager.dismissAll();
          await tester.pumpAndSettle(const Duration(seconds: 4));
        },
            () => MockClient((request) async {
                  final path = request.url.path.split('/api/orbit/').last;
                  asked.add((path, jsonDecode(request.body)));
                  return answer(path);
                }));
      });

  testDialog('it shows what is known about a device and copies its id',
      (_) => http.Response(jsonEncode(_device(mine: false)), 200),
      (tester) async {
    expect(asked.single.$1, 'device');
    expect(asked.single.$2, {'id': '123456789'});
    for (final text in [
      'A name that is far too long for a card',
      '123456789',
      'Offline',
      'MEDIA-1',
      'Windows 11 Pro',
      'No',
      'ACME',
    ]) {
      expect(find.text(text), findsOneWidget, reason: text);
    }
    expect(find.textContaining('2026'), findsOneWidget);
    expect(find.text('Platform'), findsNothing);
    // Somebody else's: nothing to change.
    expect(find.text('Save'), findsNothing);
    expect(find.byType(TextFormField), findsNothing);
    expect(find.byType(CheckboxListTile), findsNothing);

    String? copied;
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = call.arguments['text'];
      return null;
    });
    expect(find.byIcon(Icons.copy), findsOneWidget);
    await tester.tap(find.descendant(
        of: find
            .ancestor(of: find.text('123456789'), matching: find.byType(Row))
            .first,
        matching: find.byIcon(Icons.copy)));
    expect(copied, '123456789');
  });

  testDialog(
      'the owner changes name and sharing',
      (path) => http.Response(
          jsonEncode(path == 'device'
              ? _device()
              : _device(name: 'Right', shared: false)),
          200), (tester) async {
    bool canSave() =>
        tester
            .widget<ElevatedButton>(find.widgetWithText(ElevatedButton, 'Save'))
            .onPressed !=
        null;
    // Not the name this client has for the device.
    expect(find.widgetWithText(TextFormField, 'Left'), findsOneWidget);
    await tester.enterText(find.byType(TextFormField), ' ');
    await tester.pump();
    expect(canSave(), false);
    await tester.enterText(find.byType(TextFormField), ' Right');
    await tester.tap(find.byType(CheckboxListTile));
    await tester.pump();
    expect(canSave(), true);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(asked.last.$1, 'device/change');
    expect(asked.last.$2,
        {'id': '123456789', 'name': 'Right', 'share_with_team': false});
    expect(binding.options, {'pairing-name': 'Right', 'alias': 'Right'});
    expect(changed, 1);
    expect(find.text('Properties'), findsNothing);
  });

  testDialog(
      'a refusal is shown and nothing is lost',
      (path) => path == 'device'
          ? http.Response(jsonEncode(_device()), 200)
          : http.Response(jsonEncode({'message': 'Not now.'}), 422),
      (tester) async {
    await tester.tap(find.byType(CheckboxListTile));
    await tester.pump();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(asked.last.$2, {'id': '123456789', 'share_with_team': false});
    expect(find.text('Not now.'), findsOneWidget);
    expect(changed, 0);
    expect(binding.options, isEmpty);
  });

  testDialog('a device the server does not know shows what the list has',
      (_) => http.Response(jsonEncode({'message': 'No access.'}), 403),
      (tester) async {
    expect(find.text('MEDIA-1'), findsOneWidget);
    expect(find.text('Windows'), findsOneWidget);
    expect(find.text('No access.'), findsNothing);
    expect(find.text('Save'), findsNothing);
  });
}
