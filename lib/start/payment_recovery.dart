import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Payment confirmation with recovery — shared by every Razorpay flow
// (registration fee, listing fee, buy-access fee).
//
// THE PROBLEM IT SOLVES: after Razorpay's checkout succeeds the user HAS
// PAID. If the follow-up verify call then hits a flaky network, the old code
// showed a failure screen — even though the money was taken and the server
// (via the Razorpay webhook) was about to grant access anyway.
//
// WHAT IT DOES INSTEAD:
//   1. Call the verify function. Retry a couple of times if the failure looks
//      temporary (network, timeout, server hiccup, "not captured yet").
//   2. If it still hasn't confirmed, WAIT for the server to finish on its own:
//      the webhook writes paymentLedger/{paymentId} with a `fulfilledAt` once
//      it has granted access, and we listen for exactly that.
//   3. Only if neither happens do we tell the user "payment received, still
//      confirming" — never "failed" — and ask them NOT to pay again.
//
// A definitive "no" from the server (wrong account, wrong amount, bad
// signature, unknown payment) is reported immediately as `rejected` — those
// are never retried or waited on.
// ─────────────────────────────────────────────────────────────────────────────

enum PaymentConfirmOutcome {
  /// Server confirmed — safe to show success / continue.
  confirmed,

  /// Server definitively refused this payment ([PaymentConfirmResult.code]).
  rejected,

  /// Couldn't confirm in time. The payment was taken; the webhook may still
  /// grant it. Show [PaymentPendingPage], not an error.
  pending,
}

class PaymentConfirmResult {
  final PaymentConfirmOutcome outcome;

  /// Firebase Functions error code when [outcome] is `rejected`.
  final String code;

  const PaymentConfirmResult(this.outcome, {this.code = ''});
}

// Codes where retrying or waiting can't change the answer.
const Set<String> _definitiveCodes = {
  'permission-denied',
  'not-found',
  'invalid-argument',
  'unauthenticated',
};

/// Calls [callableName] (e.g. `verifyPayment`) with [payload]; see the header
/// comment for the retry → wait-for-webhook → pending behaviour.
///
/// [paymentId] is Razorpay's payment id (used to find the ledger row).
Future<PaymentConfirmResult> confirmPaymentWithRecovery({
  required String callableName,
  required Map<String, dynamic> payload,
  required String paymentId,
  Duration verifyTimeout = const Duration(seconds: 15),
  Duration webhookWait = const Duration(seconds: 45),
}) async {
  const retryDelays = [Duration(seconds: 2), Duration(seconds: 5)];

  for (var attempt = 0;; attempt++) {
    try {
      final result = await FirebaseFunctions.instance
          .httpsCallable(callableName)
          .call(payload)
          .timeout(verifyTimeout);
      if ((result.data as Map)['verified'] == true) {
        return const PaymentConfirmResult(PaymentConfirmOutcome.confirmed);
      }
      // Server answered but didn't confirm → treat like a temporary failure.
    } on FirebaseFunctionsException catch (e) {
      debugPrint('$callableName: ${e.code} ${e.message}');
      if (_definitiveCodes.contains(e.code)) {
        return PaymentConfirmResult(PaymentConfirmOutcome.rejected, code: e.code);
      }
      // unavailable / internal / deadline-exceeded / failed-precondition
      // ("not captured yet") → retry below.
    } catch (e) {
      debugPrint('$callableName call error: $e'); // timeout / network → retry
    }

    if (attempt >= retryDelays.length) break;
    await Future.delayed(retryDelays[attempt]);
  }

  // The verify call never got through. The webhook may still have confirmed
  // the payment server-side — give it a little while.
  final granted = await _waitForLedger(paymentId, webhookWait);
  return PaymentConfirmResult(
    granted ? PaymentConfirmOutcome.confirmed : PaymentConfirmOutcome.pending,
  );
}

