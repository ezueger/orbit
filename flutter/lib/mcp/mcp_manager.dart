import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/device_tree_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';
import 'package:flutter_hbb/utils/platform_channel.dart';
import 'package:window_manager/window_manager.dart';

import 'mcp_backend.dart';
import 'mcp_consent.dart';
import 'mcp_dispatcher.dart';
import 'mcp_input.dart';
import 'mcp_utils.dart';

/// Requests from `rustdesk --mcp` processes, relayed by the native listener.
const String _kMcpRequestEvent = 'mcp_request';

/// The last of these processes has ended.
const String _kMcpClientsGoneEvent = 'mcp_clients_gone';

const Duration _kTermsTimeout = Duration(seconds: 4);

class McpServerManager {
  McpServerManager._();
  static final McpServerManager instance = McpServerManager._();

  RustDeskMcpBackend? _backend;
  McpDispatcher? _dispatcher;
  final _operations = McpOperationQueue();
  String? lastError;
  bool _listening = false;

  bool get running => _listening;

  Timer? _end;

  /// Whether this program goes on when the last window is closed: an MCP client is connected, or
  /// the user has said yes for a time that is not over. The yes would be lost with the program.
  bool keepsRunning() {
    _end?.cancel();
    if (!_listening) return false;
    if (bind.mainGetCommonSync(key: 'has-mcp-clients') == 'true') return true;
    final left = _backend?.consentLeft;
    if (left == null) return false;
    _end = Timer(left, _endIfUnused);
    return true;
  }

  Future<void> _endIfUnused() async {
    if (rustDeskWinManager.getActiveWindows().isEmpty) {
      await onActiveWindowChanged();
    }
  }

  /// Waits for a start that is in progress.
  Future<bool> serves() async {
    await sync();
    return running;
  }

  /// The entry an MCP client needs to start this RustDesk over stdio.
  Map<String, dynamic> clientConfig() => {
        'mcpServers': {
          _serverName: {
            'command': Platform.resolvedExecutable,
            'args': ['--mcp'],
          }
        }
      };

  String get _serverName => bind
      .mainGetAppNameSync()
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), '-');

  Future<void> sync() async {
    await _run(_sync);
  }

  Future<String?> _run(Future<void> Function() operation) =>
      _operations.run(() async {
        try {
          await operation();
          lastError = null;
        } catch (e) {
          lastError = '$e';
          debugPrint('Failed to update MCP server: $e');
        }
        return lastError;
      });

  Future<void> _sync() async {
    final enabled = mainGetLocalBoolOptionSync(kOptionEnableMcpServer) &&
        !bind.isIncomingOnly();
    if (!enabled) {
      await _stop();
      return;
    }
    if (_dispatcher != null) return;
    final backend =
        RustDeskMcpBackend(approveConnect: _askUser, askTerms: _askTerms);
    _backend = backend;
    _dispatcher =
        McpDispatcher(backend, appName: bind.mainGetAppNameSync());
    platformFFI.registerEventHandler(
        _kMcpRequestEvent, _kMcpRequestEvent, _onRequest);
    platformFFI.registerEventHandler(_kMcpClientsGoneEvent,
        _kMcpClientsGoneEvent, (_) => _endIfUnused());
    final error = await bind.mainStartMcpServer();
    if (error.isNotEmpty) {
      await _stop();
      throw error;
    }
    _listening = true;
  }

  Future<void> _onRequest(Map<String, dynamic> evt) async {
    final dispatcher = _dispatcher;
    final client = evt['client'];
    final body = evt['body'];
    if (dispatcher == null || client is! int || body is! String) return;
    final reply = await dispatcher.handleRaw(body);
    if (reply != null) await bind.mainMcpReply(client: client, body: reply);
  }

  /// The user took a session back from the agent in its window.
  Future<void> onControlTakenOver(String sessionId, String grantId) async {
    await _backend?.takeOver(sessionId, grantId);
  }

  Future<void> _stop() async {
    if (_dispatcher == null) return;
    final backend = _backend;
    _dispatcher = null;
    _backend = null;
    _listening = false;
    _end?.cancel();
    platformFFI.unregisterEventHandler(_kMcpRequestEvent, _kMcpRequestEvent);
    platformFFI.unregisterEventHandler(
        _kMcpClientsGoneEvent, _kMcpClientsGoneEvent);
    try {
      await bind.mainStopMcpServer();
    } finally {
      await backend?.stop();
    }
  }

  /// Without an answer the user is asked, and the grant of the session says the rest.
  Future<McpTerms?> _askTerms(String peerId) async {
    if (bind.mainGetCommonSync(key: 'has-pairing-keys') != 'true' ||
        bind.mainGetLocalOption(key: 'access_token').isEmpty) {
      return null;
    }
    try {
      final answer = await askAboutDevices('device', {'id': peerId})
          .timeout(_kTermsTimeout);
      return McpTerms.fromJson(answer['agent']);
    } catch (e) {
      debugPrint('Failed to ask what an agent may do with $peerId: $e');
      return null;
    }
  }

  Future<bool?> _askUser(McpQuestion question) async {
    final context = globalKey.currentContext;
    if (context == null) return false;
    // A dialog in a hidden, minimized or covered window would never be seen.
    if (await windowManager.isMinimized()) await windowManager.restore();
    await windowManager.show();
    await windowManager.focus();
    // Closing the main window took it off the list of windows that keep RustDesk
    // running.
    await rustDeskWinManager.registerActiveWindow(kWindowMainId);
    await RdPlatformChannel.instance.raiseWindow();
    final shown = Stopwatch()..start();
    final until = question.until;
    final navigator = Navigator.of(context, rootNavigator: true);
    final route = DialogRoute<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(translate('MCP connection request')),
        content: Text([
          translate(question.watchOnly
              ? 'An MCP client wants to connect to {${question.peerId}} and watch the screen. You can go on working. Allow?'
              : 'An MCP client wants to connect to {${question.peerId}} and take initial control. Your input is blocked until you take over. Allow?'),
          if (until != null)
            translate(
                'You will not be asked again for this device until {${_clock(until)}}.'),
        ].join('\n\n')),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(translate('Cancel'))),
          TextButton(
              onPressed: () {
                if (shown.elapsed < mcpApprovalDelay) return;
                Navigator.of(ctx).pop(true);
              },
              child: Text(translate('OK'))),
        ],
      ),
    );
    // Remove this dialog only, even if other routes were pushed above it.
    final allowed = await navigator
        .push(route)
        .then<bool?>((allowed) => allowed ?? false)
        .timeout(const Duration(seconds: 60), onTimeout: () {
      if (route.isActive) navigator.removeRoute(route);
      return null;
    });
    return allowed;
  }

  String _clock(DateTime time) =>
      '${'${time.hour}'.padLeft(2, '0')}:${'${time.minute}'.padLeft(2, '0')}';
}
