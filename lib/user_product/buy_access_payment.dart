import 'package:amoeba/start/payment_fail.dart';
import 'package:amoeba/start/payment_processing.dart';
import 'package:amoeba/start/payment_recovery.dart';
import 'package:amoeba/start/payment_success.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_remote_config/firebase_remote_config.dart';
import 'package:flutter/material.dart';
import 'package:razorpay_flutter/razorpay_flutter.dart';

// ─────────────────────────────────────────────────────────────────────────────
// BuyAccessPaymentPage
//
// Shown when a user taps "I Don't Have a Product, but I Can Buy It" and has
// NOT yet paid the one-time lifetime access fee. Users who already have
// `hasLifetimeListingAccess` on their user doc never see this page — the
// caller (product_lists.dart) checks that first and goes straight to sending
// the buy request.
//
// This deliberately reuses the existing lifetime-fee backend instead of adding
// a new one: createListingOrder('lifetime') creates the order and
// verifyListingPayment('lifetime') checks the Razorpay signature and flips
// `hasLifetimeListingAccess` server-side (see functions/index.js). One fee
// therefore unlocks both buy requests and free listings, and the charged
// amount is always decided by the server — _kBuyAccessFeeRupees below is a
// display-only preview.
//
// Result: pops with `true` once the payment has been confirmed by the server
// (and the user taps Continue on the success screen); `false` if they PAID but
// confirmation is still pending (the Razorpay webhook will finish it); `null`
// if they backed out or the payment failed and they chose to go back.
// ─────────────────────────────────────────────────────────────────────────────

// Display-only. Keep in sync with LISTING_LIFETIME_FEE_PAISE in
// functions/index.js (and _kLifetimeFeeRupees in product_page.dart).
const double _kBuyAccessFeeRupees = 49.0;

// Same publishable key_id fallback used by start/payment.dart and
// user_product/product_page.dart (Remote Config value wins when available).
const String _kRazorpayKeyFallback = 'rzp_test_TBJCKQmpFKyNl6'; // TODO: keep in sync with start/payment.dart

const Color _kPurple = Color(0xFF6A1B9A);
const Color _kDeepPurple = Color(0xFF4A148C);
const Color _kLightPurple = Color(0xFFEDE7F6);
const Color _kTextDark = Color(0xFF1A1A2E);
const Color _kTextMid = Color(0xFF555566);

class BuyAccessPaymentPage extends StatefulWidget {
  const BuyAccessPaymentPage({super.key});

  @override
  State<BuyAccessPaymentPage> createState() => _BuyAccessPaymentPageState();
}

class _BuyAccessPaymentPageState extends State<BuyAccessPaymentPage> {
  late final Razorpay _razorpay;
  String _razorpayKey = _kRazorpayKeyFallback;

  // True from the moment Pay is tapped until Razorpay's checkout is on screen
  // (order creation) — prevents double taps creating two orders.
  bool _isStarting = false;
  // Amount (paise) of the order currently open in checkout; echoed back to
  // verifyListingPayment exactly like product_page.dart does.
  int? _pendingAmountPaise;

  @override
  void initState() {
    super.initState();
    _razorpay = Razorpay();
    _razorpay.on(Razorpay.EVENT_PAYMENT_SUCCESS, _onPaymentSuccess);
    _razorpay.on(Razorpay.EVENT_PAYMENT_ERROR, _onPaymentError);
    _razorpay.on(Razorpay.EVENT_EXTERNAL_WALLET, _onExternalWallet);
    _loadRazorpayKey();
  }

  @override
  void dispose() {
    // Removes all listeners so a late Razorpay callback can't fire into a
    // disposed State.
    _razorpay.clear();
    super.dispose();
  }

  Future<void> _loadRazorpayKey() async {
    try {
      final rc = FirebaseRemoteConfig.instance;
      await rc.setConfigSettings(RemoteConfigSettings(
        fetchTimeout: const Duration(seconds: 8),
        minimumFetchInterval: const Duration(hours: 1),
      ));
      await rc.setDefaults({'razorpay_key_id': _kRazorpayKeyFallback});
      await rc.fetchAndActivate();
      final fetched = rc.getString('razorpay_key_id');
      if (fetched.isNotEmpty && mounted) _razorpayKey = fetched;
    } catch (e) {
      debugPrint('Remote Config fetch failed, using fallback Razorpay key: $e');
    }
  }

  // ── Start checkout ───────────────────────────────────────────────────────
  Future<void> _startCheckout() async {
    if (_isStarting) return;
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      _snack('Please login to continue.');
      return;
    }
    setState(() => _isStarting = true);

