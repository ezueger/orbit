import 'dart:convert';

import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:window_manager/window_manager.dart';

import '../../common.dart';
import '../../consts.dart';
import '../../desktop/widgets/material_mod_popup_menu.dart' as mod_menu;
import '../../desktop/widgets/popup_menu.dart';
import '../../models/device_tree_model.dart';
import '../../models/peer_model.dart';
import '../../models/peer_tab_model.dart';
import '../../models/platform_model.dart';
import '../formatter/id_formatter.dart';
import '../hbbs/hbbs.dart';
import 'peer_card.dart';
import 'peer_properties.dart';
import 'peer_state_switch.dart';
import 'peers_view.dart';
import 'resizable_side_panel.dart';

bool get _wanted =>
    (isDesktop || isWebDesktop) && peerCardUiType.value == PeerUiType.line;

/// Whether the accessible devices are shown in their folders. Every other view, and a server without folders,
/// has the list of device groups.
bool get showsDeviceTree =>
    _wanted && gFFI.groupModel.tree.places.value != null;

/// Whether it is still open which of the two it will be.
bool get awaitsDeviceTree => _wanted && !gFFI.groupModel.tree.asked.value;

class _Row {
  final DevicePlace place;
  final DeviceFolder? folder;
  final Peer? peer;
  final int count; // devices in it that are shown

  _Row(this.place, {this.folder, this.peer, this.count = 0});

  String get key => peer != null
      ? '${place.key}/${peer!.id}/${peer!.contact}'
      : folder?.id ?? place.key;
}

String _placeName(DevicePlace place) => place.key == DevicePlace.recent
    ? translate('Recent sessions')
    : place.key == DevicePlace.own
        ? translate('My devices')
        : '${translate('Team')} ${place.name}';

/// The devices of the account in their folders, with what is known about the selected one next to them.
class DeviceTree extends StatefulWidget {
  final EdgeInsets? menuPadding;

  const DeviceTree({super.key, this.menuPadding});

  @override
  State<DeviceTree> createState() => _DeviceTreeState();
}

class _DeviceTreeState extends State<DeviceTree> with WindowListener {
  static final _recent = DevicePlace.fromJson({'place': DevicePlace.recent});
  static final _search = TextEditingController();
  static String _selected = '';

  final _model = gFFI.groupModel.tree;
  final _collapsed = <String>{};
  // The place and the folder something is dragged over.
  (String, String)? _over;

  @override
  void initState() {
    super.initState();
    windowManager.addListener(this);
    bind.mainLoadRecentPeers();
    try {
      _collapsed.addAll(
          (jsonDecode(bind.getLocalFlutterOption(k: kOptionDeviceTreeCollapsed))
                  as List)
              .cast<String>());
    } catch (_) {}
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    super.dispose();
  }

  // Back from a session, it is among the recent ones.
  @override
  void onWindowFocus() => bind.mainLoadRecentPeers();

  void _toggle(String key) {
    setState(() {
      if (!_collapsed.remove(key)) _collapsed.add(key);
    });
    final known = {
      DevicePlace.recent,
      for (final place in _model.places.value ?? <DevicePlace>[]) ...[
        place.key,
        ...place.folders.map((e) => e.id)
      ]
    };
    bind.setLocalFlutterOption(
        k: kOptionDeviceTreeCollapsed,
        v: jsonEncode(_collapsed.where(known.contains).toList()));
  }

