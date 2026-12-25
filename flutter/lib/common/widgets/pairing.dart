import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/dialog.dart';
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
