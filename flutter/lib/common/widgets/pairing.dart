import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/common/widgets/dialog.dart';
import 'package:flutter_hbb/common/widgets/login.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/user_model.dart';
import 'package:get/get.dart';

/// Asks whether to end the pairing of this device, and does it.
void endPairingDialog(VoidCallback onEnded) {
  CommonConfirmDialog(gFFI.dialogManager, translate('pairing_end_tip'),
      () async {
    final refusal = await bind.mainGetCommon(key: 'release-pairing');
    onEnded();
    if (refusal.isNotEmpty) _showPairingResult('custom-error', refusal);
  });
}

var _pairingThisDevice = false;

/// Grants an account easy access to the device this program runs on, after a yes. Whoever is not
/// signed in signs in for this step only: the device may be somebody else's, and an account that
/// stays there opens other devices.
Future<void> pairThisDeviceDialog(VoidCallback onPaired) async {
  // The end of one sign-in must not meet the beginning of the next.
  if (_pairingThisDevice) return;
  _pairingThisDevice = true;
  final userModel = gFFI.userModel;
  Future<bool> signIn() async {
    await UserModel.beginTemporarySignIn();
    return await signInWithBrowser();
  }

  try {
    if (!userModel.isLogin && !await signIn()) return;
    var start = jsonDecode(await _askServer('pair-here-start'));
    if (start['code'] == 'unauthenticated') {
      // Not signed in any more.
      if (!await signIn()) return;
      start = jsonDecode(await _askServer('pair-here-start'));
    }
    if (start['error'] != null) {
      _showPairingResult('custom-error', start['error']);
      return;
    }
    final choice = await _askToPairThisDevice(
        start['renew'] == true, start['team'] ?? '', start['name'] ?? '');
    if (choice == null) return;
    final result =
        jsonDecode(await _askServer('pair-here:${jsonEncode(choice)}'));
    onPaired();
    if (result['error'] != null) {
      _showPairingResult('custom-error', result['error']);
    } else if (result['pending'] != null) {
      // Somebody has to agree first. The device hears of it with a heartbeat.
      _showPairingResult('custom-info', result['pending']);
    } else {
      showToast(translate('pairing_done_tip'));
    }
  } on RequestException catch (e) {
    _showPairingResult('custom-error', e.cause);
  } finally {
    try {
      await userModel.endTemporarySignIn();
    } finally {
      _pairingThisDevice = false;
    }
  }
}

Future<String> _askServer(String key) async {
  final dialogManager = gFFI.dialogManager;
  const waiting = 'pairing-here-waiting';
  dialogManager.showLoading('Waiting', tag: waiting, showCancel: false);
  try {
    return await bind.mainGetCommon(key: key);
  } finally {
    dialogManager.dismissByTag(waiting);
  }
}

void _showPairingResult(String type, String text) {
  gFFI.dialogManager.show((setState, close, context) => CustomAlertDialog(
        title: null,
        content: msgboxContent(type, 'Easy access', text),
        actions: [dialogButton('OK', onPressed: close)],
        onSubmit: close,
        onCancel: close,
      ));
}

/// How a device is to be paired: its name, which nobody gets around, and whether the team of the
/// account may open it too. A device that is only paired again keeps both.
class _PairingChoice {
  final bool renew;
  final String team;
  final RxString name;
  final shareWithTeam = true.obs;

  _PairingChoice(
      {required this.renew, required this.team, required String name})
      : name = name.trim().obs;

  bool get _canShare => !renew && team.isNotEmpty;

  Map<String, dynamic> toJson() => {
        'share_with_team': _canShare && shareWithTeam.value,
        if (!renew) 'name': name.value,
      };