  @override
  Widget build(BuildContext context) {
    return ArrangedPeersView(
      peers: _model.peers,
      arrangement: (context, peers) => Obx(() {
        final places = _model.places.value ?? <DevicePlace>[];
        final rows = _rows(places, peers.peers, peerShowOnline.value);
        final selected =
            rows.firstWhereOrNull((e) => e.peer != null && e.key == _selected);
        return ResizablePanelRow(children: [
          Container(
            decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                    color: Theme.of(context).colorScheme.background)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [
                  Expanded(child: _buildSearch()),
                  // A search finds what is offline, too.
                  if (_search.text.trim().isEmpty)
                    const PeerStateSwitch().marginOnly(right: 6),
                ]),
                // NOT use Offstage to wrap LinearProgressIndicator
                peers.statesKnown || peers.peers.isEmpty
                    ? const SizedBox(height: 2)
                    : const LinearProgressIndicator(minHeight: 2),
                Expanded(child: _buildRows(places, rows, peers)),
                ManageOnlineLink(_model.manageUrl.value)
                    .marginSymmetric(horizontal: 6),
              ],
            ),
          ).resizable(kOptionDeviceTreeWidth, defaultWidth: 240),
          Expanded(
              child: selected == null
                  ? Center(
                      child: Text(
                      translate('Select a device to see its details.'),
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Theme.of(context).hintColor),
                    ))
                  : PeerDetails(
                      // Another name or place may be another answer.
                      key: ValueKey(
                          '${selected.key}/${selected.peer!.alias}/${selected.peer!.place}'),
                      peer: selected.peer!,
                      name: peerLineName(selected.peer!),
                      onChanged: () => gFFI.groupModel.pull(quiet: true),
                    )),
        ]);
      }),
    );
  }

  /// What is shown, from top to bottom.
  List<_Row> _rows(List<DevicePlace> places, List<Peer> peers, bool online) {
    final text = _search.text.trim().toLowerCase();
    final id = trimID(text);
    bool shown(Peer peer) => text.isEmpty
        ? peer.online || !online
        : [peer.alias, peer.hostname, peer.username]
                .any((e) => e.toLowerCase().contains(text)) ||
            peer.id.toLowerCase().contains(id);

    final rows = <_Row>[];
    for (final place in [_recent, ...places]) {
      final isRecent = place == _recent;
      // A search shows a device once.
      if (isRecent && text.isNotEmpty) continue;
      final inPlace = peers
          .where((e) =>
              e.place == place.key ||
              (place == places.firstOrNull &&
                  e.place != DevicePlace.recent &&
                  !places.any((known) => known.key == e.place)))
          .toList();
      if (isRecent && inPlace.isEmpty) continue;
      if (!isRecent) {
        inPlace.sort((a, b) => compareNames(peerLineName(a), peerLineName(b)));
      }

      final inside = <_Row>[];
      var count = 0;
      void add(DeviceFolder? folder, Iterable<Peer> all) {
        final whole = folder != null &&
            text.isNotEmpty &&
            folder.name.toLowerCase().contains(text);
        final list = all.where((e) => whole || shown(e)).toList();
        count += list.length;
        if (folder != null) {
          if (text.isNotEmpty && !whole && list.isEmpty) return;
          inside.add(_Row(place, folder: folder, count: list.length));
          if (text.isEmpty && _collapsed.contains(folder.id)) return;
        }
        inside.addAll(list.map((e) => _Row(place, folder: folder, peer: e)));
      }

      for (final folder in place.folders) {
        add(folder, inPlace.where((e) => e.folder == folder.id));
      }
      add(
          null,
          inPlace.where((peer) =>
              !place.folders.any((folder) => folder.id == peer.folder)));
      if (text.isNotEmpty && inside.isEmpty) continue;
      rows.add(_Row(place, count: count));
      if (text.isNotEmpty || !_collapsed.contains(place.key)) {
        rows.addAll(inside);
      }
    }
    return rows;
  }

  Widget _buildSearch() {
    return TextField(
      controller: _search,
      onChanged: (_) => setState(() {}),
      textAlignVertical: TextAlignVertical.center,
      style: const TextStyle(fontSize: 14),
      decoration: InputDecoration(
        filled: false,
        prefixIcon: Icon(Icons.search_rounded,
            size: 18, color: Theme.of(context).hintColor),
        prefixIconConstraints: const BoxConstraints(minWidth: 32, minHeight: 36),
        suffixIcon: _search.text.isEmpty
            ? null
            : IconButton(
                icon: const Icon(Icons.close, size: 16),
                tooltip: translate('Clear'),
                onPressed: () => setState(_search.clear)),
        suffixIconConstraints: const BoxConstraints(minWidth: 32, minHeight: 36),
        hintText: translate('Search'),
        hintStyle: const TextStyle(fontSize: 14),
        border: InputBorder.none,
        isDense: true,
      ),
    ).workaroundFreezeLinuxMint();
  }

  Widget _buildRows(List<DevicePlace> places, List<_Row> rows, Peers peers) {
    final String hint;
    if (_search.text.trim().isNotEmpty) {
      hint = rows.isEmpty ? 'Empty' : '';
    } else {
      hint = peerShowOnline.value &&
              peers.statesKnown &&
              peers.peers.isNotEmpty &&
              !peers.peers.any((e) => e.online)
          ? 'None of these devices is online.'
          : '';
    }
    return ListView.builder(
      itemExtent: kPeerLineHeight,
      itemCount: rows.length + (hint.isEmpty ? 0 : 1),
      itemBuilder: (context, index) {
        if (index == rows.length) {
          return Text(translate(hint),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 12, color: Theme.of(context).hintColor))
              .paddingOnly(left: 12, top: 5);
        }
        final row = rows[index];
        return row.place == _recent
            ? _buildRow(row)
            : _takesDrops(row, _buildRow(row));
      },
    );
  }

  Widget _buildRow(_Row row) {
    final peer = row.peer;
    final target =
        peer == null && _over == (row.place.key, row.folder?.id ?? '');
    final line = _TreeLine(
      key: ValueKey(row.key),
      // Folders are one step in, devices one step into what they are in.
      depth: (row.folder == null ? 0 : 1) + (peer == null ? 0 : 1),
      open: peer != null
          ? null
          : _search.text.trim().isNotEmpty || !_collapsed.contains(row.key),
      icon: _iconOf(row),
      text: peer != null
          ? peerLineName(peer)
          : row.folder?.name ?? _placeName(row.place),
      tooltip: peer == null
          ? ''
          : [formatID(peer.id), peer.hostname]
              .where((e) => e.isNotEmpty)
              .join('\n'),
      bold: peer == null && row.folder == null,
      color: peer == null ? null : peerLineColor(context, peer),
      count: row.count,
      highlighted: target || (peer != null && row.key == _selected),
      menuIcon: peer == null && row.folder == null
          ? Icons.add_rounded
          : Icons.more_vert_rounded,
      menuAlwaysShown: peer == null && row.folder == null,
      onMenu: row.place == _recent && peer == null
          ? null
          : (position) => _showMenu(row, position),
      onSelect: () =>
          peer == null ? _toggle(row.key) : setState(() => _selected = row.key),
      onOpen: peer == null
          ? null
          : () => connectInPeerTab(context, peer, PeerTabIndex.group),
    );
    if (peer == null || row.place == _recent) return line;
    return Draggable<Peer>(
      data: peer,
      dragAnchorStrategy: pointerDragAnchorStrategy,
      onDragEnd: (_) => _leave(),
      feedback: Material(
        borderRadius: BorderRadius.circular(4),
        elevation: 4,
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          peerLineIcon(context, peer),
          const SizedBox(width: 6),
          Text(peerLineName(peer), style: const TextStyle(fontSize: 13)),
        ]).paddingSymmetric(horizontal: 8, vertical: 4),
      ),
      child: line,
    );
  }

  Widget _iconOf(_Row row) {
    if (row.peer != null) {
      return row.peer!.contact.isNotEmpty
          ? Icon(Icons.contacts_outlined,
              size: 15, color: peerLineIconColor(context, row.peer!))
          : peerLineIcon(context, row.peer!);
    }
    final color = Theme.of(context).hintColor;
    if (row.folder != null) {
      return Icon(Icons.folder_rounded, size: 16, color: color);
    }
    return Icon(
        row.place == _recent
            ? Icons.history_rounded
            : row.place.key == DevicePlace.own
                ? Icons.person_rounded
                : Icons.cloud_rounded,
        size: 16,
        color: color);
  }

  // Moving

  void _leave() {
    if (_over != null && mounted) setState(() => _over = null);
  }

  /// Within its place everybody who sees it moves a device. Into another one means other people, that is for its owner.
  static bool _mayMove(Peer peer, String place, String folder) =>
      peer.place == place ? peer.folder != folder : peer.own;

  Widget _takesDrops(_Row row, Widget child) {
    final place = row.place.key;
    final folder = row.folder?.id ?? '';
    return DragTarget<Peer>(
      onWillAcceptWithDetails: (details) =>
          _mayMove(details.data, place, folder),
      onMove: (details) {
        if (_over != (place, folder) && _mayMove(details.data, place, folder)) {
          setState(() => _over = (place, folder));
        }
      },
      onLeave: (_) {
        if (_over == (place, folder)) _leave();
      },
      onAcceptWithDetails: (details) {
        _leave();
        _move(details.data, row.place, folder);
      },
      builder: (_, __, ___) => child,
    );
  }

  void _move(Peer peer, DevicePlace place, String folder) {
    Future<void> move() async {
      await _model.move(peer, place.key, folder);
      if (!mounted) return;
      // Where it is now is to be seen.
      for (final key in [place.key, folder]) {
        if (_collapsed.contains(key)) _toggle(key);
      }
      setState(() => _selected = _Row(place, peer: peer).key);
    }

    if (place.key == peer.place) {
      _try(move);
      return;
    }
    final share = place.key == DevicePlace.team;
    final contact = peer.contact.isNotEmpty;
    _confirm(
        translate(share ? 'Share with team' : 'Stop sharing with team'),
        '${peerLineName(peer)}\n\n${translate(share ? contact ? 'Every member of the team then sees this contact.' : 'Every member of the team can then open this device without a password.' : contact ? 'The other members of the team then no longer see this contact.' : 'The other members of the team can then no longer open this device. A running session ends.')}',
        move);
  }

  /// What somebody else has changed meanwhile is the usual reason for a refusal.
  Future<void> _try(Future<void> Function() action) async {
    try {
      await action();
    } catch (e) {
      showToast(translate(e is RequestException ? e.cause : e.toString()));
      gFFI.groupModel.pull(quiet: true);
    }
  }

  // Menus

  MenuEntryButton<String> _action(String text, VoidCallback proc,
          {bool enabled = true}) =>
      MenuEntryButton<String>(
        childBuilder: (style) => Text(text, style: style),
        proc: proc,
        padding: widget.menuPadding,
        enabled: enabled.obs,
        dismissOnClicked: true,
      );

  Future<void> _showMenu(_Row row, Offset position) async {
    final peer = row.peer;
    if (peer != null) {
      setState(() => _selected = row.key);
      await MyGroupPeerCard(peer: peer, menuPadding: widget.menuPadding)
          .showMenuAt(context, position, [
        if (row.place != _recent) _moveMenu(peer),
        if (peer.contact.isNotEmpty) ...[
          _action(translate('Rename'), () => _contactDialog(row, peer)),
          _action(
              translate('Delete'),
              () => _confirm(
                  translate('Delete'),
                  peerLineName(peer),
                  () => _model
                      .change('contact/delete', {'contact': peer.contact}))),
        ],
      ]);
      return;
    }
    final folder = row.folder;
    final entries = <MenuEntryBase<String>>[
      if (folder == null)
        _action(translate('Create Folder'), () => _folderDialog(row.place)),
      _action(translate('Add contact'), () => _contactDialog(row)),
      if (folder != null)
        _action(translate('Rename'),
            () => _folderDialog(row.place, folder: folder)),
      if (folder?.mayDelete == true)
        _action(
            translate('Delete'),
            () => _confirm(
                translate('Delete'),
                '${folder!.name}\n\n${translate('The devices in this folder are kept.')}',
                () => _model.change('folder/delete', {'folder': folder.id}))),
    ];
    await mod_menu.showMenu(
      context: context,
      position: RelativeRect.fromLTRB(
          position.dx, position.dy, position.dx, position.dy),
      items: entries
          .expand((e) => e.build(
              context,
              const MenuConfig(
                  commonColor: CustomPopupMenuTheme.commonColor,
                  height: CustomPopupMenuTheme.height,
                  dividerHeight: CustomPopupMenuTheme.dividerHeight)))
          .toList(),
      elevation: 8,
    );
  }

  /// The same as dragging.
  MenuEntryBase<String> _moveMenu(Peer peer) {
    final places = (_model.places.value ?? <DevicePlace>[])
        .where((e) => e.key == peer.place || peer.own);
    return MenuEntrySubMenu<String>(
      text: translate('Move to'),
      padding: widget.menuPadding,
      entries: [
        for (final place in places) ...[
          if (place != places.first) MenuEntryDivider<String>(),
          _action(
              place.key == peer.place
                  ? translate('No folder')
                  : _placeName(place),
              () => _move(peer, place, ''),
              enabled: _mayMove(peer, place.key, '')),
          for (final folder in place.folders)
            _action(folder.name, () => _move(peer, place, folder.id),
                enabled: _mayMove(peer, place.key, folder.id)),
        ],
      ],
    );
  }

  // Dialogs

  void _confirm(String title, String text, Future<void> Function() action) {
    gFFI.dialogManager.show((setState, close, context) {
      submit() {
        close();
        _try(action);
      }

      return CustomAlertDialog(
        title: Text(title),
        content: Text(text),
        actions: [
          dialogButton('Cancel', onPressed: close, isOutline: true),
          dialogButton('OK', onPressed: submit),
        ],
        onSubmit: submit,
        onCancel: close,
      );
    });
  }

  void _folderDialog(DevicePlace place, {DeviceFolder? folder}) =>
      _nameDialog(translate(folder == null ? 'Create Folder' : 'Rename'),
          name: folder?.name ?? '',
          save: (_, name) => _model.change('folder/save', {
                if (folder == null) 'place': place.key else 'folder': folder.id,
                'name': name,
              }));

  void _contactDialog(_Row row, [Peer? contact]) =>
      _nameDialog(translate(contact == null ? 'Add contact' : 'Rename'),
          name: contact?.alias ?? '',
          id: contact?.id,
          askId: contact == null,
          save: (id, name) => _model.change('contact/save', {
                if (contact != null) 'contact': contact.contact,
                'place': row.place.key,
                'folder': contact?.folder ?? row.folder?.id ?? '',
                'id': id,
                'name': name,
              }));

  void _nameDialog(String title,
      {required String name,
      String? id,
      bool askId = false,
      required Future<void> Function(String id, String name) save}) {
    final idController = IDTextEditingController(text: id ?? '');
    final nameController = TextEditingController(text: name);
    final busy = false.obs;
    final error = ''.obs;
    // A contact may do without a name.
    final needsName = id == null && !askId;

    gFFI.dialogManager.show((setState, close, context) {
      Future<void> submit() async {
        final newName = nameController.text.trim();
        if (busy.value ||
            (askId && idController.id.isEmpty) ||
            (needsName && newName.isEmpty)) return;
        busy.value = true;
        error.value = '';
        try {
          await save(idController.id, newName);
          close();
        } catch (e) {
          error.value = e is RequestException ? e.cause : e.toString();
        } finally {
          busy.value = false;
        }
      }

      return CustomAlertDialog(
        title: Text(title),
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (askId)
              TextField(
                autofocus: true,
                controller: idController,
                inputFormatters: [IDTextInputFormatter()],
                decoration: InputDecoration(labelText: translate('ID')),
              ).workaroundFreezeLinuxMint().marginOnly(bottom: 8),
            TextField(
              autofocus: !askId,
              controller: nameController,
              // The server keeps no more of it.
              inputFormatters: [LengthLimitingTextInputFormatter(100)],
              decoration: InputDecoration(labelText: translate('Name')),
            ).workaroundFreezeLinuxMint(),
            Obx(() => error.isEmpty
                ? const Offstage()
                : SelectableText(translate(error.value),
                        style: const TextStyle(color: Colors.red))
                    .marginOnly(top: 8)),
            // NOT use Offstage to wrap LinearProgressIndicator
            Obx(() => busy.value
                ? const LinearProgressIndicator().marginOnly(top: 8)
                : const SizedBox.shrink()),
          ],
        ),
        actions: [
          dialogButton('Cancel', onPressed: close, isOutline: true),
          dialogButton('OK', onPressed: submit),
        ],
        onSubmit: submit,
        onCancel: close,
      );
    });
  }
}

