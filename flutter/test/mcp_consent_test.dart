import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/mcp/mcp_backend.dart';
import 'package:flutter_hbb/mcp/mcp_consent.dart';
import 'package:flutter_hbb/mcp/mcp_dispatcher.dart';
import 'package:flutter_hbb/mcp/mcp_utils.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

/// Stands in for the native side: what the grant of the session says decides what an agent gets.
class _Binding extends Fake implements RustdeskImpl {
  String tab = '';
  String control = '';
  String watch = '';
  McpTerms terms = const McpTerms();

  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;

  @override
  String mainGetAppNameSync({dynamic hint}) => 'RustDesk';

  @override
  String mainGetLocalOption({required String key, dynamic hint}) =>
      key == kOptionOpenNewConnInTabs ? 'Y' : '';

  @override
  String mainGetPeerOptionSync(
          {required String id, required String key, dynamic hint}) =>
      '';

  @override
  String mainGetPeerSync({required String id, dynamic hint}) => '{"info":{}}';

  @override
  String sessionMcpConnectionId({required UuidValue sessionId, dynamic hint}) =>
      sessionId.toString() == tab ? 'connection-$tab' : '';

  @override
  String mcpSessionId({required String connectionId, dynamic hint}) =>
      connectionId == 'connection-$tab' ? tab : '';

  @override
  bool sessionTrySetAgentControl(
      {required UuidValue sessionId,
      required String connectionId,
      required String grantId,
      required bool initial,
      dynamic hint}) {
    if (!terms.view) return false;
    control = terms.control ? grantId : '';
    watch = terms.control ? '' : grantId;
    return true;
  }

  @override
  void mcpReleaseInput(
      {required String connectionId,
      required String grantId,
      required bool revoke,
      dynamic hint}) {
    if (!revoke) return;
    if (control == grantId) control = '';
    if (watch == grantId) watch = '';
  }

  @override
  String sessionGetAgentControl({required UuidValue sessionId, dynamic hint}) =>
      control;

  @override
  String? sessionGetCommonSync(
          {required UuidValue sessionId,
          required String key,
          required String param,
          dynamic hint}) =>
      switch (key) {
        'agent-terms' => jsonEncode({
            'view': terms.view,
            'control': terms.control,
            'consent': terms.consent
          }),
        'agent-watch-grant' => watch,
        _ => '',
      };
}

const _hours = McpTerms(view: true, control: true, consent: 28800);
const _never = McpTerms(view: true, control: true, consent: -1);
const _always = McpTerms(view: true, control: true);
const _watchNever = McpTerms(view: true, consent: -1);