/// Resolves true once `paymentLedger` has a fulfilled row for this payment
/// (and this user), false on timeout / error / signed-out.
///
/// Uses a QUERY rather than a single-document listener on purpose: the rules
/// let an owner read rows where `uid == their uid`, and a document listener
/// on a row that doesn't exist yet would be evaluated against a missing
/// `resource` and rejected before the webhook ever creates it.
Future<bool> _waitForLedger(String paymentId, Duration timeout) async {
  final uid = FirebaseAuth.instance.currentUser?.uid;
  if (uid == null || paymentId.isEmpty || paymentId == 'unknown') return false;

  final done = Completer<bool>();
  late final StreamSubscription<QuerySnapshot<Map<String, dynamic>>> sub;
  sub = FirebaseFirestore.instance
      .collection('paymentLedger')
      .where('uid', isEqualTo: uid)
      .where('paymentId', isEqualTo: paymentId)
      .limit(1)
      .snapshots()
      .listen(
        (snap) {
      if (snap.docs.isNotEmpty &&
          snap.docs.first.data()['fulfilledAt'] != null &&
          !done.isCompleted) {
        done.complete(true);
      }
    },
    onError: (_) {
      if (!done.isCompleted) done.complete(false);
    },
  );
  final timer = Timer(timeout, () {
    if (!done.isCompleted) done.complete(false);
  });

  try {
    return await done.future;
  } finally {
    timer.cancel();
    await sub.cancel();
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// PaymentPendingPage — "we have your money, still confirming".
//
// Deliberately NOT the failure page: nothing failed, and its "Try again"
// button would invite a second payment.
// ─────────────────────────────────────────────────────────────────────────────
class PaymentPendingPage extends StatelessWidget {
  final String paymentId;

  /// What this payment was for, e.g. "your lifetime access".
  final String message;

  /// Called when the user taps Done — typically pops back to where they were.
  final VoidCallback onDone;

  const PaymentPendingPage({
    super.key,
    required this.paymentId,
    required this.onDone,
    this.message =
    'Your payment is being confirmed. This usually takes under a minute and '
        'happens automatically.',
  });

  static const Color _purple = Color(0xFF6A1B9A);

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) onDone();
      },
      child: Scaffold(
        backgroundColor: const Color(0xFFF7F4FB),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: Padding(
                padding: const EdgeInsets.all(28),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 84,
                      height: 84,
                      decoration: BoxDecoration(
                        color: _purple.withOpacity(0.10),
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(Icons.hourglass_top_rounded,
                          color: _purple, size: 42),
                    ),
                    const SizedBox(height: 24),
                    const Text(
                      'Payment received',
                      style: TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.w800,
                          color: Color(0xFF1A1A2E),
                          letterSpacing: -0.4),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      message,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                          fontSize: 14.5,
                          height: 1.45,
                          color: Color(0xFF555566)),
                    ),
                    const SizedBox(height: 14),
                    const Text(
                      "Please don't pay again.",
                      style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFF1A1A2E)),
                    ),
                    const SizedBox(height: 18),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 14, vertical: 10),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: Colors.grey.shade200),
                      ),
                      child: SelectableText(
                        'Payment ID: $paymentId',
                        style: const TextStyle(
                            fontSize: 12.5, color: Color(0xFF555566)),
                      ),
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      'Keep this ID if you need to contact support.',
                      style: TextStyle(fontSize: 11.5, color: Color(0xFF9999AA)),
                    ),
                    const SizedBox(height: 26),
                    SizedBox(
                      width: double.infinity,
                      height: 52,
                      child: ElevatedButton(
                        onPressed: onDone,
                        style: ElevatedButton.styleFrom(
                          backgroundColor: _purple,
                          foregroundColor: Colors.white,
                          elevation: 0,
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(14)),
                        ),
                        child: const Text('Done',
                            style: TextStyle(
                                fontSize: 15.5, fontWeight: FontWeight.w700)),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}