/// One line of the tree.
class _TreeLine extends StatefulWidget {
  final int depth;
  final bool? open; // null if there is nothing to open
  final Widget icon;
  final String text;
  final String tooltip;
  final bool bold;
  final Color? color;
  final int count;
  final bool highlighted;
  final IconData menuIcon;
  final bool menuAlwaysShown;
  final void Function(Offset position)? onMenu;
  final VoidCallback onSelect;
  final VoidCallback? onOpen;

  const _TreeLine({
    super.key,
    required this.depth,
    required this.open,
    required this.icon,
    required this.text,
    required this.tooltip,
    required this.bold,
    required this.color,
    required this.count,
    required this.highlighted,
    required this.menuIcon,
    required this.menuAlwaysShown,
    required this.onMenu,
    required this.onSelect,
    required this.onOpen,
  });

  @override
  State<_TreeLine> createState() => _TreeLineState();
}

class _TreeLineState extends State<_TreeLine> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final grey = theme.hintColor;
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: Listener(
        onPointerDown: (e) {
          if (e.buttons == kSecondaryMouseButton) {
            widget.onMenu?.call(e.position);
          } else if (widget.onOpen != null) {
            // Not with the tap: that waits for a second one.
            widget.onSelect();
          }
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onOpen == null ? widget.onSelect : null,
          onDoubleTap: widget.onOpen,
          child: Container(
            color: widget.highlighted
                ? kPeerLineAccent.withOpacity(0.25)
                : _hover
                    ? MyTheme.color(context).highlight
                    : null,
            // On the right is the scrollbar, it would take the clicks.
            padding: EdgeInsets.only(left: 4 + widget.depth * 12, right: 14),
            child: Row(children: [
              SizedBox(
                  width: 16,
                  child: widget.open == null
                      ? null
                      : Icon(
                          widget.open!
                              ? Icons.keyboard_arrow_down_rounded
                              : Icons.keyboard_arrow_right_rounded,
                          size: 16,
                          color: grey)),
              widget.icon,
              const SizedBox(width: 6),
              Expanded(
                child: Tooltip(
                  message: widget.tooltip,
                  waitDuration: const Duration(seconds: 1),
                  child: Text(
                    widget.text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      color: widget.color ?? theme.textTheme.titleLarge?.color,
                      fontWeight: widget.bold ? FontWeight.w600 : null,
                    ),
                  ),
                ),
              ),
              if (widget.count > 0)
                Text('${widget.count}',
                        style: TextStyle(fontSize: 11, color: grey))
                    .marginSymmetric(horizontal: 6),
              if (widget.onMenu != null && (_hover || widget.menuAlwaysShown))
                Builder(
                  builder: (context) => InkWell(
                    borderRadius: BorderRadius.circular(4),
                    onTap: () {
                      final box = context.findRenderObject() as RenderBox;
                      widget.onMenu!(
                          box.localToGlobal(box.size.bottomLeft(Offset.zero)));
                    },
                    child: Icon(widget.menuIcon, size: 18, color: grey)
                        .paddingSymmetric(horizontal: 4, vertical: 4),
                  ),
                ),
            ]),
          ),
        ),
      ),
    );
  }
}
