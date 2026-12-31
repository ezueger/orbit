import 'dart:async';

import 'mcp_consent.dart';
import 'mcp_dispatcher.dart';

class McpOperationQueue {
  Future<void> _tail = Future.value();

  Future<T> run<T>(Future<T> Function() body) async {
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    try {
      await previous;
      return await body();
    } finally {
      done.complete();
    }
  }
}

/// Serializes a session's input and drains it before releasing held input.
class McpInputState {
  McpInputState(this.grantId,
      {this.peerId = '',
      this.opened = false,
      this.mayWatch = false,
      this.mayControl = false});

  final String grantId;
  final String peerId;

  /// The agent opened the connection, and the user has not taken it over since.
  bool opened;

  /// What the user said yes to for this connection.
  final bool mayWatch;
  final bool mayControl;

  /// The terms of the session that this grant has been checked against.
  McpTerms? checked;

  bool get active => _release == null;
  final _queue = McpOperationQueue();
  Future<void>? _release;

  void checkActive() {
    if (_release != null) {
      throw McpToolException('Control was released; this input was cancelled.');
    }
  }

  Future<T> run<T>(Future<T> Function() body) => _queue.run(() {
        checkActive();
        return body();
      });

  // Cancel queued writes immediately, but let the current operation finish
  // before cleanup, including a key/button down still awaiting its FFI call.
  Future<void> release(Future<void> Function() cleanup) =>
      _release ??= _queue.run(cleanup);
}
