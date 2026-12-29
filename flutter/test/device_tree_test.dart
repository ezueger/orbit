import 'dart:async';
import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/device_tree.dart';
import 'package:flutter_hbb/common/widgets/my_group.dart';
import 'package:flutter_hbb/common/widgets/peer_card.dart';
import 'package:flutter_hbb/common/widgets/peer_properties.dart';
import 'package:flutter_hbb/common/widgets/peer_state_switch.dart';
import 'package:flutter_hbb/common/widgets/peers_view.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';

class _Client extends Fake implements RustdeskImpl {
  final asked = <List<String>>[];
  final options = <String, String>{};

  @override
  Future<void> queryOnlines({required List<String> ids, dynamic hint}) async =>
      asked.add(ids);
  @override
  Future<bool> mainIsUsingPublicServer({dynamic hint}) async => false;
  @override
  Future<void> mainLoadRecentPeers({dynamic hint}) async {}
  @override
  bool isOutgoingOnly({dynamic hint}) => false;
  @override
  bool isIncomingOnly({dynamic hint}) => false;
  @override
  bool isDisableAb({dynamic hint}) => true;
  @override
  bool isDisableAccount({dynamic hint}) => false;
  @override
  bool isDisableGroupPanel({dynamic hint}) => false;
  @override
  bool mainIsOptionFixed({required String key, dynamic hint}) => false;
  @override
  String mainGetLocalOption({required String key, dynamic hint}) =>
      key == kOptionEnableFlutterHttpOnRust ? 'N' : '';
  @override
  Future<void> mainSetLocalOption(
      {required String key, required String value, dynamic hint}) async {}
  @override
  String mainGetBuildinOption({required String key, dynamic hint}) => '';
  @override
  String mainGetUserDefaultOption({required String key, dynamic hint}) => '';
  @override
  String mainGetPeerOptionSync(
          {required String id, required String key, dynamic hint}) =>
      '';
  @override
  Future<String> mainGetPeerOption(
          {required String id, required String key, dynamic hint}) async =>
      '';
  @override
  String getLocalFlutterOption({required String k, dynamic hint}) =>
      options[k] ?? '';
  @override
  Future<void> setLocalFlutterOption(
          {required String k, required String v, dynamic hint}) async =>
      options[k] = v;
  @override
  Future<bool> mainGetProxyStatus({dynamic hint}) async => false;
  @override
  Future<String> mainGetApiServer({dynamic hint}) async => 'https://example';
  @override
  Future<void> mainSaveGroup({required String json, dynamic hint}) async {}
  @override
  Future<void> mainClearGroup({dynamic hint}) async {}
  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;
}

/// What the server has: two places with folders, devices and one contact.
class _Server {
  bool hasFolders = true;
  String? refusal;
  final changes = <(String, dynamic)>[];
  final peers = [
    _peer('111111111', 'Left', folder: 'f1'),
    _peer('222222222', 'right', folder: 'f1'),
    _peer('333333333', 'Laptop'),
    _peer('444444444', 'Theirs', own: false, place: 'team', folder: 'f2'),
    // Of a folder that is gone.
    _peer('555555555', 'Lost', place: 'team', folder: 'f9'),
  ];
  final contacts = [
    {'contact': 'c1', 'id': '666666666', 'name': 'Workshop', 'folder': 'f2'}
  ];

  static Map<String, dynamic> _peer(String id, String name,
          {bool own = true, String place = 'own', String folder = ''}) =>
      {
        'id': id,
        'info': {
          'name': name,
          'hostname': 'PC-$id',
          'username': 'user-$id',
          'os': 'windows'
        },
        'own': own,
        'place': place,
        'folder': folder,
      };

  Map<String, dynamic> get _document => {
        'manage_url': 'https://example/devices',
        'places': [
          {
            'place': 'own',
            'name': '',
            'folders': [
              {'folder': 'f3', 'name': 'spare', 'may_delete': true},
              {'folder': 'f1', 'name': 'Dome', 'may_delete': true},
            ],
            'contacts': []
          },
          {
            'place': 'team',
            'name': 'ACME',
            'folders': [
              {'folder': 'f2', 'name': 'Customers', 'may_delete': false}
            ],
            'contacts': contacts,
          },
        ]
      };

