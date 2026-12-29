import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/models/device_tree_model.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/peer_tab_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:get/get.dart';
import 'package:url_launcher/url_launcher_string.dart';

import 'peer_card.dart';

/// What the API server knows about a device, see `docs/pairing.md`.
class _Properties {
  final String name;
  final bool mayChange;
  final String team;
  final bool sharedWithTeam;
  final String manageUrl;
  final List<Map<String, dynamic>> details;

  _Properties.fromJson(Map<String, dynamic> json)
      : name = json['name'] ?? '',
        mayChange = json['may_change'] == true,
        team = json['team'] ?? '',
        sharedWithTeam = json['shared_with_team'] == true,
        manageUrl = json['manage_url'] ?? '',
        details = [
          ...(json['details'] ?? []).whereType<Map<String, dynamic>>()
        ];
}

/// Throws [RequestException] if the server refuses.
Future<_Properties> _ask(String path, Map<String, dynamic> body) async =>
    _Properties.fromJson(await askAboutDevices(path, body));

/// Shows what is known about a device: what stands in the list, and what the API server tells whoever
/// may open the device. Its owner can change the name and the sharing here.
void peerPropertiesDialog(Peer peer, {required VoidCallback onChanged}) {
  final properties = Rxn<_Properties>();
  final busy = gFFI.userModel.isLogin.obs;
  final error = ''.obs;
  final name = ''.obs;
  final shared = false.obs;

  void take(_Properties p) {
    name.value = p.name;
    shared.value = p.sharedWithTeam;
    properties.value = p;
  }

  Future<void> load() async {
    try {
      take(await _ask('device', {'id': peer.id}));
    } on RequestException catch (e) {
      // 4xx: a device or a request this server does not know. The list is all there is then.
      if (e.statusCode >= 500) error.value = e.cause;
    } catch (e) {
      error.value = e.toString();
    } finally {
      busy.value = false;
    }
  }

  if (busy.value) load();

  gFFI.dialogManager.show((setState, close, context) {
    Future<void> save() async {
      final p = properties.value;
      if (p == null || !p.mayChange || busy.value || name.isEmpty) return;
      final newName = name.value;
      if (newName == p.name && shared.value == p.sharedWithTeam) {
        close();
        return;
      }
      busy.value = true;
      error.value = '';
      try {
        final changed = await _ask('device/change', {
          'id': peer.id,
          if (newName != p.name) 'name': newName,
          if (shared.value != p.sharedWithTeam) 'share_with_team': shared.value,
        });
        if (newName != p.name && await bind.mainPeerExists(id: peer.id)) {
          // As if learnt with the next connection, see `src/pairing/names.rs`.
          await bind.mainSetPeerOption(
              id: peer.id, key: 'pairing-name', value: changed.name);
          await bind.mainSetPeerAlias(id: peer.id, alias: changed.name);
        }
        close();
        showToast(translate('Successful'));
        onChanged();
      } catch (e) {
        error.value = e is RequestException ? e.cause : e.toString();
      } finally {
        busy.value = false;
      }
    }

    return CustomAlertDialog(
      title: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.info_outline_rounded, color: MyTheme.accent),
          Text(translate('Properties')).paddingOnly(left: 10),
        ],
      ),
      content: Obx(() {
        final p = properties.value;
        final mayChange = p?.mayChange == true;
        // What the device is called in this client comes first.
        final shownName = peer.alias.isNotEmpty ? peer.alias : p?.name ?? '';
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (mayChange)
              TextFormField(
                initialValue: p!.name,
                decoration: InputDecoration(labelText: translate('Name')),
                // The server keeps no more of it.
                inputFormatters: [LengthLimitingTextInputFormatter(100)],
                onChanged: (value) => name.value = value.trim(),
              ).workaroundFreezeLinuxMint().marginOnly(bottom: 8)
            else
              _Property('Name', shownName),
            if (mayChange && p!.team.isNotEmpty)
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                controlAffinity: ListTileControlAffinity.leading,
                title: Text('${translate('Share with team')}: ${p.team}'),
                value: shared.value,
                onChanged: (v) => shared.value = v ?? false,
              )
            else if (p?.sharedWithTeam == true)
              _Property('Team', p!.team),
            ..._lines(context, peer, p),
            if (p != null) ManageOnlineLink(p.manageUrl),
            if (error.isNotEmpty)
              SelectableText(translate(error.value),
                      style: const TextStyle(color: Colors.red))
                  .marginOnly(top: 8),
            // NOT use Offstage to wrap LinearProgressIndicator
            if (busy.value) const LinearProgressIndicator().marginOnly(top: 8),
          ],
        );
      }),
      actions: [
        dialogButton('Close', onPressed: close, isOutline: true),
        Obx(() => properties.value?.mayChange == true
            ? dialogButton('Save',
                onPressed: name.isNotEmpty && !busy.value ? save : null)
            : const Offstage()),
      ],
      onSubmit: save,
      onCancel: close,
    );
  });
}

