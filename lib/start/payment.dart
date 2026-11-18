import 'dart:async';
import 'package:amoeba/start/payment_fail.dart';
import 'package:amoeba/start/payment_recovery.dart';
import 'package:amoeba/start/payment_success.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart'; // NEW: status-bar icon style over the purple header
import 'package:razorpay_flutter/razorpay_flutter.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_remote_config/firebase_remote_config.dart';
import 'package:cloud_functions/cloud_functions.dart';

// ── Key handling ────────────────────────────────────────────────────────────
// The Razorpay `key_id` is a *publishable* key — Razorpay's own checkout flow
// expects it embedded client-side, so this isn't a secret the way an AES key
// or Razorpay `key_secret` would be. Moving it to Remote Config buys you two
// things a hardcoded const can't:
//   1. Swap test → live key (or rotate a compromised one) without an app
//      store release.
//   2. One flag, all installed devices pick it up next fetch.
//
// A hardcoded fallback is kept ONLY for the case where Remote Config is
// unreachable (first launch, offline, etc.) — set this to your current
// test key so behavior is unchanged if the fetch fails.
const String _kRazorpayKeyFallback = 'rzp_test_TBJCKQmpFKyNl6'; // TODO: paste your regenerated test key_id
const int _kAmountPaise = 9900; // ₹99.00

// If the Razorpay checkout sheet is dismissed/killed without firing any
// callback (app backgrounded, OS reclaims process, etc.), this timeout
// resets the "processing" UI so the user isn't stuck with a disabled button.
const Duration _kProcessingTimeout = Duration(seconds: 90);

// ── Design tokens ──────────────────────────────────────────────────────────
// NEW (UI redesign): one place for the page's colours. All `const`, so nothing
// is allocated per build (the old code called withOpacity() in build()).
class _C {
  static const purple = Color(0xFF5800B3);
  static const deep   = Color(0xFF26004D);
  static const tint   = Color(0xFFEDE7F6);
  static const bg     = Color(0xFFF7F4FB);
  static const ink    = Color(0xFF1A1A2E);
  static const muted  = Color(0xFF6B6B80);
  static const green  = Color(0xFF1B8A4C);
}

// ── Responsive helper ──────────────────────────────────────────────────────
class _Resp {
  final double w;
  final bool isSmall; // < 360 dp wide  (Galaxy A series, etc.)

  const _Resp({required this.w, required this.isSmall});

  // FIX(perf): MediaQuery.sizeOf() instead of MediaQuery.of().size — scopes
  // the InheritedWidget dependency to just the `size` aspect, so unrelated
  // MediaQuery changes (text scale, padding, etc.) don't trigger a rebuild.
  factory _Resp.of(BuildContext ctx) {
    final width = MediaQuery.sizeOf(ctx).width;
    return _Resp(w: width, isSmall: width < 360);
  }

  bool get isLarge => w >= 600;

  /// Side padding. Content is capped at 560dp wide; on tablets the extra
  /// width becomes gutter, while the purple header still runs edge to edge.
  double get gutter => w > 600 ? (w - 560) / 2 : 20;

  double get titleSize => isSmall ? 24 : (isLarge ? 34 : 28);
  double get btnHeight => isSmall ? 52 : 58;
}

class PaymentPage extends StatefulWidget {
  const PaymentPage({super.key});

  @override
  State<PaymentPage> createState() => _PaymentPageState();
}

