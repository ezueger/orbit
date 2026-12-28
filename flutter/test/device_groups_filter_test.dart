import 'dart:convert';

import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/common/widgets/peers_view.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_test/flutter_test.dart';

class _Client extends Fake implements RustdeskImpl {
  @override
  bool isDisableAb({dynamic hint}) => true;
  @override
  bool isDisableGroupPanel({dynamic hint}) => true;
  @override
  bool isOutgoingOnly({dynamic hint}) => false;
  @override
  bool isIncomingOnly({dynamic hint}) => false;
  @override
  String mainGetLocalOption({required String key, dynamic hint}) => '';
  @override
  String getLocalFlutterOption({required String k, dynamic hint}) => '';
  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;
}

Peer _peer(String id, Map<String, dynamic> groups) {
  final peer = PeerPayload.toPeer(
      PeerPayload.fromJson({'id': id, 'info': <String, dynamic>{}, ...groups}));
  // What is shown before the server has answered comes from the cache.
  return Peer.fromJson(jsonDecode(jsonEncode(peer.toGroupCacheJson())));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a device is shown in every one of its groups', () async {
    isTest = true;
    platformFFI.setBindingForTesting(_Client());
    await initGlobalFFI();
    final model = gFFI.groupModel;
    model.deviceGroups.value = [
      DeviceGroupPayload.fromJson({'name': 'Mine'}),
      DeviceGroupPayload.fromJson({'name': 'Shared'}),
    ];
    final peers = [
      _peer('1', {
        'device_group_name': 'Mine',
        'device_group_names': ['Mine', 'Shared']
      }),
      _peer('2', {
        'device_group_name': 'Mine',
        'device_group_names': ['Mine']
      }),
      _peer('3', {'device_group_name': 'Shared'}),
      _peer('4', {'device_group_name': '', 'device_group_names': []}),
    ];
    List<String> shown() =>
        peers.where(MyGroupPeerView.filter).map((peer) => peer.id).toList();

    model.isSelectedDeviceGroup.value = true;
    model.selectedAccessibleItemName.value = 'Mine';
    expect(shown(), ['1', '2']);
    model.selectedAccessibleItemName.value = 'Shared';
    expect(shown(), ['1', '3']);
    model.selectedAccessibleItemName.value = '';
    expect(shown(), ['1', '2', '3', '4']);

    model.searchAccessibleItemNameText.value = 'shar';
    expect(shown(), ['1', '3']);
    model.searchAccessibleItemNameText.value = '';
  });
}
