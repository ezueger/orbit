import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../../common.dart';
import 'peer_card.dart' show PeerUiType, getOnline, peerCardUiType;

/// Which peers all the lists show: those that are online, or the others. With one line for a peer the others are
/// shown in grey between them. It is not saved, so every start begins with those that are online.
final peerShowOnline = true.obs;

class PeerStateSwitch extends StatelessWidget {
  /// Only the dot of the chosen side, for a narrow screen. A tap switches over.
  final bool compact;

  const PeerStateSwitch({super.key, this.compact = false});

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      final online = peerShowOnline.value;
      if (compact) {
        return InkWell(
            onTap: () => peerShowOnline.value = !online,
            child: getOnline(0, online).paddingSymmetric(horizontal: 11));
      }
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _side(context, true, online),
          _side(context, false, !online),
        ],
      );
    });
  }

  Widget _side(BuildContext context, bool online, bool selected) {
    final theme = Theme.of(context);
    final line = peerCardUiType.value == PeerUiType.line;
    return Semantics(
      button: true,
      selected: selected,
      child: InkWell(
        borderRadius: BorderRadius.circular(6),
        onTap: () => peerShowOnline.value = online,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          decoration: BoxDecoration(
            color: selected ? theme.colorScheme.background : null,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!line) getOnline(6, online),
              Text(
                translate(online
                    ? 'Online'
                    : line
                        ? 'All'
                        : 'Offline'),
                style: TextStyle(
                  fontSize: 12,
                  color: selected
                      ? theme.textTheme.titleLarge?.color
                      : theme.hintColor,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