  http.Response answer(http.Request request) {
    final path = request.url.path;
    http.Response json(Object data) => http.Response(jsonEncode(data), 200);
    if (request.method == 'POST' && !path.endsWith('/orbit/device')) {
      changes.add((path.split('/api/orbit/').last, jsonDecode(request.body)));
      if (refusal != null) {
        return http.Response(jsonEncode({'message': refusal}), 409);
      }
    }
    if (path.endsWith('/api/peers')) {
      return json({'total': peers.length, 'data': peers});
    }
    if (path.endsWith('/api/users')) {
      return json({
        'total': 1,
        'data': [
          {'name': 'jo'}
        ]
      });
    }
    if (path.endsWith('/device-group/accessible')) {
      return json({
        'total': 1,
        'data': [
          {'name': 'A group'}
        ]
      });
    }
    if (path.contains('/orbit/device')) {
      return json({
        'name': 'Left',
        'may_change': true,
        'details': [
          {'name': 'Operating system', 'value': 'Windows 11 Pro, 11 (26100)'},
          {'name': 'Memory', 'value': '16 GB'},
          {'name': 'Last seen', 'time': 1798498800},
        ]
      });
    }
    return hasFolders ? json(_document) : http.Response('', 404);
  }
}

void main() {
  final client = _Client();
  late _Server server;

  setUpAll(() async {
    isTest = true;
    platformFFI.setBindingForTesting(client);
    await initGlobalFFI();
    gFFI.userModel.userName.value = 'jo';
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> states(WidgetTester tester, List<String> online) async {
    await platformFFI.tryHandle({
      'name': 'callback_query_onlines',
      'onlines': online.join(','),
      'offlines': client.asked.last.where((e) => !online.contains(e)).join(','),
    });
    await settle(tester);
  }

  void testTree(String description, Future<void> Function(WidgetTester) body,
          {bool hasFolders = true}) =>
      testWidgets(description, (tester) async {
        tester.view.physicalSize = const Size(1000, 700);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        server = _Server()..hasFolders = hasFolders;
        client.options.clear();
        client.asked.clear();
        peerCardUiType.value = PeerUiType.line;
        peerShowOnline.value = true;
        await http.runWithClient(() async {
          await gFFI.groupModel.reset();
          await tester.pumpWidget(MaterialApp(
            navigatorKey: globalKey,
            theme: MyTheme.lightTheme,
            home: ChangeNotifierProvider.value(
              value: gFFI.peerTabModel,
              child: const Scaffold(body: MyGroup()),
            ),
          ));
          unawaited(gFFI.groupModel.pull());
          await settle(tester);
          if (hasFolders) {
            await states(
                tester, ['111111111', '333333333', '444444444', '555555555']);
          }
          await body(tester);
          gFFI.dialogManager.dismissAll();
          await tester.pumpAndSettle(const Duration(seconds: 4));
          await tester.pumpWidget(const SizedBox());
          await tester.pump(const Duration(seconds: 1));
        }, () => MockClient((request) async => server.answer(request)));
      }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  /// The lines of the tree from top to bottom.
  List<String> lines(WidgetTester tester) {
    final texts =
        find.descendant(of: find.byType(ListView), matching: find.byType(Text));
    final all = [
      for (final element in texts.evaluate())
        (
          tester.getTopLeft(find.byWidget(element.widget)).dy,
          (element.widget as Text).data!
        )
    ]..sort((a, b) => a.$1.compareTo(b.$1));
    // Without the counters.
    return [
      for (final (_, text) in all)
        if (int.tryParse(text) == null) text
    ];
  }

  Finder line(String text) =>
      find.descendant(of: find.byType(ListView), matching: find.text(text));

  Future<void> drag(WidgetTester tester, String what, String where) async {
    final gesture = await tester.startGesture(tester.getCenter(line(what)),
        kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 50));
    await gesture.moveBy(const Offset(0, 25));
    await gesture.moveTo(tester.getCenter(line(where)));
    await tester.pump();
    await gesture.up();
    await settle(tester);
  }

  testTree('devices are in their folders, what is offline only on demand',
      (tester) async {
    expect(lines(tester), [
      'My devices', 'Dome', 'Left', 'spare', 'Laptop', //
      'Team ACME', 'Customers', 'Theirs', 'Lost',
    ]);
    expect(client.asked.last, hasLength(6));

    await tester.tap(find.text('All'));
    await settle(tester);
    expect(lines(tester), [
      'My devices', 'Dome', 'Left', 'right', 'spare', 'Laptop', //
      'Team ACME', 'Customers', 'Theirs', 'Workshop', 'Lost',
    ]);
    final grey = Theme.of(tester.element(find.byType(MyGroup))).disabledColor;
    Color? color(String name) =>
        tester.widget<Text>(find.text(name)).style?.color;
    expect(color('right'), grey);
    expect(color('Left'), isNot(grey));

    // Closed folders stay closed.
    await tester.tap(find.text('Dome'));
    await settle(tester);
    expect(find.text('Left'), findsNothing);
    expect(jsonDecode(client.options[kOptionDeviceTreeCollapsed]!), ['f1']);

    // Another view is the list as it was.
    peerCardUiType.value = PeerUiType.tile;
    await settle(tester);
    expect(find.byType(DeviceTree), findsNothing);
    expect(find.text('A group'), findsOneWidget);
  });

  testTree('the last sessions come first, under the names of the account',
      (tester) async {
    await platformFFI.tryHandle({
      'name': 'load_recent_peers',
      'peers': jsonEncode([
        {'id': '888888888', 'hostname': 'Elsewhere'},
        {'id': '333333333', 'hostname': 'PC-333333333'},
      ]),
    });
    await settle(tester);
    await tester.tap(find.text('All'));
    await settle(tester);
    expect(lines(tester).take(4),
        ['Recent sessions', 'Elsewhere', 'Laptop', 'My devices']);
    expect(client.asked.last, contains('888888888'));

    // Both of them know about the state.
    await states(tester, ['333333333']);
    await tester.tap(find.text('Online'));
    await settle(tester);
    expect(lines(tester), [
      'Recent sessions',
      'Laptop',
      'My devices',
      'Dome',
      'spare',
      'Laptop',
      'Team ACME',
      'Customers'
    ]);

    await platformFFI.tryHandle({'name': 'load_recent_peers', 'peers': '[]'});
    await settle(tester);
    expect(find.text('Recent sessions'), findsNothing);
  });

  testTree('the search finds devices and folders, offline ones too',
      (tester) async {
    Future<void> search(String text) async {
      await tester.enterText(find.byType(TextField), text);
      await settle(tester);
    }

    // It does not ask for a side.
    await search('RIGHT');
    expect(find.text('All'), findsNothing);
    expect(lines(tester), ['My devices', 'Dome', 'right']);
    await search('666 666');
    expect(lines(tester), ['Team ACME', 'Customers', 'Workshop']);
    await search('dom');
    expect(lines(tester), ['My devices', 'Dome', 'Left', 'right']);
    await search('nothing like it');
    expect(lines(tester), ['Empty']);
    await tester.tap(find.byIcon(Icons.close));
    await settle(tester);
    expect(find.text('Laptop'), findsOneWidget);
  });

  testTree('a device is moved by dragging', (tester) async {
    await drag(tester, 'Laptop', 'spare');
    expect(server.changes.single.$1, 'device/change');
    expect(server.changes.single.$2, {'id': '333333333', 'folder': 'f3'});

    // Into the team means sharing, so it asks first.
    server.changes.clear();
    await drag(tester, 'Left', 'Customers');
    expect(server.changes, isEmpty);
    expect(find.text('Share with team'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(server.changes, isEmpty);

    await drag(tester, 'Left', 'Customers');
    await tester.tap(find.text('OK'));
    await settle(tester);
    expect(server.changes.single.$2,
        {'id': '111111111', 'share_with_team': true, 'folder': 'f2'});

    // Only its owner takes a device out of the team, within the team everybody moves it.
    server.changes.clear();
    await drag(tester, 'Theirs', 'spare');
    expect(server.changes, isEmpty);
    expect(find.text('Stop sharing with team'), findsNothing);
    await drag(tester, 'Theirs', 'Team ACME');
    expect(server.changes.single.$2, {'id': '444444444', 'folder': ''});
  });

  testTree('a refusal is shown and the list is asked for again',
      (tester) async {
    server.refusal = 'The folder is gone.';
    await drag(tester, 'Laptop', 'spare');
    expect(find.text('The folder is gone.'), findsOneWidget);
    expect(lines(tester).indexOf('Laptop'), lines(tester).indexOf('spare') + 1);
  });

  testTree('folders and contacts have a menu', (tester) async {
    Future<void> menu(String of, String entry) async {
      await tester.tap(find.text(of), buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text(entry).last);
      await tester.pumpAndSettle();
    }

    await menu('My devices', 'Create Folder');
    await tester.enterText(find.byType(TextField).last, ' Lab ');
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(server.changes.single.$1, 'folder/save');
    expect(server.changes.single.$2, {'place': 'own', 'name': 'Lab'});

    server.changes.clear();
    await menu('Customers', 'Add contact');
    await tester.enterText(find.byType(TextField).at(1), '777777777');
    await tester.enterText(find.byType(TextField).last, 'New one');
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(server.changes.single.$1, 'contact/save');
    expect(server.changes.single.$2, {
      'place': 'team',
      'folder': 'f2',
      'id': '777777777',
      'name': 'New one'
    });

    // The server says who may delete a folder.
    await tester.tap(find.text('Customers'), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(find.text('Rename'), findsOneWidget);
    expect(find.text('Delete'), findsNothing);
    await tester.tapAt(const Offset(900, 600));
    await tester.pumpAndSettle();

    server.changes.clear();
    await menu('spare', 'Delete');
    expect(server.changes, isEmpty);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(server.changes.single.$2, {'folder': 'f3'});
  });

  testTree('the selected device is shown with its page on the server',
      (tester) async {
    await tester.tap(line('Theirs'));
    await settle(tester);
    expect(find.text('444 444 444'), findsOneWidget);
    await tester.tap(line('Laptop'));
    await settle(tester);
    expect(find.byType(PeerDetails), findsOneWidget);
    expect(find.text('444 444 444'), findsNothing);
    expect(find.text('333 333 333'), findsOneWidget);
    expect(find.text('Connect'), findsOneWidget);
    expect(find.text('Manage online'), findsOneWidget);
  });

  testTree('the selected device shows only what matters, the dialog the rest',
      (tester) async {
    Finder shown(String text) => find.descendant(
        of: find.byType(PeerDetails), matching: find.text(text));
    await tester.tap(line('Left'));
    await settle(tester);
    expect(shown('111 111 111'), findsOneWidget);
    // Where it is, what the computer is called and who uses it.
    expect(shown('Dome'), findsOneWidget);
    expect(shown('PC-111111111'), findsOneWidget);
    expect(shown('user-111111111'), findsOneWidget);
    for (final text in ['Memory', '16 GB', 'Last seen', 'Operating system']) {
      expect(shown(text), findsNothing, reason: text);
    }

    await tester.tap(shown('Properties'));
    await tester.pumpAndSettle();
    expect(find.text('Windows 11 Pro, 11 (26100)'), findsOneWidget);
    expect(find.text('16 GB'), findsOneWidget);
  });

  test('the slim list is the start until another view is chosen', () {
    PeerUiType start(String stored,
            {bool chosen = false, bool desktop = true}) =>
        startingPeerUiType(stored, chosen: chosen, desktop: desktop);
    expect(start(''), PeerUiType.line);
    // Chosen before there was the slim list.
    expect(start('1'), PeerUiType.line);
    expect(start('1', chosen: true), PeerUiType.tile);
    expect(start('3', chosen: true), PeerUiType.line);
    expect(start('9', chosen: true), PeerUiType.list);
    expect(start('', desktop: false), PeerUiType.grid);
    expect(start('2', desktop: false), PeerUiType.list);
  });

  testTree('a server without folders leaves the list as it was',
      (tester) async {
    expect(find.byType(DeviceTree), findsNothing);
    expect(find.text('A group'), findsOneWidget);
    expect(find.byType(MyGroupPeerView), findsOneWidget);
  }, hasFolders: false);

  testWidgets('only an address with https is opened', (tester) async {
    for (final (url, shown) in [
      ('https://example/devices', true),
      ('http://example/devices', false),
      ('file:///c:/x', false),
      ('', false),
    ]) {
      await tester
          .pumpWidget(MaterialApp(home: Scaffold(body: ManageOnlineLink(url))));
      expect(find.text('Manage online'), shown ? findsOneWidget : findsNothing,
          reason: url);
    }
  });
}