Matcher _toolError(Object message) => throwsA(isA<McpToolException>()
    .having((error) => error.message, 'message', message));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('terms are read from the grant and from the answer of the server', () {
    expect(McpTerms.fromJson(null), isNull);
    expect(McpTerms.parse(''), isNull);
    expect(McpTerms.fromJson({}), const McpTerms());
    expect(McpTerms.parse('{"view":true,"control":true,"consent":-1}'), _never);
    expect(
        McpTerms.fromJson(
            {'agent_view': true, 'agent_control': false, 'agent_consent': -1}),
        _watchNever);
    // An older server knows control only, and then every connection is asked for.
    expect(McpTerms.fromJson({'agent_control': true}), _always);
    expect(McpTerms.fromJson({'agent_control': 'true', 'agent_consent': '-1'}),
        const McpTerms());
  });

  test('a yes counts for one device, for what was asked, and for a time', () {
    var now = DateTime(2026, 1, 1, 20);
    final consents = McpConsents(now: () => now);
    bool covers(McpTerms? terms, {String peer = '1', bool control = true}) =>
        consents.covers(peer, terms, control: control);

    expect(covers(null), isFalse);
    expect(covers(_never), isTrue);
    expect(covers(const McpTerms(consent: -1), control: false), isFalse);
    expect(covers(_watchNever), isFalse);
    expect(covers(_watchNever, control: false), isTrue);

    expect(covers(_hours), isFalse);
    consents.remember(
        McpQuestion('1', watchOnly: true, until: consents.until(_hours)));
    expect(covers(_hours), isFalse);
    expect(covers(_hours, control: false), isTrue);
    consents.remember(McpQuestion('1', until: consents.until(_hours)));
    expect(consents.left, const Duration(hours: 8));
    expect(covers(_hours), isTrue);
    expect(covers(_hours, peer: '2'), isFalse);
    // The owner wants to be asked each time now.
    expect(covers(_always), isFalse);
    now = now.add(const Duration(hours: 7, minutes: 59));
    expect(covers(_hours), isTrue);
    expect(consents.left, const Duration(minutes: 1));
    now = now.add(const Duration(minutes: 1));
    expect(covers(_hours), isFalse);
    expect(consents.left, isNull);

    consents.remember(McpQuestion('1', until: consents.until(_hours)));
    consents.forget('1');
    expect(covers(_hours), isFalse);
    // A yes without a time is for its connection only.
    expect(consents.until(_always), isNull);
    consents.remember(const McpQuestion('1'));
    expect(covers(_hours), isFalse);
    expect(consents.until(const McpTerms(consent: 1 << 40)),
        now.add(McpConsents.longest));
  });

  group('a session', () {
    late _Binding binding;
    late RustDeskMcpBackend backend;
    late List<McpQuestion> asked;
    late int prompts;
    late bool answer;
    late DateTime now;
    McpTerms? hint;

    setUp(() {
      binding = _Binding();
      platformFFI.setBindingForTesting(binding);
      asked = [];
      prompts = 0;
      answer = true;
      now = DateTime(2026, 1, 1, 20);
      hint = null;
      backend = RustDeskMcpBackend(
          approveConnect: (question) async {
            asked.add(question);
            return answer;
          },
          askTerms: (_) async => hint,
          consents: McpConsents(now: () => now));
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const windows = MethodChannel('mixin.one/flutter_multi_window');
      const events = MethodChannel('mixin.one/flutter_multi_window_channel');
      messenger.setMockMethodCallHandler(
          windows, (call) async => call.method == 'createWindow' ? 1 : null);
      messenger.setMockMethodCallHandler(events, (call) async {
        switch (call.method) {
          case kWindowEventNewRemoteDesktop:
            final args = jsonDecode(call.arguments['arguments']);
            binding.tab = args['session_id'] as String;
          case kWindowEventMcpListSessions:
            return jsonEncode([
              if (binding.tab.isNotEmpty)
                {
                  'peer_id': '123',
                  'session_id': binding.tab,
                  'ready': true,
                  'state': 'ready',
                  'input_allowed': true,
                }
            ]);
          case kWindowEventMcpRequestControl:
            prompts++;
            return answer;
          case kWindowEventMcpClose:
            binding.tab = '';
            return true;
        }
        return null;
      });
      addTearDown(() {
        rustDeskWinManager.clearWindowType(WindowType.RemoteDesktop);
        messenger.setMockMethodCallHandler(windows, null);
        messenger.setMockMethodCallHandler(events, null);
      });
    });

    /// The window exists before, so that the tab is the one of the agent.
    Future<Map<String, dynamic>> connect(McpTerms? before,
        [McpTerms? granted]) async {
      hint = before;
      binding.terms = granted ?? before ?? _always;
      if (rustDeskWinManager.remoteDesktopWindows.isEmpty) {
        await rustDeskWinManager.newRemoteDesktop('456');
        binding.tab = '';
      }
      return backend.connect('123');
    }

    test('opens without a question if the owner has set that', () async {
      expect((await connect(_never))['mode'], 'agent');
      expect(asked, isEmpty);
    });

    test('asks once for the time the owner has set', () async {
      for (final minutes in [0, 60, 419]) {
        now = DateTime(2026, 1, 1, 20).add(Duration(minutes: minutes));
        expect((await connect(_hours))['mode'], 'agent');
        await backend.disconnect(binding.tab);
      }
      expect(asked.single.until, DateTime(2026, 1, 2, 4));
      now = DateTime(2026, 1, 2, 4);
      await connect(_hours);
      expect(asked, hasLength(2));
    });

    test('asks each time without an answer of the server', () async {
      for (var i = 0; i < 2; i++) {
        expect((await connect(null, _hours))['mode'], 'agent');
        await backend.disconnect(binding.tab);
      }
      expect(asked, hasLength(2));
      expect(asked.first.until, isNull);
    });

    test('does not open what agents may not use', () async {
      await expectLater(
          connect(const McpTerms()), _toolError(mcpNotAllowedMessage));
      expect(asked, isEmpty);
      expect(binding.tab, isEmpty);
    });

    test('ends if its grant wants a question that nobody asked', () async {
      await expectLater(
          connect(_never, _always), _toolError(mcpAskUserMessage));
      await pumpEventQueue();
      expect(binding.control, isEmpty);
      expect((await backend.connect('123'))['mode'], 'human');
      await backend.requestControl(binding.tab);
      expect(prompts, 1);
      expect((await backend.getSession(binding.tab))['mode'], 'agent');
    });

    test('does not get control from a yes to watching', () async {
      hint = const McpTerms(view: true);
      await expectLater(connect(hint, _always), _toolError(mcpAskUserMessage));
      expect(asked.single.watchOnly, isTrue);
      await pumpEventQueue();
      expect(binding.control, isEmpty);
    });

    test('that may only be watched takes no input', () async {
      expect((await connect(_watchNever))['mode'], 'view');
      expect(asked, isEmpty);
      await expectLater(backend.pressKey(binding.tab, 'a', const []),
          _toolError(mcpWatchOnlyMessage));
      expect(await backend.requestControl(binding.tab),
          'Granted. $mcpWatchOnlyMessage');
      expect(prompts, 0);
      await backend.disconnect(binding.tab);
      expect(binding.tab, isEmpty);
    });

    test('that the agent gave back itself is taken up as the owner has set',
        () async {
      for (final (terms, asks) in [(_never, 0), (_hours, 0), (_always, 1)]) {
        prompts = 0;
        await connect(terms);
        await backend.releaseControl(binding.tab);
        expect((await backend.getSession(binding.tab))['mode'], 'human');
        await backend.requestControl(binding.tab);
        expect(prompts, asks);
        expect((await backend.getSession(binding.tab))['mode'], 'agent');
        await backend.disconnect(binding.tab);
      }
    });

    test('that the user took over is asked for, whatever the owner has set',
        () async {
      for (final terms in [_never, _hours]) {
        prompts = 0;
        await connect(terms);
        await backend.takeOver(binding.tab, binding.control);
        expect((await backend.getSession(binding.tab))['mode'], 'human');
        answer = false;
        await expectLater(backend.requestControl(binding.tab),
            _toolError('The user did not grant control.'));
        answer = true;
        await backend.requestControl(binding.tab);
        expect(prompts, 2);
        // Also after the agent has given it back since.
        await backend.releaseControl(binding.tab);
        await backend.requestControl(binding.tab);
        expect(prompts, 3);
        await backend.disconnect(binding.tab);
      }
      // Taking over ends a yes that still counted.
      final before = asked.length;
      await connect(_hours);
      expect(asked, hasLength(before + 1));
    });

    test('that the user opened is asked for and is not closed by a watcher',
        () async {
      await rustDeskWinManager.newRemoteDesktop('456');
      binding.tab = Uuid().v4();
      binding.terms = _watchNever;
      await backend.requestControl(binding.tab);
      expect(prompts, 1);
      expect((await backend.getSession(binding.tab))['mode'], 'view');
      await expectLater(backend.disconnect(binding.tab),
          _toolError(startsWith('The user opened this session')));
      expect(binding.tab, isNotEmpty);
    });
  });

  test('the agent reads the name the user knows', () async {
    final dispatcher = McpDispatcher(_NoBackend(), appName: 'My "Remote" Desk');
    Future<Map> call(String method, [Map params = const {}]) async =>
        jsonDecode((await dispatcher.handleRaw(jsonEncode({
          'jsonrpc': '2.0',
          'id': 1,
          'method': method,
          'params': params
        })))!)['result'];
    final initialized = await call('initialize');
    expect(initialized['serverInfo']['name'], 'My "Remote" Desk');
    final all = [
      initialized,
      await call('tools/list'),
      await call('tools/call', {
        'name': 'connect',
        'arguments': {'peer_id': 'RustDesk1'}
      }),
      await call('tools/call', {
        'name': 'disconnect',
        'arguments': {'session_id': '1'}
      }),
    ];
    final session = all[2]['structuredContent'];
    expect(session['peer_id'], 'RustDesk1');
    expect(session['next_step'], contains('the My "Remote" Desk window'));
    expect(jsonEncode(all).replaceAll('RustDesk1', ''),
        isNot(contains('RustDesk')));
  });
}

class _NoBackend extends Fake implements McpBackend {
  @override
  Future<Map<String, dynamic>> connect(String peerId) async => {
        'peer_id': peerId,
        'state': 'needs_password',
        'next_step': mcpNextStep('needs_password'),
      };

  @override
  Future<void> disconnect(String sessionId) async =>
      throw McpToolException(mcpNotReadyMessage);
}
