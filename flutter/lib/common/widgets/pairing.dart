import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/dialog.dart';
import 'package:flutter_hbb/common/widgets/login.dart';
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

/// Grants an account easy access to the device this program runs on, after a yes. Whoever is not
/// signed in signs in for this step only: the device may be somebody else's, and an account that
/// stays there opens other devices.
Future<void> pairThisDeviceDialog(VoidCallback onPaired) async {
  final userModel = gFFI.userModel;
  Future<bool> signIn() async {
    await UserModel.beginTemporarySignIn();
    return await loginDialog() == true;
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
    final answer =
        await _askToPairThisDevice(start['renew'] == true, start['team'] ?? '');
    if (answer == null) return;
    final result = jsonDecode(await _askServer(answer));
    onPaired();
    if (result['error'] != null) {
      _showPairingResult('custom-error', result['error']);
    } else if (result['pending'] != null) {
      // Somebody has to agree first. The device hears of it with a heartbeat.
      _showPairingResult('custom-info', result['pending']);
    } else {
      showToast(translate('pairing_done_tip'));
    }
  } finally {
    await userModel.endTemporarySignIn();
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

/// What to ask the server for, null for a no.
Future<String?> _askToPairThisDevice(bool renew, String team) {
  final canShare = !renew && team.isNotEmpty;
  final shareWithTeam = true.obs;
  return gFFI.dialogManager.show<String>((setState, close, context) {
    pair() => close(
        canShare && shareWithTeam.value ? 'pair-here-and-share' : 'pair-here');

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
          if (canShare)
            Obx(() => CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: Text('${translate('Share with team')}: $team'),
                  value: shareWithTeam.value,
                  onChanged: (v) => shareWithTeam.value = v ?? false,
                )),
        ],
      ),
      actions: [
        dialogButton('Cancel', onPressed: close, isOutline: true),
        dialogButton('Grant easy access', onPressed: pair),
      ],
      // Enter does not pair: who becomes the owner is worth a click.
      onCancel: close,
    );
  });
}

/// Asks what a session wants to know about the pairing of the device at the other end. [team] is
/// the team of the user, empty without one.
void showPairingDialog(SessionID sessionId, String type, String team,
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
  final shareWithTeam = true.obs;

  dialogManager.show(tag: '$sessionId-$type', (setState, close, context) {
    answer(String value) {
      close();
      unawaited(bind.sessionSetCommon(
          sessionId: sessionId, key: 'pairing', value: value));
    }

    disconnect() {
      close();
      closeConnection();
    }

    pair() => answer(offer && team.isNotEmpty && shareWithTeam.value
        ? 'pair-and-share'
        : 'pair');

    return CustomAlertDialog(
      title: null,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          msgboxContent(type, 'Easy access', text),
          if (offer && team.isNotEmpty)
            Obx(() => CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: Text('${translate('Share with team')}: $team'),
                  value: shareWithTeam.value,
                  onChanged: (v) => shareWithTeam.value = v ?? false,
                )),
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
                dialogButton('Grant easy access', onPressed: pair),
              ],
            ],
      // Enter does not pair: it may have been meant for the remote device.
      onSubmit: keyChanged ? disconnect : null,
      onCancel: keyChanged ? disconnect : close,
    );
  });
}
