import 'dart:convert';

import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/mcp/mcp_remote_window.dart';
import 'package:flutter_hbb/mcp/mcp_utils.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

class _Session extends Fake implements FFI {
  @override
  final sessionId = Uuid().v4obj();
  @override
  late final ffiModel = _Model(this);
}

class _Model extends FfiModel {
  _Model(FFI ffi) : super(WeakReference(ffi));

  @override
  void handleMsgBox(Map<String, dynamic> evt, UuidValue sessionId, String id) {}
  @override
  void handlePeerInfo(Map<String, dynamic> evt, String id, bool isCache) {}
}

class _Binding extends Fake implements RustdeskImpl {
  bool lastTab = true;
  bool viewOnly = false;
  bool refusedToAgents = false;
  bool watched = false;

  @override
  bool sessionGetToggleOptionSync(
          {required UuidValue sessionId, required String arg, dynamic hint}) =>
      arg == kOptionToggleViewOnly && viewOnly;

  @override
  String? sessionGetCommonSync(
          {required UuidValue sessionId,
          required String key,
          required String param,
          dynamic hint}) =>
      switch (key) {
        'agent-terms' => refusedToAgents
            ? '{"view":false,"control":false,"consent":0}'
            : watched
                ? '{"view":true,"control":false,"consent":0}'
                : '',
        'agent-watch-grant' => watched ? 'grant' : '',
        _ => 'false',
      };
  @override
  String sessionGetAgentControl({required UuidValue sessionId, dynamic hint}) =>
      watched ? '' : 'grant';
  @override
  String mainGetLocalOption({required String key, dynamic hint}) =>
      key == kOptionAllowAskForNoteAtEndOfConnection ? 'Y' : '';
  @override
  String sessionGetAuditServerSync(
          {required UuidValue sessionId, required String typ, dynamic hint}) =>
      'server';
  @override
  String sessionGetAuditGuid({required UuidValue sessionId, dynamic hint}) =>
      'guid';
  @override
  String sessionGetLastAuditNote(
          {required UuidValue sessionId, dynamic hint}) =>
      '';
  @override
  bool willSessionCloseCloseSession(
          {required UuidValue sessionId, dynamic hint}) =>
      lastTab;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Binding binding;
  late _Session session;
  Future<Map> describe() async => (jsonDecode(await handleMcpWindowCall(
          kWindowEventMcpListSessions,
          null,
          {'peer': () => session},
          (_) {},
          (_) {})) as List)
      .single;
  setUp(() {
    binding = _Binding();
    platformFFI.setBindingForTesting(binding);
    session = _Session();
    mcpWindowActive.value = false;
  });

  test(
      'list_sessions keeps cached displays unavailable until this round logs in',
      () async {
    session.ffiModel.pi.isSet.value = true;
    session.ffiModel.setConnectionType('peer', true, false, 'TCP');
    final event =
        session.ffiModel.startEventListener(session.sessionId, 'peer');
    expect(await describe(), containsPair('ready', false));
    for (final (type, state) in [
      ('input-2fa', 'needs_2fa'),
      ('wait-remote-accept-nook', 'waiting_for_remote_accept'),
    ]) {
      await event({'name': 'msgbox', 'type': type});
      await event({'name': 'msgbox', 'type': 'elevation-error'});
      final prompt = await describe();
      expect(prompt['state'], state);
      expect(prompt['ready'], isFalse);
      expect(prompt.containsKey('displays'), isFalse);
    }
    await event({'name': 'peer_info'});
    await event(
        {'name': 'msgbox', 'type': 'custom-error', 'title': 'Privacy mode'});
    // The window still shows "waiting for image".
    expect(await describe(), containsPair('ready', false));
    session.ffiModel.waitForFirstImage.value = false;
    expect(await describe(), containsPair('ready', true));
    expect(await describe(), containsPair('input_allowed', true));
    binding.viewOnly = true;
    expect(await describe(), containsPair('input_allowed', false));
    // A reconnect is not ready again before its own login.
    await event({'name': 'msgbox', 'type': 'restarting'});
    await event({'name': 'connection_ready', 'secure': 'true'});
    expect(await describe(), containsPair('state', 'connecting'));
    await event({'name': 'peer_info'});
    expect(await describe(), containsPair('ready', true));
  });

  test('a session does not look at agent control while the server is off',
      () async {
    expect(session.ffiModel.agentControl, isFalse);
    expect(session.ffiModel.viewOnly, isFalse);
    await describe();
    expect(session.ffiModel.agentControl, isTrue);
    expect(session.ffiModel.viewOnly, isTrue);
    await handleMcpWindowCall(
        kWindowEventMcpStop,
        jsonEncode({'cancelled_requests': []}),
        {'peer': () => session},
        (_) {},
        (_) {});
    expect(session.ffiModel.agentControl, isFalse);
    expect(session.ffiModel.viewOnly, isFalse);
  });

  test('an agent that only watches leaves the input to the user', () async {
    binding.watched = true;
    session.ffiModel.pi.isSet.value = true;
    session.ffiModel.waitForFirstImage.value = false;
    session.ffiModel.setConnectionType('peer', true, true, 'TCP');
    final s = await describe();
    expect(s['mode'], 'view');
    expect(s['watch_only'], isTrue);
    expect(s['input_allowed'], isFalse);
    expect(s['ready'], isTrue);
    expect(session.ffiModel.agentControl, isFalse);
    expect(session.ffiModel.viewOnly, isFalse);
    expect(session.ffiModel.agentWatchGrant, 'grant');
  });

  test('a connection without a verified peer identity is never ready',
      () async {
    session.ffiModel.pi.isSet.value = true;
    expect(await describe(), containsPair('state', 'connecting'));
    session.ffiModel.setConnectionType('peer', false, true, 'TCP');
    final s = await describe();
    expect(s['state'], 'unverified');
    expect(s['ready'], isFalse);
    expect(s.containsKey('displays'), isFalse);
  });

  test('a device the server has not opened to agents is never ready', () async {
    session.ffiModel.pi.isSet.value = true;
    session.ffiModel.waitForFirstImage.value = false;
    session.ffiModel.setConnectionType('peer', true, true, 'TCP');
    expect(await describe(), containsPair('ready', true));
    binding.refusedToAgents = true;
    final s = await describe();
    expect(s['state'], 'not_allowed');
    expect(s['message'], mcpSessionNotAllowedMessage);
    expect(s['ready'], isFalse);
    expect(s.containsKey('displays'), isFalse);
  });

  test('closing the final tab of an audited peer leaves it for the user',
      () async {
    final otherPeer = _Session();
    final closed = <String>[];
    Future<dynamic> close() => handleMcpWindowCall(
        kWindowEventMcpClose,
        jsonEncode(
            {'session_id': session.sessionId.toString(), 'grant_id': 'grant'}),
        {'peer': () => session, 'other': () => otherPeer},
        closed.add,
        (_) {});

    expect(await close(), contains('RustDesk window'));
    expect(closed, isEmpty);
    binding.lastTab = false;
    expect(await close(), isTrue);
    expect(closed, ['peer']);
  });
}