class _PaymentPageState extends State<PaymentPage>
    with SingleTickerProviderStateMixin {
  late final Razorpay _razorpay;

  // FIX(perf): isolated into a ValueNotifier — see build() below. Flipping
  // this used to rebuild the ENTIRE page (background image, SVG
  // illustration, feature list, everything) just to swap the CTA button
  // between "Get Started" and a spinner.
  final ValueNotifier<bool> _isProcessingNotifier = ValueNotifier<bool>(false);

  Timer? _processingTimeoutTimer;

  // Resolved once in initState — either the Remote Config value or the
  // hardcoded fallback. Never read _kRazorpayKeyFallback directly elsewhere.
  // FIX(perf/bug): plain field, no setState — nothing in build() reads this
  // value (it's only used later inside _openCheckout), so wrapping its
  // assignment in setState was rebuilding the whole page for zero visual
  // change every time Remote Config resolved.
  String _razorpayKey = _kRazorpayKeyFallback;

  // NEW (UI redesign): one controller drives a short staggered entrance —
  // header fades in, then the price card, then the benefits list. `late
  // final` because AnimationController needs `vsync: this`, which is only
  // valid once initState runs.
  late final AnimationController _anim;
  late final Animation<double> _heroIn;
  late final Animation<double> _cardIn;
  late final Animation<double> _listIn;
  static final Tween<Offset> _slideUp =
  Tween(begin: const Offset(0, 0.08), end: Offset.zero);

  @override
  void initState() {
    super.initState();

    _razorpay = Razorpay();
    _razorpay.on(Razorpay.EVENT_PAYMENT_SUCCESS, _handlePaymentSuccess);
    _razorpay.on(Razorpay.EVENT_PAYMENT_ERROR, _handlePaymentError);
    _razorpay.on(Razorpay.EVENT_EXTERNAL_WALLET, _handleExternalWallet);

    // Safe to use `this` as vsync now that super.initState() has run.
    _anim = AnimationController(
        vsync: this, duration: const Duration(milliseconds: 900))
      ..forward();
    Animation<double> stagger(double begin, double end) => CurvedAnimation(
        parent: _anim, curve: Interval(begin, end, curve: Curves.easeOutCubic));
    _heroIn = stagger(0.0, 0.55);
    _cardIn = stagger(0.20, 0.70);
    _listIn = stagger(0.40, 1.0);

    _loadRazorpayKey();
  }

  // Fetches the key_id from Remote Config. Falls back silently to the
  // hardcoded test key on any failure — checkout must never be blocked by
  // a Remote Config outage.
  Future<void> _loadRazorpayKey() async {
    try {
      final remoteConfig = FirebaseRemoteConfig.instance;
      await remoteConfig.setConfigSettings(
        RemoteConfigSettings(
          fetchTimeout: const Duration(seconds: 8),
          minimumFetchInterval: const Duration(hours: 1),
        ),
      );
      await remoteConfig.setDefaults({'razorpay_key_id': _kRazorpayKeyFallback});
      await remoteConfig.fetchAndActivate();

      final fetched = remoteConfig.getString('razorpay_key_id');
      if (fetched.isNotEmpty && mounted) {
        // FIX(perf/bug): no setState — this value isn't read by build().
        _razorpayKey = fetched;
      }
    } catch (e) {
      debugPrint('Remote Config fetch failed, using fallback key: $e');
      // _razorpayKey already holds the fallback — nothing else to do.
    }
  }

  @override
  void dispose() {
    _processingTimeoutTimer?.cancel();
    _razorpay.clear();
    _anim.dispose();
    _isProcessingNotifier.dispose();
    super.dispose();
  }

  // ── Snackbar helpers ───────────────────────────────────────────────────────

  void _showErrorSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Row(
            children: [
              const Icon(Icons.error_outline, color: Colors.white, size: 18),
              const SizedBox(width: 10),
              Expanded(
                child: Text(message,
                    style: const TextStyle(
                        fontSize: 13,
                        color: Colors.white,
                        fontWeight: FontWeight.w500)),
              ),
            ],
          ),
          backgroundColor: const Color(0xFFB00020),
          behavior: SnackBarBehavior.floating,
          shape:
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          margin: const EdgeInsets.only(top: 50, left: 16, right: 16),
          dismissDirection: DismissDirection.up,
          duration: const Duration(seconds: 3),
        ),
      );
  }

  void _showSuccessSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Row(
            children: [
              const Icon(Icons.check_circle_outline,
                  color: Colors.white, size: 18),
              const SizedBox(width: 10),
              Expanded(
                child: Text(message,
                    style: const TextStyle(
                        fontSize: 13,
                        color: Colors.white,
                        fontWeight: FontWeight.w500)),
              ),
            ],
          ),
          backgroundColor: const Color(0xFF1B8A4C),
          behavior: SnackBarBehavior.floating,
          shape:
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          margin: const EdgeInsets.only(top: 50, left: 16, right: 16),
          dismissDirection: DismissDirection.up,
          duration: const Duration(seconds: 2),
        ),
      );
  }

  // ── Processing-state helpers ──────────────────────────────────────────────

  void _startProcessing() {
    if (!mounted) return;
    _isProcessingNotifier.value = true;

    // Safety net: if no Razorpay callback ever fires (process killed,
    // checkout sheet dismissed without an event, etc.), unstick the UI.
    _processingTimeoutTimer?.cancel();
    _processingTimeoutTimer = Timer(_kProcessingTimeout, () {
      if (!mounted) return;
      if (_isProcessingNotifier.value) {
        _isProcessingNotifier.value = false;
        _showErrorSnack("Payment timed out. Please try again.");
      }
    });
  }

  void _stopProcessing() {
    _processingTimeoutTimer?.cancel();
    _processingTimeoutTimer = null;
    if (mounted) _isProcessingNotifier.value = false;
  }

  // FIX(bug): New helper — cancels the safety-net timeout WITHOUT clearing
  // _isProcessing. Used at the top of _handlePaymentSuccess so the timeout
  // can't misfire mid-verification, while the spinner correctly stays up
  // for the full duration of the server-side verifyPayment call instead of
  // flashing back to an idle "Get Started" button first.
  void _cancelProcessingTimeoutOnly() {
    _processingTimeoutTimer?.cancel();
    _processingTimeoutTimer = null;
  }

  // ── Payment ────────────────────────────────────────────────────────────────
  //
  // ✅ FIX: Razorpay's `razorpay_signature` is only meaningful when checkout
  // was opened against a real server-created Order (`order_id`). Previously
  // this method opened checkout WITHOUT an order_id, so Razorpay could never
  // return a signature that would match verifyPayment's
  // HMAC(orderId + "|" + paymentId, secret) check — verification failed
  // 100% of the time, even with correct test keys.
  //
  // Fix: call the new `createRazorpayOrder` Cloud Function first to get a
  // real order_id from Razorpay's Orders API, then pass that into checkout.
  Future<void> _openCheckout() async {
    if (_isProcessingNotifier.value) return; // guard against double-tap

    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      _showErrorSnack("Session expired. Please log in again.");
      return;
    }

    _startProcessing();

    String orderId;
    try {
      final callable =
      FirebaseFunctions.instance.httpsCallable('createRazorpayOrder');
      final result = await callable.call().timeout(const Duration(seconds: 15));
      final data = result.data as Map;
      orderId = data['orderId'] as String;
    } on FirebaseFunctionsException catch (e) {
      debugPrint('createRazorpayOrder rejected: ${e.code} ${e.message}');
      _stopProcessing();
      // NEW: the server won't take the ₹99 twice — this is also what you hit
      // if your first payment is still being confirmed in the background.
      _showErrorSnack(e.code == 'already-exists'
          ? "You've already paid — your account is being activated."
          : "Could not start payment. Please try again.");
      return;
    } catch (e) {
      debugPrint('createRazorpayOrder call error: $e');
      _stopProcessing();
      _showErrorSnack("Network error. Please check your connection and retry.");
      return;
    }

    final options = {
      'key': _razorpayKey,
      'amount': _kAmountPaise,
      'order_id': orderId, // ✅ required for a valid signature to be returned
      'name': 'swapnow',
      'description': 'Registration Fee — Lifetime Access',
      'prefill': {'contact': user.phoneNumber ?? ''},
      'external': {
        'wallets': ['paytm']
      },
      'method': {
        'upi': true,
        'card': true,
        'netbanking': true,
        'wallet': true,
      },
      'theme': {'color': '#5800B3'},
      'notes': {'uid': user.uid},
    };

    try {
      _razorpay.open(options);
      // _isProcessing is already true from _startProcessing() above — the
      // timeout timer set there still applies while the checkout sheet is open.
    } catch (e) {
      debugPrint('Razorpay open error: $e');
      _stopProcessing();
      _showErrorSnack("Could not open payment. Please try again.");
    }
  }

  // ✅ SECURITY NOTE:
  // `hasPaid` is now flipped ONLY by the `verifyPayment` Cloud Function,
  // after it verifies the HMAC-SHA256 signature server-side. This client
  // code never writes `hasPaid` directly — it just logs the raw payment
  // attempt (for your own records/support lookups) and asks the server to
  // verify + grant access. Even if someone tampers with this Dart code or
  // calls Firestore directly, they can't grant themselves access without
  // passing verifyPayment's signature check.
  //
  // ✅ FIX(bug): This used to call _stopProcessing() as the very first line,
  // which immediately flipped the button back to its idle "Get Started"
  // state — while the server-side verifyPayment call (which can take
  // several seconds) was still in flight. That's the "goes back to the
  // payment page for a few seconds, then jumps to success" bug: the app
  // genuinely was showing the idle payment page while waiting on
  // verification. Now the spinner stays up for the whole verify call —
  // only the timeout timer is cancelled up front — and _isProcessing is
  // only cleared in the failure branches (on success the page is replaced
  // entirely, so there's nothing to reset).
  void _handlePaymentSuccess(PaymentSuccessResponse response) async {
    _cancelProcessingTimeoutOnly();
    if (!mounted) return;

    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      _stopProcessing();
      _showErrorSnack("Session expired. Contact support with payment ID.");
      return;
    }

    final paymentId = response.paymentId ?? 'unknown';
    final orderId = response.orderId ?? '';
    final signature = response.signature ?? '';
    final now = DateTime.now();

    // 1. Log the raw attempt — for support/records only, does NOT grant
    //    access by itself. Wrapped separately so a logging failure never
    //    blocks the actual verification call below.
    try {
      await FirebaseFirestore.instance.collection('payments').add({
        'userId': user.uid,
        'phone': user.phoneNumber ?? '',
        'paymentId': paymentId,
        'orderId': orderId,
        'signature': signature,
        'amount': _kAmountPaise,
        'currency': 'INR',
        'status': 'pending_verification',
        'timestamp': FieldValue.serverTimestamp(),
      });
    } catch (e) {
      debugPrint('Non-fatal: failed to log payment attempt: $e');
    }

    // 2. Ask the server to verify the signature and grant access.
    //    onboardingStep is advanced to 'starting_page' server-side (not
    //    'done') so that if the user closes the app right after paying,
    //    Wrapper resumes them on StartingPage instead of dropping them
    //    straight into the home shell.
    // NEW: verify with retry, and if the app can't reach the server wait for
    // the Razorpay webhook to confirm server-side (payment_recovery.dart) —
    // instead of showing an error for a payment that DID go through.
    final result = await confirmPaymentWithRecovery(
      callableName: 'verifyPayment',
      paymentId: paymentId,
      payload: {
        'orderId': orderId,
        'paymentId': paymentId,
        'signature': signature,
      },
    );
    if (!mounted) return;

    switch (result.outcome) {
      case PaymentConfirmOutcome.confirmed:
        Navigator.pushReplacement(
          context,
          MaterialPageRoute(
            builder: (_) => PaymentSuccessPage(
              paymentId: paymentId,
              time: now.toIso8601String(),
            ),
          ),
        );
        break;

      case PaymentConfirmOutcome.rejected:
        _stopProcessing();
        // The server definitively refused this payment (wrong account,
        // amount mismatch, bad signature…). Money may still have moved, so
        // send them to support rather than the generic failure page.
        _showErrorSnack(
            "Payment received but verification failed. Contact support with "
                "payment ID: $paymentId");
        break;

      case PaymentConfirmOutcome.pending:
        _stopProcessing();
        // Paid but not confirmed yet — the webhook will finish it. Tell them
        // so (and not to pay again) instead of showing an error.
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => PaymentPendingPage(
              paymentId: paymentId,
              message: 'Your registration payment is being confirmed. This '
                  'usually takes under a minute and happens automatically.',
              onDone: () => Navigator.of(context).pop(),
            ),
          ),
        );
        break;
    }
  }

  void _handlePaymentError(PaymentFailureResponse response) async {
    _stopProcessing();
    if (!mounted) return;

    final user = FirebaseAuth.instance.currentUser;
    final code = response.code ?? 0;
    final message = response.message ?? 'Unknown error';

    // TEMP DEBUG — remove once root cause is confirmed.
    debugPrint('Razorpay payment error — code: $code, message: $message');
    debugPrint('Razorpay error details: ${response.error}');

    try {
      await FirebaseFirestore.instance.collection('payments').add({
        'userId': user?.uid ?? 'unknown',
        'phone': user?.phoneNumber ?? '',
        'code': code,
        'message': message,
        'status': 'failed',
        'timestamp': FieldValue.serverTimestamp(),
      });
    } catch (e) {
      debugPrint('Failed to log payment error: $e');
    }

    // Note: hasPaid / onboardingStep are intentionally left untouched here.
    // On relaunch, Wrapper sees hasPaid == false and correctly sends the
    // user back to PaymentPage — no separate "failed" checkpoint needed.
    if (!mounted) return;
    Navigator.pushReplacement(
      context,
      MaterialPageRoute(
        builder: (_) => PaymentFailedPage(
          errorCode: code.toString(),
          errorMessage: _friendlyPaymentError(code, message),
        ),
      ),
    );
  }

  void _handleExternalWallet(ExternalWalletResponse response) {
    _stopProcessing();
    if (!mounted) return;
    _showSuccessSnack("Redirecting to ${response.walletName ?? 'wallet'}...");
  }

  String _friendlyPaymentError(int? code, String rawMessage) {
    switch (code) {
      case Razorpay.PAYMENT_CANCELLED:
        return "Payment was cancelled. You can try again anytime.";
      case Razorpay.NETWORK_ERROR:
        return "Network error. Please check your connection and retry.";
      case Razorpay.INVALID_OPTIONS:
        return "Payment could not be initiated. Please contact support.";
      default:
        return "Payment failed. Please try a different payment method.";
    }
  }

  // ── Build ──────────────────────────────────────────────────────────────────
  // NEW (UI redesign). Layout, top to bottom:
  //   • purple gradient header (title + subtitle) with the price card
  //     overlapping its bottom edge,
  //   • a "What you get" card (icon + title + one-line description each),
  //   • a pinned bottom bar with the pay button, so it's always in reach
  //     however small the screen or large the text size.
  // Only the pay button listens to `_isProcessingNotifier`, exactly as
  // before — starting/stopping a payment never rebuilds the rest of the page.
  @override
  Widget build(BuildContext context) {
    final r = _Resp.of(context);
    final rupees = (_kAmountPaise / 100).toStringAsFixed(0);

    return AnnotatedRegion<SystemUiOverlayStyle>(
      // Light status-bar icons, because the header behind them is dark.
      value: SystemUiOverlayStyle.light
          .copyWith(statusBarColor: Colors.transparent),
      child: Scaffold(
        backgroundColor: _C.bg,
        body: SingleChildScrollView(
          physics: const ClampingScrollPhysics(),
          child: Column(
            children: [
              _buildHeader(r, rupees),
              // The price card hangs 52dp below the header (see
              // _buildHeader) — reserve that space plus a gap.
              const SizedBox(height: 52 + 20),
              _reveal(
                _listIn,
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: r.gutter),
                  child: _buildBenefits(),
                ),
              ),
              const SizedBox(height: 28),
            ],
          ),
        ),
        bottomNavigationBar: _buildBottomBar(r, rupees),
      ),
    );
  }

  // Fade + slight rise, driven by one of the staggered animations.
  Widget _reveal(Animation<double> a, Widget child) => FadeTransition(
    opacity: a,
    child: SlideTransition(position: a.drive(_slideUp), child: child),
  );

  // ── Header + overlapping price card ───────────────────────────────────────
  Widget _buildHeader(_Resp r, String rupees) {
    final topInset = MediaQuery.paddingOf(context).top;

    return Stack(
      clipBehavior: Clip.none, // the price card deliberately overflows
      children: [
        FadeTransition(
          opacity: _heroIn,
          child: ClipRRect(
            borderRadius:
            const BorderRadius.vertical(bottom: Radius.circular(36)),
            child: Container(
              width: double.infinity,
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  colors: [_C.purple, _C.deep],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
              ),
              child: Stack(
                children: [
                  // Soft decorative circles.
                  Positioned(top: -50, right: -40, child: _blob(180, 0x1AFFFFFF)),
                  Positioned(bottom: -60, left: -50, child: _blob(150, 0x14FFFFFF)),
                  Padding(
                    // Bottom padding leaves room for the top half of the
                    // price card, which sits over the header's lower edge.
                    padding: EdgeInsets.fromLTRB(
                        r.gutter, topInset + 28, r.gutter, 96),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 6),
                          decoration: BoxDecoration(
                            color: const Color(0x26FFFFFF),
                            borderRadius: BorderRadius.circular(20),
                          ),
                          child: const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.lock_open_rounded,
                                  size: 14, color: Colors.white),
                              SizedBox(width: 6),
                              Text(
                                'ONE-TIME REGISTRATION',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: 1,
                                  color: Colors.white,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          'Unlock your\nSwapNow account',
                          style: TextStyle(
                            fontSize: r.titleSize,
                            fontWeight: FontWeight.w800,
                            height: 1.15,
                            letterSpacing: -0.6,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(height: 10),
                        const Text(
                          'Pay once and get lifetime access — no subscriptions, '
                              'no hidden charges.',
                          style: TextStyle(
                            fontSize: 14.5,
                            height: 1.45,
                            color: Color(0xCCFFFFFF),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),

        // Price card: bottom edge hangs 52dp below the header.
        Positioned(
          left: r.gutter,
          right: r.gutter,
          bottom: -52,
          child: _reveal(_cardIn, _buildPriceCard(rupees)),
        ),
      ],
    );
  }

  Widget _blob(double size, int argb) => Container(
    width: size,
    height: size,
    decoration: BoxDecoration(color: Color(argb), shape: BoxShape.circle),
  );

  Widget _buildPriceCard(String rupees) {
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(22),
        boxShadow: const [
          BoxShadow(
            color: Color(0x2E5800B3),
            blurRadius: 28,
            offset: Offset(0, 12),
          ),
        ],
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Registration fee',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: _C.muted,
                  ),
                ),
                const SizedBox(height: 4),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: [
                    Text(
                      '₹$rupees',
                      style: const TextStyle(
                        fontSize: 38,
                        height: 1,
                        fontWeight: FontWeight.w800,
                        letterSpacing: -1,
                        color: _C.purple,
                      ),
                    ),
                    const SizedBox(width: 8),
                    const Text(
                      'one-time',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: _C.muted,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              color: _C.tint,
              borderRadius: BorderRadius.circular(14),
            ),
            child: const Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.all_inclusive_rounded, size: 16, color: _C.purple),
                SizedBox(width: 6),
                Text(
                  'Lifetime',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: _C.purple,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ── "What you get" ────────────────────────────────────────────────────────
  // Same six benefits the old list showed, now with an icon and a one-line
  // description each.
  static const List<(IconData, String, String)> _benefits = [
    (Icons.all_inclusive_rounded, 'Unlimited access',
    'Every feature, no limits'),
    (Icons.support_agent_rounded, 'Priority support',
    'Faster help when you need it'),
    (Icons.system_update_alt_rounded, 'All updates included',
    'New features at no extra cost'),
    (Icons.receipt_long_rounded, 'One-time payment',
    'No subscriptions or hidden charges'),
    (Icons.bolt_rounded, 'Instant activation',
    'Start right after you pay'),
    (Icons.verified_user_rounded, 'Secure transactions',
    'Encrypted and processed by Razorpay'),
  ];

  Widget _buildBenefits() {
    return Container(
      padding: const EdgeInsets.fromLTRB(18, 18, 18, 6),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(24),
        boxShadow: const [
          BoxShadow(
            color: Color(0x0F000000),
            blurRadius: 18,
            offset: Offset(0, 6),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'What you get',
            style: TextStyle(
              fontSize: 17,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.2,
              color: _C.ink,
            ),
          ),
          const SizedBox(height: 8),
          for (var i = 0; i < _benefits.length; i++) ...[
            _benefitRow(_benefits[i].$1, _benefits[i].$2, _benefits[i].$3),
            if (i != _benefits.length - 1)
              const Divider(height: 1, thickness: 1, color: Color(0xFFF1EEF6)),
          ],
        ],
      ),
    );
  }

  Widget _benefitRow(IconData icon, String title, String subtitle) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Row(
        children: [
          Container(
            width: 42,
            height: 42,
            decoration: BoxDecoration(
              color: _C.tint,
              borderRadius: BorderRadius.circular(13),
            ),
            child: Icon(icon, size: 21, color: _C.purple),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w700,
                    color: _C.ink,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: const TextStyle(
                    fontSize: 12.5,
                    height: 1.3,
                    color: _C.muted,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          const Icon(Icons.check_circle_rounded, size: 19, color: _C.green),
        ],
      ),
    );
  }

  // ── Pinned bottom bar: pay button + trust line ────────────────────────────
  Widget _buildBottomBar(_Resp r, String rupees) {
    return Container(
      decoration: const BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.vertical(top: Radius.circular(26)),
        boxShadow: [
          BoxShadow(
            color: Color(0x1A000000),
            blurRadius: 22,
            offset: Offset(0, -6),
          ),
        ],
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: EdgeInsets.fromLTRB(r.gutter, 16, r.gutter, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // FIX(perf), kept from the old version: only this button
              // listens to the processing flag, so starting/stopping a
              // payment never rebuilds the rest of the page.
              ValueListenableBuilder<bool>(
                valueListenable: _isProcessingNotifier,
                builder: (context, isProcessing, _) => SizedBox(
                  width: double.infinity,
                  height: r.btnHeight,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        colors: isProcessing
                            ? const [Color(0xFF8E6BBF), Color(0xFF6B4A94)]
                            : const [_C.purple, _C.deep],
                        begin: Alignment.centerLeft,
                        end: Alignment.centerRight,
                      ),
                      borderRadius: BorderRadius.circular(16),
                      boxShadow: isProcessing
                          ? null
                          : const [
                        BoxShadow(
                          color: Color(0x595800B3),
                          blurRadius: 16,
                          offset: Offset(0, 8),
                        ),
                      ],
                    ),
                    child: ElevatedButton(
                      onPressed: isProcessing ? null : _openCheckout,
                      style: ElevatedButton.styleFrom(
                        padding: EdgeInsets.zero,
                        elevation: 0,
                        backgroundColor: Colors.transparent,
                        disabledBackgroundColor: Colors.transparent,
                        shadowColor: Colors.transparent,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16),
                        ),
                      ),
                      child: isProcessing
                          ? const Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          ),
                          SizedBox(width: 12),
                          Text(
                            'Processing…',
                            style: TextStyle(
                              fontSize: 15.5,
                              fontWeight: FontWeight.w700,
                              color: Colors.white,
                            ),
                          ),
                        ],
                      )
                          : Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Text(
                            'Pay ₹$rupees & get started',
                            style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                              letterSpacing: 0.2,
                              color: Colors.white,
                            ),
                          ),
                          const SizedBox(width: 8),
                          const Icon(Icons.arrow_forward_rounded,
                              size: 20, color: Colors.white),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              const Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.lock_outline_rounded, size: 13, color: _C.muted),
                  SizedBox(width: 5),
                  Flexible(
                    child: Text(
                      'Secured by Razorpay · UPI, Cards, Netbanking',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 11.5, color: _C.muted),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}