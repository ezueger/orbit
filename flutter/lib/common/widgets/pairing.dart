import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/dialog.dart';
import 'package:flutter_hbb/common/widgets/login.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:get/get.dart';

/// Asks whether to end the pairing of this device, and does it.
void endPairingDialog(VoidCallback onEnded) {
  CommonConfirmDialog(gFFI.dialogManager, translate('pairing_end_tip'),
      () async {
    await bind.mainSetCommon(key: 'release-pairing', value: '');
    onEnded();
  });
}

/// Asks whether to pair the device this program runs on with the account that is signed in, and
/// does it.
Future<void> pairThisDeviceDialog(VoidCallback onPaired) async {
  final dialogManager = gFFI.dialogManager;
  const waiting = 'pairing-here-waiting';
  Future<String> ask(String key) async {
    dialogManager.showLoading('Waiting', tag: waiting, showCancel: false);
    try {
      return await bind.mainGetCommon(key: key);
    } finally {
      dialogManager.dismissByTag(waiting);
    }
  }

  failed(String error) =>
      dialogManager.show((setState, close, context) => CustomAlertDialog(
            title: null,
            content: msgboxContent('custom-error', 'Pairing', error),
            actions: [dialogButton('OK', onPressed: close)],
            onSubmit: close,
            onCancel: close,
          ));

  var start = jsonDecode(await ask('pair-here-start'));
  if (start['code'] == 'unauthenticated') {
    // Not signed in, or not any more.
    if (await loginDialog() != true) return;
    start = jsonDecode(await ask('pair-here-start'));
  }
  if (start['error'] != null) {
    failed(start['error']);
    return;
  }
  final renew = start['renew'] == true;
  final String team = renew ? '' : start['team'] ?? '';
  final shareWithTeam = true.obs;

  dialogManager.show((setState, close, context) {
    pair() async {
      close();
      final error = await ask(team.isNotEmpty && shareWithTeam.value
          ? 'pair-here-and-share'
          : 'pair-here');
      onPaired();
      if (error.isEmpty) {
        showToast(translate('pairing_done_tip'));
      } else {
        failed(error);
      }
    }

    return CustomAlertDialog(
      title: null,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          msgboxContent('pairing-offer', 'Pairing',
              renew ? 'pairing_renew_tip' : 'pairing_here_tip'),
          Text('${translate('Account')}: ${gFFI.userModel.accountLabelWithHandle}')
              .marginOnly(top: 8),
          if (team.isNotEmpty)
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
        dialogButton('Pair', onPressed: pair),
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
          msgboxContent(type, 'Pairing', text),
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
                dialogButton('Pair', onPressed: pair),
              ],
            ],
      // Enter does not pair: it may have been meant for the remote device.
      onSubmit: keyChanged ? disconnect : null,
      onCancel: keyChanged ? disconnect : close,
    );
  });
}