/// What the list and the server know, without what can be changed.
List<Widget> _lines(BuildContext context, Peer peer, _Properties? p) => [
      _Property('ID', peer.id, canCopy: true),
      _Property('Status', translate(peer.online ? 'Online' : 'Offline')),
      _Property('Host name', peer.hostname),
      _Property('Username', peer.username),
      if (p == null) _Property('Platform', peer.platform),
      for (final detail in p?.details ?? <Map<String, dynamic>>[])
        _Property('${detail['name']}', _detail(context, detail)),
      _Property('Tags', peer.tags.join(', ')),
      _Property('Note', peer.note),
    ];

/// A device next to the list it is selected in: what can be done with it, and what one wants to know at a glance. The
/// dialog has the rest.
class PeerDetails extends StatefulWidget {
  final Peer peer;
  final String name;
  final VoidCallback onChanged;

  const PeerDetails(
      {super.key,
      required this.peer,
      required this.name,
      required this.onChanged});

  @override
  State<PeerDetails> createState() => _PeerDetailsState();
}

class _PeerDetailsState extends State<PeerDetails> {
  _Properties? _properties;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    // Nobody has told the server about it.
    if (widget.peer.contact.isNotEmpty) return;
    try {
      final properties = await _ask('device', {'id': widget.peer.id});
      if (mounted) setState(() => _properties = properties);
    } catch (e) {
      // The list is all there is then.
      debugPrint('get properties: $e');
    }
  }

  /// One of the details, empty if the server did not send it.
  String _known(String name) {
    final detail =
        _properties?.details.firstWhereOrNull((e) => e['name'] == name);
    return detail == null ? '' : _detail(context, detail);
  }

  @override
  Widget build(BuildContext context) {
    final peer = widget.peer;
    final hintColor = Theme.of(context).hintColor;
    final where = gFFI.groupModel.tree.whereIs(peer);
    final folder = where?.$2?.name ?? '';
    // The number behind the name of a system says nothing here.
    final system = _known('Operating system').split(',').first;
    final content =
        Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(
              color: peerLineIconColor(context, peer).withOpacity(0.12),
              borderRadius: BorderRadius.circular(10)),
          child: peerLineIcon(context, peer, size: 24),
        ).marginOnly(right: 12),
        Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(widget.name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style:
                  const TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
          Row(children: [
            Icon(Icons.circle, size: 8, color: peerLineIconColor(context, peer))
                .marginOnly(right: 6),
            Text(translate(peer.online ? 'Online' : 'Offline'),
                style: TextStyle(fontSize: 13, color: hintColor)),
          ]).marginOnly(top: 2),
        ])),
      ]).marginOnly(bottom: 16),
      Wrap(spacing: 8, runSpacing: 8, children: [
        _action('Connect', Icons.desktop_windows_outlined, primary: true),
        _action('Transfer file', Icons.folder_open_rounded,
            isFileTransfer: true),
        if (!isTerminalMenuHidden())
          _action('Terminal', Icons.terminal_rounded, isTerminal: true),
      ]),
      const Divider(height: 33, thickness: 1),
      _fact('ID', formatID(peer.id), copied: peer.id),
      if (where?.$1.key == DevicePlace.team)
        _fact('Team',
            [where!.$1.name, folder].where((e) => e.isNotEmpty).join(' / '))
      else
        _fact('My devices', folder),
      if (!peer.own) _fact('Owner', _known('Owner')),
      _fact('Operating system', system.isEmpty ? peer.platform : system),
      if (!peer.online) _fact('Last seen', _known('Last seen')),
    ]);
    return Align(
      alignment: Alignment.topLeft,
      child: SingleChildScrollView(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          // The links have this much around them.
          content.paddingOnly(left: _Link.padding),
          Wrap(spacing: 8, children: [
            _Link(
                'Properties',
                Icons.info_outline_rounded,
                () => peerPropertiesDialog(peer, onChanged: () {
                      _load();
                      widget.onChanged();
                    })),
            ManageOnlineLink(_properties?.manageUrl ?? ''),
          ]).marginOnly(top: 10),
        ]).paddingOnly(left: 6, right: 12, top: 10, bottom: 10),
      ),
    );
  }

  Widget _fact(String name, String value, {String copied = ''}) {
    if (value.isEmpty) return const SizedBox.shrink();
    final row = Row(children: [
      SizedBox(
        width: 124,
        child: Text(translate(name),
            style: TextStyle(fontSize: 13, color: Theme.of(context).hintColor)),
      ),
      Flexible(
          child: SelectableText(value, style: const TextStyle(fontSize: 14))),
      if (copied.isNotEmpty) _CopyButton(copied).marginOnly(left: 4),
    ]);
    // With and without the button.
    return ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 27), child: row);
  }

  Widget _action(String text, IconData icon,
      {bool primary = false,
      bool isFileTransfer = false,
      bool isTerminal = false}) {
    void open() => connectInPeerTab(context, widget.peer, PeerTabIndex.group,
        isFileTransfer: isFileTransfer, isTerminal: isTerminal);
    final label = Text(translate(text));
    return primary
        ? ElevatedButton.icon(
            icon: Icon(icon, size: 16),
            label: label,
            style: ElevatedButton.styleFrom(
                elevation: 0,
                backgroundColor: kPeerLineAccent,
                foregroundColor: Colors.white),
            onPressed: open)
        : OutlinedButton.icon(
            icon: Icon(icon, size: 16), label: label, onPressed: open);
  }
}

