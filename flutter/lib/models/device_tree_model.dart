import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:get/get.dart';

import '../common.dart';
import '../common/hbbs/hbbs.dart';
import '../common/widgets/peers_view.dart';
import '../utils/http_service.dart' as http;
import 'peer_model.dart';
import 'platform_model.dart';

/// Asks the API server about the devices of the account, see `docs/pairing.md`. A change has a [body].
/// Throws [RequestException] if the server refuses.
Future<Map<String, dynamic>> askAboutDevices(String path,
    [Map<String, dynamic>? body]) async {
  final uri = Uri.parse('${await bind.mainGetApiServer()}/api/orbit/$path');
  final headers = {...getHttpHeaders(), 'Content-Type': 'application/json'};
  final resp = body == null
      ? await http.get(uri, headers: headers)
      : await http.post(uri, headers: headers, body: jsonEncode(body));
  if (resp.statusCode != 200) {
    String cause = 'HTTP ${resp.statusCode}';
    try {
      cause = jsonDecode(decode_http_response(resp))['message'] ?? cause;
    } catch (_) {}
    throw RequestException(resp.statusCode, cause);
  }
  return jsonDecode(decode_http_response(resp));
}

class DeviceFolder {
  final String id;
  final String name;
  final bool mayDelete;

  DeviceFolder.fromJson(Map<String, dynamic> json)
      : id = json['folder'] ?? '',
        name = json['name'] ?? '',
        mayDelete = json['may_delete'] == true;
}

/// A list of devices with one level of folders. The place decides who has the devices in it.
class DevicePlace {
  static const own = 'own';
  static const team = 'team';

  /// Only in this client: the devices it was connected to last.
  static const recent = 'recent';

  final String key;
  final String name;
  final List<DeviceFolder> folders;

  /// Devices without easy access, noted with their id.
  final List<Peer> contacts;

  DevicePlace.fromJson(Map<String, dynamic> json)
      : key = json['place'] ?? '',
        name = json['name'] ?? '',
        folders = _maps(json['folders']).map(DeviceFolder.fromJson).toList()
          ..sort((a, b) => compareNames(a.name, b.name)),
        contacts = [
          for (final contact in _maps(json['contacts']))
            Peer.fromJson({'id': contact['id'], 'alias': contact['name']})
              ..own = true
              ..place = json['place'] ?? ''
              ..folder = contact['folder'] ?? ''
              ..contact = contact['contact'] ?? ''
        ];

  static Iterable<Map<String, dynamic>> _maps(dynamic list) =>
      (list is List ? list : []).whereType<Map<String, dynamic>>();
}

int compareNames(String a, String b) =>
    a.toLowerCase().compareTo(b.toLowerCase());

/// The devices of the account in their folders.
class DeviceTreeModel {
  static const _maxRecent = 10;

  /// `null` as long as the server has not said that it has folders.
  final places = Rxn<List<DevicePlace>>();

  /// Whether the server has answered at all.
  final asked = false.obs;

  /// The page of the server for the devices, empty without one.
  final manageUrl = ''.obs;

  /// Everything in the tree. Copies, or a change of state would be news for one of the lists only.
  late final Peers peers = _peers();

  Peers _peers() {
    final recent = gFFI.recentPeersModel;
    recent.addListener(() {
      if (recent.event == UpdateEvent.load) _show();
    });
    return Peers(
        name: 'device tree peer',
        loadEvent: LoadEvent.group,
        getInitPeers: () {
          final all = [
            ...gFFI.groupModel.peers,
            for (final place in places.value ?? <DevicePlace>[])
              ...place.contacts
          ];
          return <Peer>[
            // Under the name it has further down.
            for (final peer in recent.peers.take(_maxRecent))
              Peer.copy(
                  all.firstWhere((e) => e.id == peer.id, orElse: () => peer))
                ..place = DevicePlace.recent
                ..folder = ''
                ..contact = '',
            ...all.map(Peer.copy),
          ].obs;
        });
  }

  void _show() => platformFFI.tryHandle({'name': LoadEvent.group});

  void _take(Map<String, dynamic> json) {
    manageUrl.value = json['manage_url'] ?? '';
    places.value =
        DevicePlace._maps(json['places']).map(DevicePlace.fromJson).toList();
  }

  Future<void> pull() async {
    try {
      _take(await askAboutDevices('folders'));
      asked.value = true;
    } on RequestException catch (e) {
      if (e.statusCode != 404) return;
      // A server without folders.
      places.value = null;
      asked.value = true;
    } catch (e) {
      debugPrint('get device folders: $e');
    }
  }

  /// The place and the folder of a device, also of one among the last sessions.
  (DevicePlace, DeviceFolder?)? whereIs(Peer peer) {
    final known = peer.place != DevicePlace.recent
        ? peer
        : peers.peers.firstWhereOrNull(
            (e) => e.id == peer.id && e.place != DevicePlace.recent);
    final place = places.value?.firstWhereOrNull((e) => e.key == known?.place);
    if (place == null) return null;
    return (
      place,
      place.folders.firstWhereOrNull((e) => e.id == known!.folder)
    );
  }

  void reset() {
    places.value = null;
    asked.value = false;
    manageUrl.value = '';
  }

  /// Changes a folder or a contact.
  Future<void> change(String path, Map<String, dynamic> body) async {
    _take(await askAboutDevices(path, body));
    _show();
  }

  /// Moves a device or a contact into a folder, or out of all with an empty [folder].
  Future<void> move(Peer peer, String place, String folder) async {
    if (peer.contact.isNotEmpty) {
      return change('contact/save', {
        'contact': peer.contact,
        'place': place,
        'folder': folder,
        'id': peer.id,
        'name': peer.alias,
      });
    }
    await askAboutDevices('device/change', {
      'id': peer.id,
      if (place != peer.place) 'share_with_team': place == DevicePlace.team,
      'folder': folder,
    });
    for (final device in gFFI.groupModel.peers.where((e) => e.id == peer.id)) {
      device.place = place;
      device.folder = folder;
    }
    _show();
    gFFI.groupModel.pull(quiet: true);
  }
}