  List<Widget> fields({required bool autofocus}) => [
        if (renew && name.isNotEmpty)
          Text('${translate('Name')}: $name').marginOnly(top: 8),
        if (!renew)
          TextFormField(
            initialValue: name.value,
            autofocus: autofocus,
            decoration: InputDecoration(
                labelText: translate('Name'),
                helperText: translate('pairing_name_tip'),
                helperMaxLines: 3),
            // The server keeps no more of it.
            inputFormatters: [LengthLimitingTextInputFormatter(100)],
            onChanged: (value) => name.value = value.trim(),
          ).workaroundFreezeLinuxMint().marginOnly(top: 8),
        if (_canShare)
          Obx(() => CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                controlAffinity: ListTileControlAffinity.leading,
                title: Text('${translate('Share with team')}: $team'),
                value: shareWithTeam.value,
                onChanged: (v) => shareWithTeam.value = v ?? false,
              )),
      ];

  Widget button(VoidCallback pair) => Obx(() => dialogButton(
      'Grant easy access',
      // `Obx` has to read the name in any case.
      onPressed: name.isNotEmpty || renew ? pair : null));
}

/// How to pair this device, null for a no.
Future<_PairingChoice?> _askToPairThisDevice(
    bool renew, String team, String name) {
  final choice = _PairingChoice(renew: renew, team: team, name: name);
  return gFFI.dialogManager.show<_PairingChoice>((setState, close, context) {
    return CustomAlertDialog(
      title: null,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          msgboxContent('pairing-offer', 'Easy access',
              renew ? 'pairing_renew_tip' : 'pairing_here_tip'),
          Text('${translate('Account')}: ${gFFI.userModel.accountLabelWithHandle}')
              .marginOnly(top: 8),
          ...choice.fields(autofocus: true),
        ],
      ),
      actions: [
        dialogButton('Cancel', onPressed: close, isOutline: true),
        choice.button(() => close(choice)),
      ],
      // Enter does not pair: who becomes the owner is worth a click.
      onCancel: close,
    );
  });
}

/// Asks what a session wants to know about the pairing of the device at the other end. [offered] is
/// JSON with the team of the user and the name to begin with, empty if nothing can be paired.
void showPairingDialog(SessionID sessionId, String type, String offered,
    OverlayDialogManager dialogManager) {
  final keyChanged = type == 'pairing-key-changed';
  final offer = type == 'pairing-offer';
  final signIn = type == 'pairing-sign-in';
  final text = keyChanged
      ? 'pairing_key_changed_tip'
      : offer
          ? 'pairing_offer_tip'
          : signIn
              ? 'pairing_sign_in_tip'
              : 'pairing_renew_tip';
  final details = offered.isEmpty ? {} : jsonDecode(offered);
  final choice = _PairingChoice(
      renew: !offer, team: details['team'] ?? '', name: details['name'] ?? '');

  dialogManager.show(tag: '$sessionId-$type', (setState, close, context) {
    Future<void> answer(dynamic value) async {
      close();
      await bind.sessionSetCommon(
          sessionId: sessionId, key: 'pairing', value: jsonEncode(value));
    }

    disconnect() {
      close();
      closeConnection();
    }

    return CustomAlertDialog(
      title: null,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          msgboxContent(type, 'Easy access', text),
          // What is being typed is meant for the remote device until the user clicks here.
          if (!keyChanged && !signIn) ...choice.fields(autofocus: false),
        ],
      ),
      actions: keyChanged
          ? [
              dialogButton('Continue',
                  onPressed: () => answer('accept-new-key'), isOutline: true),
              dialogButton('Disconnect', onPressed: disconnect),
            ]
          : [
              if (offer || signIn)
                dialogButton("Don't ask again for this device",
                    onPressed: () => answer('do-not-ask-again'),
                    isOutline: true),
              if (signIn)
                dialogButton('OK', onPressed: close)
              else ...[
                dialogButton('Later', onPressed: close, isOutline: true),
                choice.button(() async {
                  await answer({'pair': choice});
                  DesktopTab.refreshLabels();
                }),
              ],
            ],
      // Enter does not pair: it may have been meant for the remote device.
      onSubmit: keyChanged ? disconnect : null,
      onCancel: keyChanged ? disconnect : close,
    );
  });
}