    String orderId;
    int amountPaise;
    try {
      final callable = FirebaseFunctions.instance.httpsCallable('createListingOrder');
      final result = await callable
          .call({'feeType': 'lifetime'})
          .timeout(const Duration(seconds: 15));
      final data = result.data as Map;
      orderId = data['orderId'] as String;
      amountPaise = data['amount'] as int;
    } on FirebaseFunctionsException catch (e) {
      debugPrint('createListingOrder rejected: ${e.code} ${e.message}');
      if (!mounted) return;
      // The server refuses to sell lifetime access twice — which also covers
      // "paid a moment ago, still being confirmed". Treat as unlocked.
      if (e.code == 'already-exists') {
        Navigator.of(context).pop(true);
        return;
      }
      setState(() => _isStarting = false);
      _snack('Could not start payment. Please try again.');
      return;
    } catch (e) {
      debugPrint('createListingOrder call error: $e');
      if (mounted) {
        setState(() => _isStarting = false);
        _snack('Network error. Please check your connection and retry.');
      }
      return;
    }

    if (!mounted) return;

    final options = {
      'key': _razorpayKey,
      'amount': amountPaise,
      'order_id': orderId,
      'name': 'SwapNow',
      'description': 'Lifetime access',
      'prefill': {'contact': user.phoneNumber ?? ''},
      'external': {
        'wallets': ['paytm']
      },
      'method': {'upi': true, 'card': true, 'netbanking': true, 'wallet': true},
      'theme': {'color': '#6A00FF'},
      'notes': {'uid': user.uid},
    };

