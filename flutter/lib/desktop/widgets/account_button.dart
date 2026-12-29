import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:url_launcher/url_launcher_string.dart';

import '../../common.dart';
import '../../common/widgets/login.dart';
import '../../models/user_model.dart';
import 'tabbar_widget.dart';

/// Who is signed in, with a menu for the account. Without one it opens the sign-in.
class AccountButton extends StatefulWidget {
  const AccountButton({super.key});

  @override
  State<AccountButton> createState() => _AccountButtonState();
}

class _AccountButtonState extends State<AccountButton> {
  final _block = false.obs;

  @override
  Widget build(BuildContext context) {
    // As the home page: not for somebody who controls this device.
    return buildRemoteBlock(
      block: _block,
      mask: false,
      use: canBeBlocked,
      child: Obx(() {
        final user = gFFI.userModel;
        final signedIn = user.isLogin && !UserModel.isTemporarySignIn;
        final reachable = user.networkError.value.isEmpty;
        return Stack(children: [
          ActionIcon(
            message: signedIn ? user.displayNameOrUserName : 'Login',
            icon: signedIn ? Icons.person_rounded : Icons.person_outline,
            iconSize: 18,
            onTap: signedIn ? _showMenu : loginDialog,
          ),
          if (signedIn)
            Positioned(
              right: 4,
              bottom: 4,
              child: IgnorePointer(
                child: Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: reachable
                        ? const Color.fromARGB(255, 50, 190, 166)
                        : MyTheme.darkGray,
                  ),
                ),
              ),
            ),
        ]);
      }),
    );
  }

  void _showMenu() {
    final button = context.findRenderObject() as RenderBox;
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox;
    final corner = button.localToGlobal(button.size.bottomRight(Offset.zero),
        ancestor: overlay);
    final user = gFFI.userModel;
    final theme = Theme.of(context);
    final name = user.displayNameOrUserName;
    final small = TextStyle(fontSize: 12, color: theme.hintColor);

    PopupMenuItem<VoidCallback> action(
            String text, IconData icon, VoidCallback run) =>
        PopupMenuItem(
          value: run,
          height: 36,
          child: Row(children: [
            Icon(icon, size: 16, color: theme.hintColor),
            const SizedBox(width: 10),
            Text(translate(text), style: const TextStyle(fontSize: 14)),
          ]),
        );

    showMenu<VoidCallback>(
      context: context,
      position: RelativeRect.fromLTRB(
          corner.dx, corner.dy, overlay.size.width - corner.dx, 0),
      constraints: const BoxConstraints(minWidth: 220, maxWidth: 320),
      items: [
        PopupMenuItem(
          enabled: false,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: theme.textTheme.titleLarge?.color)),
              if (user.userName.value != name)
                Text(user.userName.value,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: small),
              if (user.plan.value.isNotEmpty)
                Text('${translate('Plan')}: ${user.plan.value}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: small)
                    .marginOnly(top: 6),
            ],
          ).marginSymmetric(vertical: 6),
        ),
        const PopupMenuDivider(height: 8),
        // The address comes from the server, so only `https`.
        if (user.profileUrl.value.startsWith('https://'))
          action('Profile', Icons.open_in_new_rounded,
              () => launchUrlString(user.profileUrl.value)),
        action('Logout', Icons.logout_rounded, logOutConfirmDialog),
      ],
    ).then((run) => run?.call());
  }
}