/// To the page of the server for what this client cannot do. The address comes from the server, so only `https`.
class ManageOnlineLink extends StatelessWidget {
  final String url;

  const ManageOnlineLink(this.url, {super.key});

  @override
  Widget build(BuildContext context) {
    if (!url.startsWith('https://')) return const SizedBox.shrink();
    return _Link(
        'Manage online', Icons.open_in_new_rounded, () => launchUrlString(url));
  }
}

class _Link extends StatelessWidget {
  static const padding = 6.0;

  final String text;
  final IconData icon;
  final VoidCallback onPressed;

  const _Link(this.text, this.icon, this.onPressed);

  @override
  Widget build(BuildContext context) => TextButton.icon(
        icon: Icon(icon, size: 14),
        label: Text(translate(text), style: const TextStyle(fontSize: 13)),
        style: TextButton.styleFrom(
            foregroundColor: kPeerLineAccent,
            padding: const EdgeInsets.symmetric(horizontal: padding)),
        onPressed: onPressed,
      );
}

class _CopyButton extends StatelessWidget {
  final String value;

  const _CopyButton(this.value);

  @override
  Widget build(BuildContext context) => IconButton(
        icon: const Icon(Icons.copy, size: 14),
        tooltip: translate('Copy to clipboard'),
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints.tightFor(width: 28, height: 26),
        style:
            const ButtonStyle(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
        color: Theme.of(context).hintColor,
        onPressed: () {
          Clipboard.setData(ClipboardData(text: value));
          showToast(translate('Copied'));
        },
      );
}

String _detail(BuildContext context, Map<String, dynamic> detail) {
  final time = detail['time'];
  if (time is int) {
    final at = DateTime.fromMillisecondsSinceEpoch(time * 1000);
    final format = MaterialLocalizations.of(context);
    return '${format.formatCompactDate(at)} '
        '${format.formatTimeOfDay(TimeOfDay.fromDateTime(at), alwaysUse24HourFormat: MediaQuery.of(context).alwaysUse24HourFormat)}';
  }
  final value = detail['value'];
  return value is bool ? translate(value ? 'Yes' : 'No') : '${value ?? ''}';
}

/// One line whose value can be selected, nothing without a value.
class _Property extends StatelessWidget {
  final String name;
  final String value;
  final bool canCopy;

  const _Property(this.name, this.value, {this.canCopy = false});

  @override
  Widget build(BuildContext context) {
    if (value.isEmpty) return const SizedBox.shrink();
    return Row(
      children: [
        SizedBox(
          width: 150,
          child: Text(translate(name),
              style:
                  TextStyle(fontSize: 14, color: Theme.of(context).hintColor)),
        ),
        Expanded(
            child: SelectableText(value, style: const TextStyle(fontSize: 14))),
        if (canCopy) _CopyButton(value),
      ],
    );
  }
}