    _pendingAmountPaise = amountPaise;
    try {
      _razorpay.open(options);
    } catch (e) {
      debugPrint('Razorpay open error: $e');
      _pendingAmountPaise = null;
      if (mounted) {
        setState(() => _isStarting = false);
        _snack('Could not open payment. Please try again.');
      }
    }
  }

  // ── Razorpay callbacks ───────────────────────────────────────────────────
  Future<void> _onPaymentSuccess(PaymentSuccessResponse response) async {
    final amountPaise = _pendingAmountPaise;
    _pendingAmountPaise = null;
    if (!mounted) return;

    final paymentId = response.paymentId ?? 'unknown';
    final orderId = response.orderId ?? '';
    final signature = response.signature ?? '';
    final now = DateTime.now();

    // Processing screen on top of this page while the server verifies the
    // signature (back navigation is blocked on it — a payment is in flight).
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => const PaymentProcessingPage(
          message: "Please wait while we confirm your payment. This won't take long.",
        ),
      ),
    );

    // Verify with retry; if the app can't reach the server, wait for the
    // Razorpay webhook to confirm it server-side (see payment_recovery.dart).
    final result = await confirmPaymentWithRecovery(
      callableName: 'verifyListingPayment',
      paymentId: paymentId,
      payload: {
        'orderId': orderId,
        'paymentId': paymentId,
        'signature': signature,
        'feeType': 'lifetime',
        if (amountPaise != null) 'amount': amountPaise,
      },
    );
    if (!mounted) return;

    switch (result.outcome) {
      case PaymentConfirmOutcome.confirmed:
      // Swap the processing screen for the success screen; this page stays
      // underneath so Continue can pop back to the product page with `true`.
        Navigator.pushReplacement(
          context,
          MaterialPageRoute(
            builder: (_) => PaymentSuccessPage(
              paymentId: paymentId,
              time: now.toIso8601String(),
              subtitle: 'Lifetime access unlocked — you can now send buy requests '
                  'and list products without a listing fee.',
              onContinue: () async {
                if (!mounted) return;
                final nav = Navigator.of(context);
                // 1st pop: the success screen. 2nd pop: this page → result.
                nav.pop();
                nav.pop(true);
              },
            ),
          ),
        );
        break;

      case PaymentConfirmOutcome.rejected:
        _showVerifyFailed(
          code: result.code,
          message: 'Payment received but verification failed. '
              'Contact support with payment ID: $paymentId',
        );
        break;

      case PaymentConfirmOutcome.pending:
      // Paid, but not confirmed yet. NOT an error: the webhook will still
      // grant access. Pop back with `null` — the product page re-reads the
      // access flag and carries on if it has landed by then.
        setState(() => _isStarting = false);
        Navigator.pushReplacement(
          context,
          MaterialPageRoute(
            builder: (_) => PaymentPendingPage(
              paymentId: paymentId,
              message: 'Your lifetime access is being activated. This usually '
                  'takes under a minute and happens automatically.',
              onDone: () {
                final nav = Navigator.of(context);
                nav.pop();      // the pending page
                nav.pop(false); // this page → caller re-checks access
                // (false = "paid, still confirming",
                //  null = "backed out without paying")
              },
            ),
          ),
        );
        break;
    }
  }

  void _showVerifyFailed({required String code, required String message}) {
    if (!mounted) return;
    setState(() => _isStarting = false);
    Navigator.pushReplacement(
      context,
      MaterialPageRoute(
        builder: (_) => PaymentFailedPage(
          errorCode: code,
          errorMessage: message,
          // Back to this page only. Nothing was unlocked.
          onRetry: () => Navigator.of(context).pop(),
        ),
      ),
    );
  }

  void _onPaymentError(PaymentFailureResponse response) {
    _pendingAmountPaise = null;
    if (!mounted) return;
    setState(() => _isStarting = false);

    final message = response.code == Razorpay.PAYMENT_CANCELLED
        ? 'Payment was cancelled.'
        : response.code == Razorpay.NETWORK_ERROR
        ? 'Network error. Please check your connection and retry.'
        : 'Payment failed. Please try a different payment method.';

    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PaymentFailedPage(
          errorCode: (response.code ?? 0).toString(),
          errorMessage: message,
          // Returns to this page so the user can tap Pay again.
          onRetry: () => Navigator.of(context).pop(),
        ),
      ),
    );
  }

  void _onExternalWallet(ExternalWalletResponse response) {
    _pendingAmountPaise = null;
    if (mounted) {
      setState(() => _isStarting = false);
      _snack('Redirecting to ${response.walletName ?? 'wallet'}...');
    }
  }

  void _snack(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(msg),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    ));
  }

  // ── UI ───────────────────────────────────────────────────────────────────
  @override
  Widget build(BuildContext context) {
    final fee = _kBuyAccessFeeRupees.toStringAsFixed(0);

    return Scaffold(
      backgroundColor: const Color(0xFFF7F4FB),
      appBar: AppBar(
        backgroundColor: Colors.white,
        foregroundColor: _kTextDark,
        elevation: 0,
        title: const Text('Unlock buying',
            style: TextStyle(fontWeight: FontWeight.w700, fontSize: 17)),
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(20, 24, 20, 24),
              children: [
                Center(
                  child: Container(
                    width: 72,
                    height: 72,
                    decoration: BoxDecoration(
                      gradient: const LinearGradient(
                        colors: [Color(0xFF7B1FA2), _kDeepPurple],
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                      ),
                      borderRadius: BorderRadius.circular(22),
                      boxShadow: [
                        BoxShadow(
                          color: _kPurple.withOpacity(0.30),
                          blurRadius: 16,
                          offset: const Offset(0, 8),
                        ),
                      ],
                    ),
                    child: const Icon(Icons.lock_open_rounded,
                        color: Colors.white, size: 34),
                  ),
                ),
                const SizedBox(height: 20),
                const Center(
                  child: Text(
                    'One-time lifetime access',
                    style: TextStyle(
                        fontSize: 21,
                        fontWeight: FontWeight.w800,
                        color: _kTextDark,
                        letterSpacing: -0.4),
                  ),
                ),
                const SizedBox(height: 6),
                Center(
                  child: Text(
                    'Pay once and never see this again.',
                    style: TextStyle(fontSize: 13.5, color: Colors.grey[600]),
                  ),
                ),
                const SizedBox(height: 24),

                // Price card
                Container(
                  padding: const EdgeInsets.symmetric(vertical: 20),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: _kLightPurple, width: 1.5),
                  ),
                  child: Column(
                    children: [
                      Text('₹$fee',
                          style: const TextStyle(
                              fontSize: 40,
                              fontWeight: FontWeight.w800,
                              color: _kPurple,
                              letterSpacing: -1)),
                      const SizedBox(height: 2),
                      const Text('one-time · lifetime',
                          style: TextStyle(
                              fontSize: 12.5,
                              color: _kTextMid,
                              fontWeight: FontWeight.w600)),
                    ],
                  ),
                ),
                const SizedBox(height: 18),

                _benefit(Icons.shopping_bag_outlined,
                    'Send buy requests to any seller'),
                const SizedBox(height: 10),
                _benefit(Icons.chat_bubble_outline_rounded,
                    'Chat as soon as the seller accepts'),
                const SizedBox(height: 10),
                _benefit(Icons.sell_outlined,
                    'List your own products with no listing fee'),
                const SizedBox(height: 28),

                SizedBox(
                  height: 52,
                  child: ElevatedButton(
                    onPressed: _isStarting ? null : _startCheckout,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: _kPurple,
                      foregroundColor: Colors.white,
                      disabledBackgroundColor: _kPurple.withOpacity(0.5),
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14)),
                    ),
                    child: _isStarting
                        ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: Colors.white),
                    )
                        : Text('Pay ₹$fee & continue',
                        style: const TextStyle(
                            fontSize: 15.5, fontWeight: FontWeight.w700)),
                  ),
                ),
                const SizedBox(height: 12),
                Center(
                  child: Text(
                    'Secure payment via Razorpay',
                    style: TextStyle(fontSize: 11.5, color: Colors.grey[500]),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _benefit(IconData icon, String text) {
    return Row(
      children: [
        Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
              color: _kLightPurple, borderRadius: BorderRadius.circular(10)),
          child: Icon(icon, size: 18, color: _kPurple),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Text(text,
              style: const TextStyle(
                  fontSize: 14, color: _kTextDark, fontWeight: FontWeight.w500)),
        ),
      ],
    );
  }
}