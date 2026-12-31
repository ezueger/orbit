import 'dart:convert';
import 'dart:math';

/// What an AI agent may do with a device. The signed grant of a session says it, and before that,
/// unsigned, what the server answers about the device. See `docs/pairing.md`.
class McpTerms {
  const McpTerms({this.view = false, this.control = false, this.consent = 0});

  /// It may see the screen.
  final bool view;

  /// It may see the screen and use mouse and keyboard.
  final bool control;

  /// How long one yes of the user counts, in seconds. 0 for one connection only, less than 0 if
  /// none is needed.
  final int consent;

  bool get watchOnly => view && !control;

  /// Null if it does not say anything about agents.
  static McpTerms? fromJson(Object? json) {
    if (json is! Map) return null;
    bool isTrue(String key) => json[key] == true || json['agent_$key'] == true;
    final consent = json['consent'] ?? json['agent_consent'];
    return McpTerms(
        view: isTrue('view') || isTrue('control'),
        control: isTrue('control'),
        consent: consent is int ? consent : 0);
  }

  static McpTerms? parse(String? text) =>
      text == null || text.isEmpty ? null : fromJson(jsonDecode(text));

  @override
  bool operator ==(Object other) =>
      other is McpTerms &&
      other.view == view &&
      other.control == control &&
      other.consent == consent;

  @override
  int get hashCode => Object.hash(view, control, consent);
}

/// What the user is asked before an agent opens a device.
class McpQuestion {
  const McpQuestion(this.peerId, {this.watchOnly = false, this.until});

  final String peerId;
  final bool watchOnly;

  /// How long a yes counts, null for this connection only.
  final DateTime? until;
}

/// The yeses of the user that count for more than one connection. They are kept in memory only, so
/// the user is asked again after a restart.
class McpConsents {
  McpConsents({DateTime Function()? now}) : _now = now ?? DateTime.now;

  /// No yes counts longer, whatever the server says.
  static const Duration longest = Duration(hours: 24);

  final DateTime Function() _now;
  final _given = <String, ({bool control, DateTime until})>{};

  DateTime? until(McpTerms? terms) => terms == null || terms.consent <= 0
      ? null
      : _now().add(Duration(seconds: min(terms.consent, longest.inSeconds)));

  /// Whether an agent may have [control], or only sight, without asking the user.
  bool covers(String peerId, McpTerms? terms, {required bool control}) {
    if (terms == null || !(control ? terms.control : terms.view)) return false;
    if (terms.consent < 0) return true;
    final given = _given[peerId];
    return terms.consent > 0 &&
        given != null &&
        (given.control || !control) &&
        _now().isBefore(given.until);
  }

  void remember(McpQuestion question) {
    final until = question.until;
    if (until == null) return;
    _given[question.peerId] = (control: !question.watchOnly, until: until);
  }

  void forget(String peerId) => _given.remove(peerId);

  /// How long the last yes still counts, null if none does.
  Duration? get left {
    final now = _now();
    final left = _given.values.map((e) => e.until.difference(now));
    final longest = left.fold(Duration.zero, (a, b) => a > b ? a : b);
    return longest > Duration.zero ? longest : null;
  }
}
