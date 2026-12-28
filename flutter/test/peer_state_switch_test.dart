import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/peer_state_switch.dart';
import 'package:flutter_hbb/common/widgets/peers_view.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class _Client extends Fake implements RustdeskImpl {
  final asked = <List<String>>[];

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
  bool isDisableGroupPanel({dynamic hint}) => true;
  @override
  bool mainIsOptionFixed({required String key, dynamic hint}) => false;
  @override
  String mainGetLocalOption({required String key, dynamic hint}) => '';
  @override
  String mainGetBuildinOption({required String key, dynamic hint}) => '';
  @override
  String mainGetUserDefaultOption({required String key, dynamic hint}) => '';
  @override
  String mainGetPeerOptionSync(
          {required String id, required String key, dynamic hint}) =>
      '';
  @override
  String getLocalFlutterOption({required String k, dynamic hint}) => '';
  @override
  Future<void> setLocalFlutterOption(
      {required String k, required String v, dynamic hint}) async {}
  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;
}

void main() {
  testWidgets('the lists show one side and keep asking for the other',
      (tester) async {
    isTest = true;
    final client = _Client();
    platformFFI.setBindingForTesting(client);
    await initGlobalFFI();
    await tester.pumpWidget(MaterialApp(
      theme: MyTheme.lightTheme,
      home: ChangeNotifierProvider.value(
        value: gFFI.peerTabModel,
        child: Scaffold(
          body: Column(children: [
            const PeerStateSwitch(),
            Expanded(child: RecentPeersView()),
          ]),
        ),
      ),
    ));

    Future<void> states(List<String> online, List<String> offline) async {
      await platformFFI.tryHandle({
        'name': 'callback_query_onlines',
        'onlines': online.join(','),
        'offlines': offline.join(','),
      });
      await tester.pump();
      await tester.pump();
    }

    Future<void> choose(String side) async {
      await tester.tap(find.text(side));
      await tester.pump();
      await tester.pump();
    }

    void shows(List<String> names) {
      for (final name in ['alpha', 'beta']) {
        expect(find.textContaining(name),
            names.contains(name) ? findsOneWidget : findsNothing);
      }
    }

    Future<void> load() async {
      await platformFFI.tryHandle({
        'name': LoadEvent.recent,
        'peers': jsonEncode([
          {'id': '111111111', 'hostname': 'alpha', 'platform': 'Windows'},
          {'id': '222222222', 'hostname': 'beta', 'platform': 'Windows'},
        ]),
      });
      await tester.pump();
      await tester.pump();
    }

    await load();
    // Nothing is known yet: neither a device nor a word about them.
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(client.asked.last, ['111111111', '222222222']);

    await states(['111111111'], ['222222222']);
    shows(['alpha']);
    await choose('Offline');
    shows(['beta']);
    await choose('Online');

    await states([], ['111111111', '222222222']);
    shows([]);
    expect(find.text('None of these devices is online.'), findsOneWidget);

    // Not on the screen any more, but still asked for: so it comes back.
    client.asked.clear();
    await load();
    expect(client.asked.last, ['111111111', '222222222']);
    await states(['111111111', '222222222'], []);
    shows(['alpha', 'beta']);
    await choose('Offline');
    expect(find.text('All of these devices are online.'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
