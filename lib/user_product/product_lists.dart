import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:amoeba/Advertisement/location_ad.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart'; // NEW: digit-only formatter for the extra-offer amount
import 'package:geolocator/geolocator.dart';
import '../chats/chatscreen.dart';
import '../chats/extra_offer.dart'; // NEW: kExtraOfferMax* limits
import '../chats/swap_request_service.dart';
import '../chats/swap_requests_page.dart';
import 'buy_access_payment.dart';
import 'model/user_product_listing.dart' show formatDistanceLabel;
// NEW: "Add a new product" from inside the swap sheet reuses the existing
// listing screen as-is (only this one class is needed here).
import 'product_page.dart' show UserProductListingPage;

// ─────────────────────────────────────────────────────────────────────────────
// DESIGN TOKENS
// ─────────────────────────────────────────────────────────────────────────────
class _T {
  static const purple      = Color(0xFF6A1B9A);
  static const deepPurple  = Color(0xFF4A148C);
  static const lightPurple = Color(0xFFEDE7F6);
  static const teal        = Color(0xFF00796B);
  static const tealLight   = Color(0xFFE0F2F1);
  static const bg          = Color(0xFFF7F4FB);
  static const cardBg      = Colors.white;
  static const textDark    = Color(0xFF1A1A2E);
  static const textMid     = Color(0xFF555566);
  static const textLight   = Color(0xFF9999AA);
}

// NEW: the two ways to start from the "Send swap request" button.
//   haveProduct — user offers one of their own listings (existing swap flow,
//                 now with an "Add a new product" shortcut).
//   buyIt       — user has nothing to offer and wants to buy instead: needs the
//                 one-time lifetime access fee (skipped if already paid), then
//                 a buy request goes to the seller.
enum _SwapChoice { haveProduct, buyIt }

// ─────────────────────────────────────────────────────────────────────────────
// RESPONSIVE HELPER
// ─────────────────────────────────────────────────────────────────────────────
class _RL {
  final double width;
  final double height;
  const _RL(this.width, this.height);
  factory _RL.of(BuildContext ctx) {
    final s = MediaQuery.of(ctx).size;
    return _RL(s.width, s.height);
  }
  bool get isMobile  => width < 600;
  bool get isTablet  => width >= 600 && width < 900;
  bool get isDesktop => width >= 900;
  double get hPad    => isDesktop ? 48 : (isTablet ? 28 : 16);
  double get carouselH {
    if (isDesktop) return (height * 0.50).clamp(320, 480);
    if (isTablet)  return (height * 0.45).clamp(280, 420);
    return (height * 0.42).clamp(230, 350);
  }
  double get sheetMax   => isMobile ? 0.93 : 0.82;
  double get swapThumb  => isDesktop ? 72 : (isTablet ? 64 : 58);
}

// ─────────────────────────────────────────────────────────────────────────────
// MAIN PAGE
// ─────────────────────────────────────────────────────────────────────────────
class UserProductDetailsPage extends StatefulWidget {
  /// The Firestore doc id of this listing (from `UserProductList/{id}`).
  ///
  /// REQUIRED — this is what ties a swap request back to the correct
  /// product for `ProductDetailPage`'s "mark exchange successful" lookup.
  /// Passing `productData` alone is not enough because `productData` is
  /// typically just `doc.data()`, which never includes the doc's own id.
  ///
  /// Update the call site that opens this page to:
  ///   UserProductDetailsPage(productId: doc.id, productData: doc.data()!)
  final String productId;
  final Map<String, dynamic> productData;

  const UserProductDetailsPage({
    super.key,
    required this.productId,
    required this.productData,
  });

  @override
  State<UserProductDetailsPage> createState() => _UserProductDetailsPageState();
}

class _UserProductDetailsPageState extends State<UserProductDetailsPage> {
  final SwapRequestService _swapRequestService = SwapRequestService();

  String? _sellerName;
  String? _sellerImage;
  bool    _sellerLoaded   = false;
  bool    _isMessaging    = false;

  List<Map<String, dynamic>> _myProducts = [];
  String? _selectedSwapProductId;
  bool _myProductsLoaded = false;

  // FIX(dedup): the current user's own pending/accepted swap request for
  // THIS product, if any — null until the initial check finishes, then
  // either null (no existing request) or the request's data map.
  // This is what lets the bottom bar reflect "already sent" / "accepted"
  // immediately on open, instead of only catching the duplicate after the
  // user re-runs the whole select-product + safety-sheet flow.
  Map<String, dynamic>? _existingRequest;
  bool _existingRequestChecked = false;

  // FIX(one-swap-per-user): set when I have an active (pending/accepted)
  // swap with THIS SELLER on a *different* product — i.e. _existingRequest
  // above is null (no request on this exact item) but the pair already has
  // a live swap going elsewhere. Blocks starting a new request until that
  // one is completed or cancelled.
  Map<String, dynamic>? _blockingUserRequest;

  // Current user's (user1's) own coordinates — fetched once so the meta
  // card can show the distance to this listing's owner (user2). Left
  // null (badge just stays hidden) whenever the profile has no saved
  // coordinates or the fetch fails.
  double? _myLat;
  double? _myLng;

  @override
  void initState() {
    super.initState();
    _loadSeller();
    _checkExistingRequest();
    _loadMyLocation();
  }

  Future<void> _loadMyLocation() async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) return;
    try {
      final doc =
      await FirebaseFirestore.instance.collection('users').doc(uid).get();
      final data = doc.data();
      if (data == null || !mounted) return;
      final lat = data['lat'];
      final lng = data['lng'];
      if (lat != null && lng != null) {
        setState(() {
          _myLat = (lat as num).toDouble();
          _myLng = (lng as num).toDouble();
        });
      }
    } catch (_) {
      // Not worth surfacing — the distance row simply won't appear.
    }
  }

  /// Distance in km from the current user to this listing's owner, or
  /// null when either side's coordinates are unavailable, or when the
  /// viewer IS the owner (distance-to-self is meaningless, not "0.0").
  double? get _distanceToSellerKm {
    final myUid = FirebaseAuth.instance.currentUser?.uid;
    final sellerId = widget.productData['userId'] as String?;
    if (myUid != null && myUid == sellerId) return null;
    if (_myLat == null || _myLng == null) return null;
    final lat = widget.productData['lat'];
    final lng = widget.productData['lng'];
    if (lat == null || lng == null) return null;
    return Geolocator.distanceBetween(
        _myLat!, _myLng!, (lat as num).toDouble(), (lng as num).toDouble()) /
        1000;
  }

  void _loadSeller() {
    final sellerId = widget.productData['userId'];
    if (sellerId == null) return;
    FirebaseFirestore.instance
        .collection('users')
        .doc(sellerId as String)
        .get()
        .then((doc) {
      if (doc.exists && mounted) {
        final d = doc.data()!;
        setState(() {
          _sellerName   = d['name']         ?? 'Seller';
          _sellerImage  = d['profileImage'] ?? '';
          _sellerLoaded = true;
        });
      }
    });
  }

  // FIX(dedup): runs once on open. If the current user already has a
  // pending or accepted request for this exact product, store it so the
  // bottom bar can show "Request already sent" / "Continue chat" instead
  // of the normal "Send swap request" button.
  Future<void> _checkExistingRequest() async {
    if (FirebaseAuth.instance.currentUser == null) {
      if (mounted) setState(() => _existingRequestChecked = true);
      return;
    }
    final existing = await _swapRequestService
        .getMyActiveRequestForProduct(widget.productId);

    // FIX(one-swap-per-user): only need this second check when THIS
    // product doesn't already have its own request — if it does,
    // _existingRequest already fully explains the button state.
    Map<String, dynamic>? blocking;
    if (existing == null) {
      final sellerId = widget.productData['userId'] as String?;
      if (sellerId != null) {
        blocking =
        await _swapRequestService.getMyActiveRequestWithUser(sellerId);
      }
    }

    if (!mounted) return;
    setState(() {
      _existingRequest = existing;
      _blockingUserRequest = blocking;
      _existingRequestChecked = true;
    });
  }

  Future<void> _loadMyProducts() async {
    if (_myProductsLoaded) return;
    final uid  = FirebaseAuth.instance.currentUser!.uid;
    // FIX: a failed query used to throw out of the tap handler with no
    // feedback at all (the sheet just never opened). The error still
    // propagates, but callers now catch it and show a snackbar — see
    // _showSwapSheet / _addProductThenReopenSheet.
    final snap = await FirebaseFirestore.instance
        .collection('UserProductList')
        .where('userId', isEqualTo: uid)
        .get();
    if (mounted) {
      setState(() {
        _myProducts = snap.docs
            .map((d) => {'id': d.id, ...d.data()})
        // NEW: don't offer a product that's already been swapped away —
        // it no longer belongs to the user in any meaningful sense, and
        // offering it here would let it be picked as the offered item
        // in a second, invalid swap request.
            .where((p) => (p['status'] ?? '') != 'exchanged')
            .toList();
        _myProductsLoaded = true;
      });
    }
  }

  @override
  void dispose() {
    super.dispose();
  }

  // ─── BUILD ────────────────────────────────────────────────────────────────
  @override
  Widget build(BuildContext context) {
    final rl     = _RL.of(context);
    final images = (widget.productData['images'] as List?) ?? [];

    return Scaffold(
      backgroundColor: Color(0xFFFFFFFF),
      appBar: _buildAppBar(rl),
      body: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // ── Image Carousel + Dots ─────────────────────────────────────
            // FIX(perf): carousel owns its own swipe-index state now
            // (see _ImageCarousel below). Previously _currentImageIndex
            // lived on this page's State, so every swipe rebuilt the
            // entire scroll view — info card, meta card, description,
            // the ad banner, and the bottom bar — instead of just the
            // dots. The ad widget in particular is expensive to rebuild
            // repeatedly, which was the main source of swipe jank.
            _ImageCarousel(images: images, height: rl.carouselH),
            const SizedBox(height: 16),

            // ── Info Card (title + price + badges) ────────────────────────
            _buildInfoCard(rl),

            // ── Blocking-swap banner ────────────────────────────────────────
            // Shown when the user already has an active (pending/accepted)
            // swap with THIS SAME SELLER on a different item — explains why
            // "Send swap request" below is unavailable, up front, instead of
            // making them scroll down and decode a disabled button label.
            if (_existingRequestChecked && _blockingUserRequest != null) ...[
              const SizedBox(height: 12),
              _buildBlockingBanner(rl),
            ],

            const SizedBox(height: 12),

            // ── Meta Card (location + category + condition) ───────────────
            _buildMetaCard(rl),

            const SizedBox(height: 12),

            // ── Description Card ──────────────────────────────────────────
            _buildDescriptionCard(rl),

            const SizedBox(height: 20),

            // ── Ad ────────────────────────────────────────────────────────
            Padding(
              padding: EdgeInsets.symmetric(horizontal: rl.hPad),
              child: const RepaintBoundary(
                child: LocationAdWidget(
                    targetAdSize: 'Large Banner (320×100)'),
              ),
            ),

            const SizedBox(height: 100), // room above FAB
          ],
        ),
      ),

      // ── Swap Button ───────────────────────────────────────────────────
      bottomNavigationBar: _buildBottomBar(rl),
    );
  }

  // ─── APP BAR ─────────────────────────────────────────────────────────────
  PreferredSizeWidget _buildAppBar(_RL rl) => AppBar(
    scrolledUnderElevation: 0,
    backgroundColor:  Color(0xFFFFFFFF),
    surfaceTintColor: Color(0xFFFFFFFF),
    elevation: 0,
    centerTitle: true,
    title: const Text(
      'Product Details',
      style: TextStyle(
        color:      _T.textDark,
        fontSize:   18,
        fontWeight: FontWeight.w600,
        letterSpacing: -0.3,
      ),
    ),
    leading: Padding(
      padding: const EdgeInsets.all(8),
      child: GestureDetector(
        onTap: () => Navigator.pop(context),
        child: Container(
          child: const Icon(Icons.arrow_back_ios_new_rounded,
              color: _T.textDark, size: 18),
        ),
      ),
    ),
    bottom: PreferredSize(
      preferredSize: const Size.fromHeight(1),
      child: Divider(height: 1, color: Colors.grey.shade200),
    ),
  );

  // ─── INFO CARD ────────────────────────────────────────────────────────────
  Widget _buildInfoCard(_RL rl) {
    final title     = widget.productData['title']     ?? 'No title';
    final condition = widget.productData['condition'] ?? '';

    return Padding(
      padding: EdgeInsets.symmetric(horizontal: rl.hPad),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(18),
        decoration: _cardDecor(),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Title + condition badge on same row
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Text(
                    title,
                    style: const TextStyle(
                      fontSize:   20,
                      fontWeight: FontWeight.w600,
                      color:      _T.textDark,
                      height:     1.25,
                      letterSpacing: -0.4,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                if (condition.isNotEmpty)
                  _conditionBadge(condition),
              ],
            ),
            const SizedBox(height: 14),

            // Swap-available pill (price removed)
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color:        _T.tealLight,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: const [
                      Icon(Icons.swap_horiz_rounded,
                          color: _T.teal, size: 15),
                      SizedBox(width: 4),
                      Text(
                        'Swap available',
                        style: TextStyle(
                          color:      _T.teal,
                          fontSize:   11,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _conditionBadge(String condition) {
    Color bg, fg;
    IconData icon;
    switch (condition.toLowerCase()) {
      case 'new':
        bg   = const Color(0xFFE8F5E9);
        fg   = const Color(0xFF2E7D32);
        icon = Icons.fiber_new_rounded;
        break;
      case 'like new':
        bg   = const Color(0xFFE3F2FD);
        fg   = const Color(0xFF1565C0);
        icon = Icons.star_rounded;
        break;
      case 'good':
        bg   = const Color(0xFFFFF8E1);
        fg   = const Color(0xFFF57F17);
        icon = Icons.thumb_up_alt_rounded;
        break;
      default:
        bg   = const Color(0xFFF3E5F5);
        fg   = _T.purple;
        icon = Icons.check_circle_outline_rounded;
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color:        bg,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 13, color: fg),
        const SizedBox(width: 4),
        Text(condition,
            style: TextStyle(
                color:      fg,
                fontSize:   12,
                fontWeight: FontWeight.w700)),
      ]),
    );
  }

  // ─── META CARD (location, category, condition) ────────────────────────────
  Widget _buildMetaCard(_RL rl) {
    final location = widget.productData['location'] ?? '—';
    final category = widget.productData['category'] ?? '—';
    final condition = widget.productData['condition'] ?? '—';

    // Only ever shown within 15 km — this is a details/"other" page, so
    // when it does show, it pairs the distance value with the owner's
    // location rather than the bare number home uses.
    final distanceKm = _distanceToSellerKm;
    final showDistance = distanceKm != null && distanceKm <= 15;

    return Padding(
      padding: EdgeInsets.symmetric(horizontal: rl.hPad),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
        decoration: _cardDecor(),
        child: Column(
          children: [
            _metaRow(
              icon:  Icons.location_on_rounded,
              color: const Color(0xFFE53935),
              label: 'Location',
              value: location,
            ),
            if (showDistance) ...[
              _metaDivider(),
              _metaRow(
                icon:  Icons.near_me_rounded,
                color: _T.teal,
                label: 'Distance',
                value: '${formatDistanceLabel(distanceKm)} • $location',
              ),
            ],
            _metaDivider(),
            _metaRow(
              icon:  Icons.category_rounded,
              color: _T.purple,
              label: 'Category',
              value: category,
            ),
            _metaDivider(),
            _metaRow(
              icon:  Icons.verified_rounded,
              color: _T.teal,
              label: 'Condition',
              value: condition,
            ),
          ],
        ),
      ),
    );
  }

  Widget _metaRow({
    required IconData icon,
    required Color color,
    required String label,
    required String value,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          Container(
            width:  36,
            height: 36,
            decoration: BoxDecoration(
              color:        color.withOpacity(0.1),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(icon, color: color, size: 18),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label,
                    style: const TextStyle(
                        fontSize:   11,
                        color:      _T.textLight,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.5)),
                const SizedBox(height: 2),
                Text(value,
                    style: const TextStyle(
                        fontSize:   14,
                        color:      _T.textDark,
                        fontWeight: FontWeight.w600)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _metaDivider() => Divider(
      height: 1, thickness: 1, color: Colors.grey.shade100);

  // ─── DESCRIPTION CARD ─────────────────────────────────────────────────────
  Widget _buildDescriptionCard(_RL rl) {
    final desc = widget.productData['description'] ?? '';

    return Padding(
      padding: EdgeInsets.symmetric(horizontal: rl.hPad),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(18),
        decoration: _cardDecor(),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: const [
              Icon(Icons.notes_rounded, color: _T.purple, size: 18),
              SizedBox(width: 8),
              Text(
                'Description',
                style: TextStyle(
                  fontSize:   15,
                  fontWeight: FontWeight.w700,
                  color:      _T.textDark,
                  letterSpacing: -0.2,
                ),
              ),
            ]),
            const SizedBox(height: 12),
            Text(
              desc.isEmpty ? 'No description provided.' : desc,
              textAlign: TextAlign.justify,
              style: const TextStyle(
                fontSize:   14,
                color:      _T.textMid,
                fontWeight: FontWeight.w400,
                height:     1.65,
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ─── CARD DECORATION ─────────────────────────────────────────────────────
  BoxDecoration _cardDecor() => BoxDecoration(
    color:        _T.cardBg,
    borderRadius: BorderRadius.circular(18),
    boxShadow: [
      BoxShadow(
        color:      Colors.black.withOpacity(0.05),
        blurRadius: 16,
        offset:     const Offset(0, 4),
      ),
    ],
  );

  // ─── BOTTOM BAR — Swap only ───────────────────────────────────────────────
  // FIX(dedup): now three states instead of one:
  //   1. still checking (_existingRequestChecked == false) → normal button,
  //      but disabled so a fast tap can't slip through before the check
  //      resolves.
  //   2. existing pending request found → disabled "Request already sent".
  //   3. existing accepted request found → "Continue chat", jumps straight
  //      into the existing chat instead of restarting the swap flow.
  //   4. FIX(one-swap-per-user): no request on THIS product, but an active
  //      swap already exists with this seller on another item → blocked,
  //      with a label that explains why and (if that other swap is already
  //      accepted) a tap-through into its chat.
  //   5. no existing/blocking request → normal "Send swap request" flow.
  // FIX(one-swap-per-user UX): explains, up front and in plain language,
  // why a new swap can't be started with this seller right now — instead of
  // letting the user discover it only from the bottom bar's label. Tapping
  // it does the same thing the bottom bar's own action does for each status
  // (jump to chat when accepted; explain when still pending, since a
  // pending request can't be cancelled from anywhere in the app yet — the
  // other person has to accept or decline it first).
  Widget _buildBlockingBanner(_RL rl) {
    final req = _blockingUserRequest;
    if (req == null) return const SizedBox.shrink();

    final blockingStatus = req['status'] as String?;
    final isAccepted = blockingStatus == 'accepted';
    final myUid = FirebaseAuth.instance.currentUser?.uid;
    final iAmSender = req['fromUserId'] == myUid;
    final otherName =
        ((iAmSender ? req['toUserName'] : req['fromUserName']) as String?) ??
            'this seller';
    final theirProduct =
    Map<String, dynamic>.from(req['listedProduct'] as Map? ?? {});
    final theirProductTitle =
        (theirProduct['title'] as String?) ?? 'another item';

    final accent = isAccepted ? Colors.orange.shade800 : Colors.orange.shade700;
    final bg = Colors.orange.shade50;
    final message = isAccepted
        ? 'You have an active swap with $otherName for "$theirProductTitle". '
        'Complete or cancel it before starting a new one.'
        : 'You already sent $otherName a swap request for "$theirProductTitle" '
        'that\'s still pending. You\'ll need to wait for them to respond '
        'before starting a new swap.';

    return Padding(
      padding: EdgeInsets.symmetric(horizontal: rl.hPad),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: isAccepted
            ? (_isMessaging ? null : _openBlockingSwapInRequests)
            : () => _showBlockingInfoDialog(otherName, theirProductTitle),
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 16),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: accent.withOpacity(0.3)),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: accent.withOpacity(0.15),
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  isAccepted
                      ? Icons.swap_horiz_rounded
                      : Icons.hourglass_top_rounded,
                  color: accent,
                  size: 20,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      isAccepted
                          ? 'Finish your other swap first'
                          : 'Swap already pending with this user',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        color: accent,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      message,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: accent.withOpacity(0.9),
                        height: 1.35,
                      ),
                    ),
                    if (isAccepted) ...[
                      const SizedBox(height: 6),
                      Text(
                        'Tap to view in Requests →',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: accent,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // Tapped from either the blocking banner or the disabled bottom-bar
  // label when the blocking swap is still pending (no chat to jump to
  // yet, so there's nothing to navigate to — just explain the situation).
  void _showBlockingInfoDialog(String otherName, String theirProductTitle) {
    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        icon: Icon(Icons.hourglass_top_rounded,
            color: Colors.orange.shade700, size: 32),
        title: const Text('Swap pending with this user',
            textAlign: TextAlign.center),
        content: Text(
          'You already sent $otherName a swap request for "$theirProductTitle" '
              'and it\'s still awaiting their response.\n\n'
              'Only one active swap is allowed per person at a time, so '
              'you\'ll be able to start a new request here once they accept '
              'or decline that one.',
          textAlign: TextAlign.center,
          style: const TextStyle(height: 1.4),
        ),
        actionsAlignment: MainAxisAlignment.center,
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Got it', style: TextStyle(fontWeight: FontWeight.w600)),
          ),
        ],
      ),
    );
  }

  Widget _buildBottomBar(_RL rl) {
    final status = _existingRequest?['status'] as String?;
    final blockingStatus = _blockingUserRequest?['status'] as String?;

    String label;
    IconData icon;
    VoidCallback? onTap;
    bool isNeutralDisabled = false;

    if (!_existingRequestChecked) {
      label = 'Send swap request';
      icon = Icons.swap_horiz_rounded;
      onTap = null;
      isNeutralDisabled = true;
    } else if (status == 'pending') {
      label = 'Request already sent';
      icon = Icons.hourglass_top_rounded;
      onTap = null;
      isNeutralDisabled = true;
    } else if (status == 'accepted') {
      label = 'Continue chat';
      icon = Icons.chat_bubble_outline_rounded;
      onTap = _isMessaging ? null : _continueExistingChat;
    } else if (blockingStatus == 'accepted') {
      // Other swap already has a chat — send them to the Requests page's
      // Active tab, where that swap actually lives, so they can complete
      // or cancel it before starting a new one here.
      label = 'Finish your other swap first';
      icon = Icons.swap_horiz_rounded;
      onTap = _isMessaging ? null : _openBlockingSwapInRequests;
    } else if (blockingStatus == 'pending') {
      label = 'Pending swap with this user';
      icon = Icons.hourglass_top_rounded;
      // Kept visually "disabled" (isNeutralDisabled below drives the grey
      // gradient) but still tappable — shows the same explanation as the
      // banner above instead of doing nothing when tapped.
      onTap = () {
        final req = _blockingUserRequest;
        if (req == null) return;
        final myUid = FirebaseAuth.instance.currentUser?.uid;
        final iAmSender = req['fromUserId'] == myUid;
        final otherName =
            ((iAmSender ? req['toUserName'] : req['fromUserName'])
            as String?) ??
                'this seller';
        final theirProduct =
        Map<String, dynamic>.from(req['listedProduct'] as Map? ?? {});
        final theirProductTitle =
            (theirProduct['title'] as String?) ?? 'another item';
        _showBlockingInfoDialog(otherName, theirProductTitle);
      };
      isNeutralDisabled = true;
    } else {
      label = _isMessaging ? 'Sending swap request...' : 'Send swap request';
      icon = Icons.swap_horiz_rounded;
      onTap = _isMessaging ? null : _initiateSwap;
    }

    // `disabled` drives the grey/inactive visual styling below. It used to
    // be identical to "onTap == null", but the pending-blocking case above
    // is now tappable (opens an explanation dialog) while still needing to
    // *look* disabled, so the visual and interactive states are tracked
    // separately via isNeutralDisabled/isTealDisabled instead.
    final isTealDisabled = !isNeutralDisabled && onTap == null;
    final disabled = isNeutralDisabled || isTealDisabled;

    return SafeArea(
      child: Container(
        padding: EdgeInsets.symmetric(
            horizontal: rl.hPad, vertical: 12),
        decoration: BoxDecoration(
          color: Colors.white,
          boxShadow: [
            BoxShadow(
              color:      Colors.black.withOpacity(0.06),
              blurRadius: 16,
              offset:     const Offset(0, -4),
            ),
          ],
        ),
        child: SizedBox(
          width:  double.infinity,
          height: 54,
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: (disabled || _isMessaging)
                  ? LinearGradient(colors: isNeutralDisabled
                  ? [Colors.grey.shade400, Colors.grey.shade500]
                  : [_T.teal.withOpacity(0.6), _T.teal.withOpacity(0.5)])
                  : const LinearGradient(
                colors: [Color(0xFF5800B3), Color(0xFF26004D)],
                begin:  Alignment.centerLeft,
                end:    Alignment.centerRight,
              ),
              borderRadius: BorderRadius.circular(16),
              boxShadow: disabled
                  ? []
                  : [
                BoxShadow(
                  color:      _T.teal.withOpacity(0.35),
                  blurRadius: 14,
                  offset:     const Offset(0, 6),
                ),
              ],
            ),
            child: ElevatedButton.icon(
              onPressed: onTap,
              icon: _isMessaging
                  ? const SizedBox(
                width: 18, height: 18,
                child: CircularProgressIndicator(
                    strokeWidth: 2, color: Colors.white),
              )
                  : Icon(icon, color: Colors.white, size: 22),
              label: Text(
                label,
                style: const TextStyle(
                  fontWeight:    FontWeight.w600,
                  fontSize:      16,
                  color:         Colors.white,
                  letterSpacing: 0.3,
                ),
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor:         Colors.transparent,
                shadowColor:             Colors.transparent,
                disabledBackgroundColor: Colors.transparent,
                disabledForegroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16)),
              ),
            ),
          ),
        ),
      ),
    );
  }

  // FIX(dedup): jumps straight back into the chat for an already-accepted
  // request, using the data captured when the request was first checked —
  // no need to re-run the swap/safety flow for a swap that's already
  // underway.
  void _continueExistingChat() {
    final req = _existingRequest;
    if (req == null) return;
    final chatId = req['chatId'] as String?;
    if (chatId == null) {
      _showSnack('Chat is not ready yet. Try again shortly.');
      return;
    }
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => ChatScreen(
          chatId: chatId,
          receiverId: req['toUserId'] as String,
          receiverName: (req['toUserName'] as String?) ?? 'Seller',
          receiverImage: (req['toUserImage'] as String?) ?? '',
        ),
      ),
    );
  }

  // FIX(one-swap-per-user): companion to _continueExistingChat, but for the
  // OTHER product's swap that's currently blocking this one. Rather than
  // jumping straight into that chat (which buried "Active" swaps state
  // deep in a screen the user didn't ask for), this opens the Requests
  // page's "Active" tab — the actual home for accepted swaps, where the
  // user can see it alongside any others and complete/cancel it from
  // there.
  void _openBlockingSwapInRequests() {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => const SwapRequestsPage(initialTab: 1), // Active tab
      ),
    );
  }

  // ─── INITIATE SWAP (guard → swap sheet → safety → chat) ──────────────────
  Future<void> _initiateSwap() async {
    final currentUser = FirebaseAuth.instance.currentUser;
    if (currentUser == null) {
      _showSnack('Please login to propose a swap.');
      return;
    }
    // FIX(dedup): belt-and-suspenders guard — if a request slipped in
    // (e.g. sent from another device) between the initial check and this
    // tap, don't reopen the flow; refresh state instead.
    if (_existingRequest != null) {
      await _checkExistingRequest();
      return;
    }
    // FIX(one-swap-per-user): same belt-and-suspenders guard for a swap
    // with this same person that landed on a different product.
    if (_blockingUserRequest != null) {
      await _checkExistingRequest();
      return;
    }
    final sellerId = widget.productData['userId'] as String?;
    if (sellerId == null) {
      _showSnack('Seller info unavailable.');
      return;
    }
    if (sellerId == currentUser.uid) {
      _showSnack("You can't swap with your own listing.");
      return;
    }

    // NEW: ask HOW the user wants to proceed before anything else.
    final choice = await _showSwapChoiceSheet();
    if (choice == null || !mounted) return; // dismissed
    switch (choice) {
      case _SwapChoice.haveProduct:
        await _showSwapSheet();
        break;
      case _SwapChoice.buyIt:
        await _startBuyFlow();
        break;
    }
  }

  // ─── CHOICE SHEET: swap with my product / buy instead ────────────────────
  Future<_SwapChoice?> _showSwapChoiceSheet() {
    return showModalBottomSheet<_SwapChoice>(
      context:            context,
      isScrollControlled: true,
      backgroundColor:    Colors.transparent,
      builder: (_) => const _SwapChoiceSheet(),
    );
  }

  // ─── BUY FLOW (lifetime-access gate → safety → buy request) ──────────────
  // "I Don't Have a Product, but I Can Buy It":
  //   • already paid the lifetime fee → skip the payment page entirely
  //   • not paid yet                  → BuyAccessPaymentPage (₹49, one-time)
  // then the usual safety sheet and a pending request to the seller, who
  // accepts or declines; chat opens on accept (same as a swap request).
  Future<bool?> _readLifetimeAccess(String uid) async {
    try {
      final doc = await FirebaseFirestore.instance
          .collection('users')
          .doc(uid)
          .get();
      return doc.data()?['hasLifetimeListingAccess'] == true;
    } catch (_) {
      // null = "couldn't tell". Deliberately NOT treated as "not paid": that
      // could send someone who already paid to the payment page again.
      return null;
    }
  }

  Future<void> _startBuyFlow() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      _showSnack('Please login to continue.');
      return;
    }

    // Spinner on the bottom bar while the (fast) access check runs.
    setState(() => _isMessaging = true);
    bool? hasAccess;
    try {
      hasAccess = await _readLifetimeAccess(user.uid);
    } finally {
      if (mounted) setState(() => _isMessaging = false);
    }
    if (!mounted) return;
    if (hasAccess == null) {
      _showSnack("Couldn't check your access. Please try again.");
      return;
    }

    if (!hasAccess) {
      final paid = await Navigator.push<bool>(
        context,
        MaterialPageRoute(builder: (_) => const BuyAccessPaymentPage()),
      );
      if (!mounted) return;
      if (paid != true) {
        // Edge case: the user paid and then used the system back button on
        // the success screen instead of Continue. The server may already
        // have unlocked them — re-check rather than make them stop here.
        final nowUnlocked = await _readLifetimeAccess(user.uid);
        if (!mounted) return;
        if (nowUnlocked != true) {
          // paid == false → they DID pay but confirmation is still pending
          // (the webhook finishes it). Say so, instead of silently doing
          // nothing; paid == null → they just backed out, no message.
          if (paid == false) {
            _showSnack("Payment received — buying unlocks as soon as it's "
                "confirmed. Try again in a minute.");
          }
          return;
        }
      }
    }

    await _showSafetyThenChat(const [], isBuy: true);
  }

  // ─── SWAP PRODUCT SELECTOR ────────────────────────────────────────────────
  Future<void> _showSwapSheet() async {
    try {
      await _loadMyProducts();
    } catch (_) {
      if (mounted) _showSnack("Couldn't load your products. Please try again.");
      return;
    }
    if (!mounted) return;

    // Set when the user taps "Add a new product" inside the sheet, so the
    // add-product navigation can run AFTER the sheet has closed.
    bool addProductTapped = false;

    await showModalBottomSheet(
      context:            context,
      isScrollControlled: true,
      backgroundColor:    Colors.transparent,
      builder: (_) => StatefulBuilder(builder: (ctx, setSheet) {
        return _SwapSheet(
          myProducts:   _myProducts,
          selectedId:   _selectedSwapProductId,   // ← single String?
          onToggle: (id) {
            setSheet(() {
              _selectedSwapProductId =
              _selectedSwapProductId == id ? null : id; // deselect on re-tap
            });
          },
          onAddProduct: () {
            addProductTapped = true;
            Navigator.pop(ctx);
          },
          onConfirm: () {
            Navigator.pop(ctx);
            if (_selectedSwapProductId == null) return; // guard
            final selected = _myProducts
                .where((p) => p['id'] == _selectedSwapProductId)
                .toList();
            // NEW: optional "sweeten your offer" step before the safety sheet.
            _showExtraOfferThenSafety(selected);
          },
        );
      }),
    );

    if (addProductTapped && mounted) {
      await _addProductThenReopenSheet();
    }
  }

  // ─── ADD A NEW PRODUCT, THEN CONTINUE THE SWAP ───────────────────────────
  // Opens the normal listing screen. When the user comes back, the product
  // list is re-fetched, the newest listing they just added (if any) is
  // preselected, and the swap sheet reopens so they can continue right away.
  // The listing screen's own rules still apply (including its listing fee for
  // users without lifetime access) — nothing about that is bypassed here.
  Future<void> _addProductThenReopenSheet() async {
    final idsBefore = _myProducts.map((p) => p['id'] as String).toSet();

    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const UserProductListingPage()),
    );
    if (!mounted) return;

    _myProductsLoaded = false; // force a fresh fetch
    try {
      await _loadMyProducts();
    } catch (_) {
      if (mounted) _showSnack("Couldn't refresh your products. Please try again.");
      return;
    }
    if (!mounted) return;

    final added = _myProducts
        .where((p) => !idsBefore.contains(p['id']))
        .toList();
    if (added.isNotEmpty) {
      int ms(dynamic t) => t is Timestamp ? t.millisecondsSinceEpoch : 0;
      added.sort((a, b) => ms(b['createdAt']).compareTo(ms(a['createdAt'])));
      _selectedSwapProductId = added.first['id'] as String;
    }

    await _showSwapSheet();
  }

  // ─── OPTIONAL EXTRA OFFER (swap requests only) ───────────────────────────
  // After the user has picked the product they're offering, offer them the
  // chance to add something on top — "I Can Add Another Product" or "I Can
  // Pay an Additional Amount", each with an optional note — so the seller can
  // see the full offer on the Swap Requests screen before accepting.
  //   • "No thanks" / Skip  → send exactly as before
  //   • dismissing the sheet → cancels (same as dismissing the safety sheet)
  // Buy requests never come through here: there's nothing to add to.
  Future<void> _showExtraOfferThenSafety(
      List<Map<String, dynamic>> selected) async {
    if (selected.isEmpty || !mounted) return;
    final primaryId = selected.first['id'];
    final others =
    _myProducts.where((p) => p['id'] != primaryId).toList();

    final extra = await showModalBottomSheet<_ExtraOfferResult>(
      context:            context,
      isScrollControlled: true,
      backgroundColor:    Colors.transparent,
      builder: (_) => _ExtraOfferSheet(otherProducts: others),
    );
    if (extra == null || !mounted) return; // dismissed → cancel

    // "Another product" becomes the 2nd entry of offeredProducts, so every
    // existing screen that lists what's on offer (requests, chat banner,
    // mark-successful, auto-cancel of competing requests) just works.
    final offered = [
      ...selected,
      if (extra.product != null) extra.product!,
    ];
    await _showSafetyThenChat(offered, extraOffer: extra.toMap());
  }

  // ─── SAFETY SHEET → CHAT ─────────────────────────────────────────────────
  Future<void> _showSafetyThenChat(
      List<Map<String, dynamic>> swapProducts,
      {bool isBuy = false, Map<String, dynamic>? extraOffer}) async {
    await showModalBottomSheet(
      context:            context,
      isScrollControlled: true,
      backgroundColor:    Colors.transparent,
      isDismissible:      true,
      builder: (_) => _SafetyCautionSheet(
        isBuy: isBuy,
        onConfirm: () {
          Navigator.pop(context);
          _sendSwapRequest(swapProducts, isBuy: isBuy, extraOffer: extraOffer);
        },
      ),
    );
  }

  // ─── SEND SWAP REQUEST ────────────────────────────────────────────────────
  Future<void> _sendSwapRequest(
      List<Map<String, dynamic>> swapProducts,
      {bool isBuy = false, Map<String, dynamic>? extraOffer}) async {
    setState(() => _isMessaging = true);
    final sellerId = widget.productData['userId'] as String;
    try {
      if (!_sellerLoaded) {
        final doc = await FirebaseFirestore.instance.collection('users').doc(sellerId).get();
        if (!doc.exists) { _showSnack('Seller not found.'); return; }
        final d = doc.data()!;
        _sellerName = d['name'] ?? 'Seller';
        _sellerImage = d['profileImage'] ?? '';
        _sellerLoaded = true;
      }

      // widget.productId is the real Firestore doc id (passed in explicitly
      // by the caller) — this is what lets ProductDetailPage's "mark
      // exchange successful" lookup match this request back to the listing.
      //
      // Carries the same fields as `offeredProducts` below (condition,
      // category, location, description) even though the original chat
      // banner only ever showed this one in a compact, non-tappable chip.
      // ChatScreen's intent banner now shows each viewer their OWN listed
      // item vs. the other person's — which means this exact map can end up
      // rendered in the tappable "Offering" tile (via _showSwapProductDetail)
      // depending on who's viewing. Leaving these fields out made that
      // detail sheet look broken (title/image only, no condition/category/
      // location/description) whenever this product landed in that slot.
      final listedProduct = {
        'id': widget.productId,
        'title': widget.productData['title'] ?? '',
        'price': widget.productData['price'] ?? '',
        'images': (widget.productData['images'] as List?) ?? [],
        'condition': widget.productData['condition'] ?? '',
        'category': widget.productData['category'] ?? '',
        'location': widget.productData['location'] ?? '',
        'description': widget.productData['description'] ?? '',
      };

      final offeredProducts = swapProducts.map((p) => {
        'id': p['id'],
        'title': p['title'] ?? '',
        'price': p['price'] ?? '',
        'images': (p['images'] as List?) ?? [],
        'condition': p['condition'] ?? '',
        'category': p['category'] ?? '',
        'location': p['location'] ?? '',
        'description': p['description'] ?? '',
      }).toList();

      await _swapRequestService.createSwapRequest(
        toUserId: sellerId,
        toUserName: _sellerName!,
        toUserImage: _sellerImage!,
        listedProduct: listedProduct,
        offeredProducts: offeredProducts,
        // NEW: 'buy' requests carry no offered products; the seller sees
        // "wants to buy" instead of "wants to swap".
        requestType: isBuy ? 'buy' : 'swap',
        // NEW: null when the user skipped the extra offer.
        extraOffer: extraOffer,
      );

      if (!mounted) return;

      // FIX(dedup): refresh the existing-request check right after a
      // successful send, so the bottom bar flips to "Request already
      // sent" immediately — without this, the button stayed on "Send
      // swap request" until the page was reopened, which is exactly
      // the bug being fixed here.
      await _checkExistingRequest();
      if (!mounted) return;

      await showDialog(
        context: context,
        barrierColor: Colors.black.withOpacity(0.45),
        builder: (_) => Dialog(
          backgroundColor: Colors.transparent,
          insetPadding: const EdgeInsets.symmetric(horizontal: 32),
          child: Container(
            padding: const EdgeInsets.fromLTRB(24, 32, 24, 20),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(24),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withOpacity(0.12),
                  blurRadius: 24,
                  offset: const Offset(0, 8),
                ),
              ],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Icon in a soft circular badge instead of a bare icon
                Container(
                  width: 72,
                  height: 72,
                  decoration: BoxDecoration(
                    color: _T.teal.withOpacity(0.12),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    Icons.check_circle_rounded,
                    color: _T.teal,
                    size: 40,
                  ),
                ),
                const SizedBox(height: 20),
                const Text(
                  'Request sent',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 19,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.2,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  "$_sellerName will be notified. If they accept, you'll be able to chat.",
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 14.5,
                    height: 1.4,
                    color: Colors.grey.shade600,
                  ),
                ),
                const SizedBox(height: 24),
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton(
                    onPressed: () => Navigator.pop(context),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: _T.teal,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                      elevation: 0,
                    ),
                    child: const Text(
                      'Got it',
                      style: TextStyle(fontWeight: FontWeight.w600, fontSize: 15),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    } catch (e) {
      // Strip the "Exception: " prefix Dart adds automatically so the
      // dedup message (and any other thrown message) reads cleanly.
      _showSnack(e.toString().replaceFirst('Exception: ', ''));
      // FIX(dedup): if this failed specifically because a request already
      // existed (e.g. sent moments ago from another tab/device), refresh
      // state so the button reflects that instead of staying on "Send
      // swap request" and inviting another failed attempt.
      await _checkExistingRequest();
    } finally {
      if (mounted) setState(() => _isMessaging = false);
    }
  }

  void _showSnack(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(msg),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    ));
  }

  String _formatPrice(dynamic price) {
    if (price == null) return '0';
    final num p    = price is num ? price : num.tryParse(price.toString()) ?? 0;
    final String s = p.toStringAsFixed(0);
    if (s.length <= 3) return s;
    final last3    = s.substring(s.length - 3);
    final rest     = s.substring(0, s.length - 3);
    final commas   = rest.replaceAllMapped(
        RegExp(r'\B(?=(\d{2})+(?!\d))'), (m) => ',');
    return '$commas,$last3';
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// IMAGE CAROUSEL — isolated so swiping doesn't rebuild the rest of the page
// ─────────────────────────────────────────────────────────────────────────────
class _ImageCarousel extends StatefulWidget {
  final List images;
  final double height;
  const _ImageCarousel({required this.images, required this.height});

  @override
  State<_ImageCarousel> createState() => _ImageCarouselState();
}

class _ImageCarouselState extends State<_ImageCarousel> {
  int _currentImageIndex = 0;
  final PageController _pageController = PageController();

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final rl = _RL.of(context);
    final dpr = MediaQuery.of(context).devicePixelRatio;
    // FIX(perf): cap decode target to the box's actual on-screen pixel
    // height instead of letting each Image.network decode at full native
    // resolution before Flutter scales it down for display.
    final cacheH = (widget.height * dpr).round();

    return Padding(
      padding: EdgeInsets.fromLTRB(rl.hPad, 12, rl.hPad, 0),
      child: Column(
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(20),
            child: SizedBox(
              height: widget.height,
              width:  double.infinity,
              child: widget.images.isEmpty
                  ? Container(
                color: Colors.grey[200],
                child: const Center(
                  child: Icon(Icons.image_not_supported,
                      size: 60, color: Colors.grey),
                ),
              )
                  : PageView.builder(
                controller:  _pageController,
                itemCount:   widget.images.length,
                onPageChanged: (i) =>
                    setState(() => _currentImageIndex = i),
                itemBuilder: (_, i) => Image.network(
                  widget.images[i],
                  fit:   BoxFit.cover,
                  width: double.infinity,
                  cacheHeight: cacheH,
                  frameBuilder: (ctx, child, frame, _) {
                    if (frame == null) {
                      return Container(
                        color: Colors.grey[200],
                        child: const Center(
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: _T.purple),
                        ),
                      );
                    }
                    return child;
                  },
                  errorBuilder: (_, __, ___) => const Center(
                    child: Icon(Icons.broken_image,
                        size: 48, color: Colors.grey),
                  ),
                ),
              ),
            ),
          ),
          if (widget.images.length > 1) ...[
            const SizedBox(height: 10),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: List.generate(widget.images.length, (i) {
                final active = i == _currentImageIndex;
                return AnimatedContainer(
                  duration: const Duration(milliseconds: 250),
                  margin:   const EdgeInsets.symmetric(horizontal: 3),
                  width:    active ? 22 : 7,
                  height:   5,
                  decoration: BoxDecoration(
                    color:        active ? _T.purple : Colors.grey[300],
                    borderRadius: BorderRadius.circular(4),
                  ),
                );
              }),
            ),
          ],
        ],
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// SWAP SHEET
// ─────────────────────────────────────────────────────────────────────────────
// ─────────────────────────────────────────────────────────────────────────────
// NEW: CHOICE SHEET — shown first when "Send swap request" is tapped.
// Pops with the chosen _SwapChoice (or null if dismissed).
// ─────────────────────────────────────────────────────────────────────────────
class _SwapChoiceSheet extends StatelessWidget {
  const _SwapChoiceSheet();

  @override
  Widget build(BuildContext context) {
    final rl = _RL.of(context);
    return Container(
      decoration: const BoxDecoration(
        color:        Colors.white,
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: EdgeInsets.fromLTRB(rl.hPad, 14, rl.hPad, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 40, height: 4,
                  decoration: BoxDecoration(
                      color:        Colors.grey[300],
                      borderRadius: BorderRadius.circular(2)),
                ),
              ),
              const SizedBox(height: 18),
              const Text('How would you like to proceed?',
                  style: TextStyle(
                      fontSize:      18,
                      fontWeight:    FontWeight.w800,
                      color:         _T.textDark,
                      letterSpacing: -0.3)),
              const SizedBox(height: 4),
              Text('Choose one to continue',
                  style: TextStyle(fontSize: 12.5, color: Colors.grey[500])),
              const SizedBox(height: 18),
              _option(
                context,
                icon:     Icons.swap_horiz_rounded,
                color:    _T.teal,
                bg:       _T.tealLight,
                title:    'I Have a Product to Exchange',
                subtitle: 'Pick or add your product and send a swap request',
                choice:   _SwapChoice.haveProduct,
              ),
              const SizedBox(height: 12),
              _option(
                context,
                icon:     Icons.shopping_bag_outlined,
                color:    _T.purple,
                bg:       _T.lightPurple,
                title:    'I Don\'t Have a Product, but I Can Buy It',
                subtitle: 'Send a buy request to the seller. A one-time '
                    'lifetime access fee applies if you haven\'t paid it yet',
                choice:   _SwapChoice.buyIt,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _option(
      BuildContext context, {
        required IconData   icon,
        required Color      color,
        required Color      bg,
        required String     title,
        required String     subtitle,
        required _SwapChoice choice,
      }) {
    return Material(
      color: Colors.white,
      borderRadius: BorderRadius.circular(18),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: () => Navigator.pop(context, choice),
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: color.withOpacity(0.35), width: 1.5),
          ),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(11),
                decoration: BoxDecoration(
                    color: bg, borderRadius: BorderRadius.circular(14)),
                child: Icon(icon, color: color, size: 24),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title,
                        style: const TextStyle(
                            fontSize:   14.5,
                            fontWeight: FontWeight.w700,
                            color:      _T.textDark)),
                    const SizedBox(height: 3),
                    Text(subtitle,
                        style: const TextStyle(
                            fontSize: 12, height: 1.35, color: _T.textMid)),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              Icon(Icons.chevron_right_rounded, color: Colors.grey[400]),
            ],
          ),
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// NEW: EXTRA OFFER — optional step between "choose product" and the safety
// sheet. Pops with an _ExtraOfferResult ("none" when skipped) or null if the
// sheet was dismissed (which cancels sending).
// ─────────────────────────────────────────────────────────────────────────────
class _ExtraOfferResult {
  final String? type;                  // null = no extra offer | 'product' | 'cash'
  final Map<String, dynamic>? product; // the additional product ('product')
  final int? amount;                   // rupees ('cash')
  final String message;                // optional note, already trimmed

  const _ExtraOfferResult({
    this.type,
    this.product,
    this.amount,
    this.message = '',
  });

  const _ExtraOfferResult.none() : this();

  /// Shape stored on the swapRequests doc (see lib/chats/extra_offer.dart),
  /// or null when there's no extra offer.
  Map<String, dynamic>? toMap() {
    if (type == 'product') return {'type': 'product', 'message': message};
    if (type == 'cash')    return {'type': 'cash', 'amount': amount, 'message': message};
    return null;
  }
}

class _ExtraOfferSheet extends StatefulWidget {
  /// The user's other listed products (everything except the one already
  /// chosen as the main offer).
  final List<Map<String, dynamic>> otherProducts;
  const _ExtraOfferSheet({required this.otherProducts});

  @override
  State<_ExtraOfferSheet> createState() => _ExtraOfferSheetState();
}

class _ExtraOfferSheetState extends State<_ExtraOfferSheet> {
  String? _mode;            // null | 'product' | 'cash'
  String? _extraProductId;
  final _amountCtrl  = TextEditingController();
  final _messageCtrl = TextEditingController();

  @override
  void dispose() {
    _amountCtrl.dispose();
    _messageCtrl.dispose();
    super.dispose();
  }

  int? get _amount => int.tryParse(_amountCtrl.text.trim());

  bool get _valid {
    if (_mode == 'product') return _extraProductId != null;
    if (_mode == 'cash') {
      final a = _amount;
      return a != null && a > 0 && a <= kExtraOfferMaxAmount;
    }
    return false;
  }

  void _toggleMode(String mode) {
    setState(() {
      // Tapping the selected card again clears it (back to "no extra offer").
      _mode = _mode == mode ? null : mode;
    });
  }

  void _submit() {
    if (!_valid) return;
    Map<String, dynamic>? product;
    if (_mode == 'product') {
      product = widget.otherProducts
          .firstWhere((p) => p['id'] == _extraProductId);
    }
    Navigator.pop(
      context,
      _ExtraOfferResult(
        type:    _mode,
        product: product,
        amount:  _mode == 'cash' ? _amount : null,
        message: _messageCtrl.text.trim(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final rl          = _RL.of(context);
    final mq          = MediaQuery.of(context);
    final hasOthers   = widget.otherProducts.isNotEmpty;

    return Container(
      constraints: BoxConstraints(maxHeight: mq.size.height * 0.92),
      decoration: const BoxDecoration(
        color:        Colors.white,
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      // Lifts the whole sheet above the keyboard while typing.
      padding: EdgeInsets.only(bottom: mq.viewInsets.bottom),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(rl.hPad, 14, rl.hPad, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 40, height: 4,
                  decoration: BoxDecoration(
                      color:        Colors.grey[300],
                      borderRadius: BorderRadius.circular(2)),
                ),
              ),
              const SizedBox(height: 18),
              Row(children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color:        _T.lightPurple,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: const Icon(Icons.local_offer_outlined,
                      color: _T.purple, size: 22),
                ),
                const SizedBox(width: 12),
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Sweeten your offer',
                          style: TextStyle(
                              fontSize:   17,
                              fontWeight: FontWeight.w700,
                              color:      _T.textDark)),
                      SizedBox(height: 2),
                      Text('Optional — help them say yes',
                          style: TextStyle(fontSize: 12, color: _T.textLight)),
                    ],
                  ),
                ),
              ]),
              const SizedBox(height: 18),

              _modeCard(
                mode:     'product',
                icon:     Icons.add_box_outlined,
                title:    'I Can Add Another Product',
                subtitle: hasOthers
                    ? 'Include a second product in your offer'
                    : 'You have no other listed products',
                enabled:  hasOthers,
              ),
              const SizedBox(height: 10),
              _modeCard(
                mode:     'cash',
                icon:     Icons.currency_rupee_rounded,
                title:    'I Can Pay an Additional Amount',
                subtitle: 'Add some cash on top of your product',
                enabled:  true,
              ),

              // ── Product picker ────────────────────────────────────────
              if (_mode == 'product') ...[
                const SizedBox(height: 14),
                const Text('Which product?',
                    style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: _T.textDark)),
                const SizedBox(height: 8),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 220),
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount:  widget.otherProducts.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 8),
                    itemBuilder: (_, i) => _productRow(widget.otherProducts[i]),
                  ),
                ),
              ],

              // ── Amount ────────────────────────────────────────────────
              if (_mode == 'cash') ...[
                const SizedBox(height: 14),
                const Text('Additional amount',
                    style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: _T.textDark)),
                const SizedBox(height: 8),
                TextField(
                  controller:   _amountCtrl,
                  keyboardType: TextInputType.number,
                  inputFormatters: [
                    FilteringTextInputFormatter.digitsOnly,
                    LengthLimitingTextInputFormatter(7), // ≤ ₹99,99,999
                  ],
                  onChanged: (_) => setState(() {}),
                  decoration: _fieldDecoration(hint: 'e.g. 500', prefix: '₹ '),
                ),
              ],

              // ── Optional message (only once an extra is chosen) ──────
              if (_mode != null) ...[
                const SizedBox(height: 14),
                const Text('Message (optional)',
                    style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: _T.textDark)),
                const SizedBox(height: 8),
                TextField(
                  controller: _messageCtrl,
                  minLines:   2,
                  maxLines:   3,
                  maxLength:  kExtraOfferMaxMessage,
                  textCapitalization: TextCapitalization.sentences,
                  decoration: _fieldDecoration(
                    hint: _mode == 'cash'
                        ? 'e.g. I can pay this extra if you agree'
                        : 'e.g. I can also include my second item',
                  ),
                ),
              ],

              const SizedBox(height: 18),
              SizedBox(
                width: double.infinity,
                height: 50,
                child: ElevatedButton(
                  onPressed: _valid ? _submit : null,
                  style: ElevatedButton.styleFrom(
                    backgroundColor:         _T.purple,
                    foregroundColor:         Colors.white,
                    disabledBackgroundColor: _T.purple.withOpacity(0.35),
                    disabledForegroundColor: Colors.white70,
                    elevation: 0,
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14)),
                  ),
                  child: const Text('Add to my offer',
                      style: TextStyle(
                          fontSize: 15, fontWeight: FontWeight.w700)),
                ),
              ),
              const SizedBox(height: 6),
              SizedBox(
                width: double.infinity,
                child: TextButton(
                  onPressed: () =>
                      Navigator.pop(context, const _ExtraOfferResult.none()),
                  style: TextButton.styleFrom(foregroundColor: _T.textMid),
                  child: const Text('No thanks, send as is',
                      style: TextStyle(
                          fontSize: 13.5, fontWeight: FontWeight.w600)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  InputDecoration _fieldDecoration({required String hint, String? prefix}) {
    OutlineInputBorder border(Color c) => OutlineInputBorder(
      borderRadius: BorderRadius.circular(12),
      borderSide:   BorderSide(color: c),
    );
    return InputDecoration(
      hintText:   hint,
      hintStyle:  const TextStyle(color: _T.textLight, fontSize: 13),
      prefixText: prefix,
      filled:     true,
      fillColor:  Colors.grey.shade50,
      contentPadding:
      const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      enabledBorder: border(Colors.grey.shade200),
      focusedBorder: border(_T.purple),
    );
  }

  Widget _modeCard({
    required String   mode,
    required IconData icon,
    required String   title,
    required String   subtitle,
    required bool     enabled,
  }) {
    final selected = _mode == mode;
    return Opacity(
      opacity: enabled ? 1 : 0.5,
      child: Material(
        color: selected ? _T.lightPurple.withOpacity(0.6) : Colors.white,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: enabled ? () => _toggleMode(mode) : null,
          child: Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                color: selected ? _T.purple : Colors.grey.shade200,
                width: selected ? 1.6 : 1.2,
              ),
            ),
            child: Row(children: [
              Container(
                padding: const EdgeInsets.all(9),
                decoration: BoxDecoration(
                    color: _T.lightPurple,
                    borderRadius: BorderRadius.circular(12)),
                child: Icon(icon, color: _T.purple, size: 20),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title,
                        style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: _T.textDark)),
                    const SizedBox(height: 2),
                    Text(subtitle,
                        style: const TextStyle(
                            fontSize: 12, color: _T.textMid)),
                  ],
                ),
              ),
              Icon(
                selected
                    ? Icons.check_circle_rounded
                    : Icons.radio_button_unchecked_rounded,
                color: selected ? _T.purple : Colors.grey.shade400,
                size: 22,
              ),
            ]),
          ),
        ),
      ),
    );
  }

  Widget _productRow(Map<String, dynamic> p) {
    final selected = p['id'] == _extraProductId;
    final images   = (p['images'] as List?) ?? [];
    final imageUrl = images.isNotEmpty ? images.first as String? : null;
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: () => setState(() => _extraProductId = p['id'] as String?),
      child: Container(
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          color: selected ? _T.lightPurple.withOpacity(0.5) : Colors.white,
          border: Border.all(
              color: selected ? _T.purple : Colors.grey.shade200,
              width: selected ? 1.5 : 1),
        ),
        child: Row(children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: Container(
              width: 44, height: 44,
              color: Colors.grey[200],
              child: imageUrl != null && imageUrl.isNotEmpty
                  ? Image.network(
                imageUrl,
                fit: BoxFit.cover,
                cacheWidth: 132,
                errorBuilder: (_, __, ___) => const Icon(
                    Icons.image_not_supported, size: 18),
              )
                  : const Icon(Icons.image_outlined, size: 18),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              (p['title'] as String?)?.isNotEmpty == true
                  ? p['title'] as String
                  : 'Untitled',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: _T.textDark),
            ),
          ),
          Icon(
            selected
                ? Icons.check_circle_rounded
                : Icons.radio_button_unchecked_rounded,
            color: selected ? _T.purple : Colors.grey.shade400,
            size: 20,
          ),
        ]),
      ),
    );
  }
}

class _SwapSheet extends StatelessWidget {
  final List<Map<String, dynamic>> myProducts;
  final String?               selectedId;      // ← single nullable id
  final void Function(String) onToggle;
  final VoidCallback          onConfirm;
  // NEW: "Add a new product" — closes the sheet and opens the listing screen.
  final VoidCallback          onAddProduct;

  const _SwapSheet({
    required this.myProducts,
    required this.selectedId,
    required this.onToggle,
    required this.onConfirm,
    required this.onAddProduct,
  });

  @override
  Widget build(BuildContext context) {
    final rl       = _RL.of(context);
    final dpr      = MediaQuery.of(context).devicePixelRatio;
    final thumbCache = (rl.swapThumb * dpr).round();
    final hasSelection = selectedId != null;

    return DraggableScrollableSheet(
      initialChildSize: rl.isMobile ? 0.72 : 0.62,
      minChildSize:     0.4,
      maxChildSize:     rl.sheetMax,
      expand:           false,
      builder: (ctx, scroll) => Container(
        decoration: const BoxDecoration(
          color:        Colors.white,
          borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
        ),
        child: Column(children: [
          // Handle
          Container(
            width: 40, height: 4,
            margin: const EdgeInsets.only(top: 14, bottom: 4),
            decoration: BoxDecoration(
                color: Colors.grey[300],
                borderRadius: BorderRadius.circular(2)),
          ),

          // Header
          Padding(
            padding: EdgeInsets.fromLTRB(rl.hPad, 12, rl.hPad, 0),
            child: Row(children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color:        _T.lightPurple,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: const Icon(Icons.swap_horiz_rounded,
                    color: _T.purple, size: 22),
              ),
              const SizedBox(width: 12),
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Choose what to swap',
                        style: TextStyle(
                            fontSize:   17,
                            fontWeight: FontWeight.w700,
                            color:      _T.textDark)),
                    SizedBox(height: 2),
                    Text('Pick one product to offer',
                        style: TextStyle(fontSize: 12, color: _T.textLight)),
                  ],
                ),
              ),
              // NEW: add a product without leaving the swap flow.
              TextButton.icon(
                onPressed: onAddProduct,
                icon: const Icon(Icons.add_rounded, size: 18),
                label: const Text('Add new',
                    style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
                style: TextButton.styleFrom(
                  foregroundColor: _T.purple,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                ),
              ),
            ]),
          ),

          const SizedBox(height: 14),
          Divider(height: 1, color: Colors.grey.shade100),
          const SizedBox(height: 8),

          // List
          Expanded(
            child: myProducts.isEmpty
                ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    padding: const EdgeInsets.all(20),
                    decoration: const BoxDecoration(
                        color: _T.lightPurple, shape: BoxShape.circle),
                    child: const Icon(Icons.inventory_2_outlined,
                        size: 36, color: _T.purple),
                  ),
                  const SizedBox(height: 12),
                  const Text('No products listed yet',
                      style: TextStyle(
                          color:      _T.textMid,
                          fontSize:   15,
                          fontWeight: FontWeight.w600)),
                  const SizedBox(height: 4),
                  const Text('Add a product to propose a swap',
                      style: TextStyle(
                          color: _T.textLight, fontSize: 12)),
                  const SizedBox(height: 16),
                  ElevatedButton.icon(
                    onPressed: onAddProduct,
                    icon: const Icon(Icons.add_rounded, size: 18),
                    label: const Text('Add a product',
                        style: TextStyle(fontWeight: FontWeight.w700)),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: _T.purple,
                      foregroundColor: Colors.white,
                      elevation: 0,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 20, vertical: 12),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12)),
                    ),
                  ),
                ],
              ),
            )
                : ListView.separated(
              controller:  scroll,
              padding:     EdgeInsets.symmetric(
                  horizontal: rl.hPad, vertical: 4),
              itemCount:   myProducts.length,
              separatorBuilder: (_, __) => const SizedBox(height: 8),
              itemBuilder: (_, i) {
                final p        = myProducts[i];
                final id       = p['id'] as String;
                final selected = selectedId == id;          // ← single compare
                final imgs     = (p['images'] as List?) ?? [];
                final imgUrl   = imgs.isNotEmpty ? imgs[0] as String : null;

                return GestureDetector(
                  onTap: () => onToggle(id),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 200),
                    padding:  const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: selected ? _T.lightPurple : Colors.grey[50],
                      border: Border.all(
                        color: selected ? _T.purple : Colors.grey.shade200,
                        width: selected ? 2 : 1,
                      ),
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: Row(children: [
                      // Thumbnail
                      ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: Container(
                          width:  rl.swapThumb,
                          height: rl.swapThumb,
                          color:  Colors.grey[200],
                          child: imgUrl != null
                              ? Image.network(
                            imgUrl,
                            fit: BoxFit.cover,
                            // FIX(perf): same fix as the carousel — cap
                            // decode size to the actual thumbnail pixels
                            // instead of decoding the full photo for a
                            // ~60dp box, repeated for every row.
                            cacheWidth: thumbCache,
                            cacheHeight: thumbCache,
                          )
                              : const Icon(Icons.image_not_supported,
                              color: Colors.grey),
                        ),
                      ),
                      const SizedBox(width: 12),
                      // Info
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(p['title'] ?? 'Product',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontSize:   14,
                                    fontWeight: FontWeight.w600,
                                    color:      _T.textDark)),
                            const SizedBox(height: 4),
                            if ((p['condition'] ?? '').isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(top: 4),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 8, vertical: 3),
                                  decoration: BoxDecoration(
                                    color:        _T.lightPurple,
                                    borderRadius: BorderRadius.circular(20),
                                  ),
                                  child: Text(p['condition'],
                                      style: const TextStyle(
                                          fontSize:   10,
                                          color:      _T.purple,
                                          fontWeight: FontWeight.w600)),
                                ),
                              ),
                          ],
                        ),
                      ),
                      // Radio-style indicator (purple)
                      AnimatedContainer(
                        duration: const Duration(milliseconds: 200),
                        width: 26, height: 26,
                        decoration: BoxDecoration(
                          color: selected ? _T.purple : Colors.transparent,
                          border: Border.all(
                              color: selected
                                  ? _T.purple
                                  : Colors.grey.shade400,
                              width: 2),
                          borderRadius: BorderRadius.circular(13), // circle = radio
                        ),
                        child: selected
                            ? const Icon(Icons.check_rounded,
                            color: Colors.white, size: 16)
                            : null,
                      ),
                    ]),
                  ),
                );
              },
            ),
          ),

          // Confirm button — disabled until one item selected
          Padding(
            padding: EdgeInsets.fromLTRB(
                rl.hPad, 12, rl.hPad,
                MediaQuery.of(context).padding.bottom + 16),
            child: SizedBox(
              width:  double.infinity,
              height: 52,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: (!hasSelection || myProducts.isEmpty)
                      ? LinearGradient(colors: [
                    Colors.grey.shade400,
                    Colors.grey.shade500,
                  ])
                      : const LinearGradient(
                    colors: [Color(0xFF5800B3), Color(0xFF26004D)],
                  ),
                  borderRadius: BorderRadius.circular(16),
                  boxShadow: (!hasSelection || myProducts.isEmpty)
                      ? []
                      : [
                    BoxShadow(
                      color:      _T.purple.withOpacity(0.3),
                      blurRadius: 12,
                      offset:     const Offset(0, 4),
                    ),
                  ],
                ),
                child: ElevatedButton.icon(
                  onPressed: (hasSelection && myProducts.isNotEmpty)
                      ? onConfirm
                      : null,
                  icon: const Icon(Icons.swap_horiz_rounded,
                      color: Colors.white, size: 20),
                  label: Text(
                    hasSelection ? 'Swap 1 item' : 'Select an item to swap',
                    style: const TextStyle(
                        color:      Colors.white,
                        fontWeight: FontWeight.w600,
                        fontSize:   15),
                  ),
                  style: ElevatedButton.styleFrom(
                    backgroundColor:         Colors.transparent,
                    shadowColor:             Colors.transparent,
                    disabledBackgroundColor: Colors.transparent,
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16)),
                  ),
                ),
              ),
            ),
          ),
        ]),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// SAFETY CAUTION SHEET
// ─────────────────────────────────────────────────────────────────────────────
class _SafetyCautionSheet extends StatefulWidget {
  final VoidCallback onConfirm;
  // NEW: buy requests get their own wording — the swap copy says "Never pay
  // or ask for money", which would flatly contradict buying something.
  final bool isBuy;
  const _SafetyCautionSheet({required this.onConfirm, this.isBuy = false});

  @override
  State<_SafetyCautionSheet> createState() => _SafetyCautionSheetState();
}

class _SafetyCautionSheetState extends State<_SafetyCautionSheet> {
  bool _agreed = false;

  @override
  Widget build(BuildContext context) {
    final rl = _RL.of(context);

    return DraggableScrollableSheet(
      initialChildSize: rl.isMobile ? 0.82 : 0.72,
      minChildSize:     0.4,
      maxChildSize:     rl.sheetMax,
      expand:           false,
      builder: (ctx, scroll) => Container(
        decoration: const BoxDecoration(
          color:        Colors.white,
          borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
        ),
        child: Column(
          children: [
            // ── Handle ────────────────────────────────────────────────────
            Container(
              width: 40, height: 4,
              margin: const EdgeInsets.only(top: 14, bottom: 0),
              decoration: BoxDecoration(
                  color:        Colors.grey[300],
                  borderRadius: BorderRadius.circular(2)),
            ),

            // ── Scrollable body ───────────────────────────────────────────
            Expanded(
              child: ListView(
                controller: scroll,
                padding: EdgeInsets.fromLTRB(
                    rl.hPad, 20, rl.hPad, 0),
                children: [
                  // Header icon + title
                  Center(
                    child: Container(
                      width: 56, height: 56,
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                          colors: [Color(0xFF7B1FA2), Color(0xFF4A148C)],
                          begin:  Alignment.topLeft,
                          end:    Alignment.bottomRight,
                        ),
                        borderRadius: BorderRadius.circular(18),
                        boxShadow: [
                          BoxShadow(
                            color:      _T.purple.withOpacity(0.30),
                            blurRadius: 14,
                            offset:     const Offset(0, 6),
                          ),
                        ],
                      ),
                      child: const Icon(Icons.shield_outlined,
                          color: Colors.white, size: 26),
                    ),
                  ),
                  const SizedBox(height: 14),
                  // FIX: was `const Center(...)`, which can't contain the runtime
                  // value `widget.isBuy` (invalid_constant). Dropped the const.
                  Center(
                    child: Text(
                      widget.isBuy ? 'Before you buy' : 'Before you swap',
                      style: const TextStyle(
                          fontSize:      20,
                          fontWeight:    FontWeight.w800,
                          color:         _T.textDark,
                          letterSpacing: -0.4),
                    ),
                  ),
                  const SizedBox(height: 4),
                  Center(
                    child: Text(
                      'SwapNow keeps it safe — here\'s how',
                      style: TextStyle(
                          fontSize: 12.5,
                          color:    Colors.grey[500],
                          height:   1.4),
                    ),
                  ),
                  const SizedBox(height: 22),

                  // ── Rules ───────────────────────────────────────────────
                  _rule(
                    number: '1',
                    icon:   Icons.currency_rupee_rounded,
                    iconBg: const Color(0xFFFCEBEB),
                    iconFg: const Color(0xFFC62828),
                    title:  widget.isBuy
                        ? 'Pay the seller only in person'
                        : 'Exchanges only — no money',
                    body:   widget.isBuy
                        ? 'SwapNow doesn\'t handle payments between users. Agree the price in chat and pay only after you\'ve checked the item — never in advance.'
                        : 'SwapNow is for item-for-item swaps. Never pay or ask for money.',
                  ),
                  const SizedBox(height: 10),
                  _rule(
                    number: '2',
                    icon:   Icons.search_rounded,
                    iconBg: const Color(0xFFE8EAF6),
                    iconFg: const Color(0xFF283593),
                    title:  'Verify before you exchange',
                    body:   widget.isBuy
                        ? 'Check the item in person or via video call before agreeing to buy.'
                        : 'Check the item in person or via video call before agreeing to swap.',
                  ),
                  const SizedBox(height: 10),
                  _rule(
                    number: '3',
                    icon:   Icons.store_mall_directory_outlined,
                    iconBg: const Color(0xFFE0F2F1),
                    iconFg: const Color(0xFF00695C),
                    title:  'Meet in a safe public place',
                    body:   'Choose a busy, well-lit spot. Never meet alone in an unknown location.',
                  ),
                  const SizedBox(height: 10),
                  _rule(
                    number: '4',
                    icon:   Icons.info_outline_rounded,
                    iconBg: const Color(0xFFFFF8E1),
                    iconFg: const Color(0xFFF57F17),
                    title:  'SwapNow is a platform, not a guarantor',
                    body:   widget.isBuy
                        ? 'We connect users but aren\'t responsible for purchases or disputes.'
                        : 'We connect users but aren\'t responsible for exchanges or disputes.',
                  ),
                  const SizedBox(height: 22),

                  // ── Agree row ───────────────────────────────────────────
                  GestureDetector(
                    onTap: () => setState(() => _agreed = !_agreed),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 180),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 14, vertical: 13),
                      decoration: BoxDecoration(
                        color: _agreed
                            ? _T.lightPurple
                            : Colors.grey.shade100,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: _agreed
                              ? _T.purple.withOpacity(0.45)
                              : Colors.grey.shade300,
                          width: _agreed ? 1.5 : 1,
                        ),
                      ),
                      child: Row(children: [
                        AnimatedContainer(
                          duration: const Duration(milliseconds: 180),
                          width: 22, height: 22,
                          decoration: BoxDecoration(
                            color: _agreed ? _T.purple : Colors.transparent,
                            border: Border.all(
                                color: _agreed ? _T.purple : Colors.grey,
                                width: 2),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: _agreed
                              ? const Icon(Icons.check_rounded,
                              color: Colors.white, size: 14)
                              : null,
                        ),
                        const SizedBox(width: 12),
                        const Expanded(
                          child: Text(
                            'I\'ve read these rules and want to continue',
                            style: TextStyle(
                                fontSize:   13,
                                fontWeight: FontWeight.w600,
                                color:      _T.textDark,
                                height:     1.35),
                          ),
                        ),
                      ]),
                    ),
                  ),
                  const SizedBox(height: 16),
                ],
              ),
            ),

            // ── Sticky bottom button ──────────────────────────────────────
            Container(
              padding: EdgeInsets.fromLTRB(
                  rl.hPad, 12, rl.hPad,
                  MediaQuery.of(context).padding.bottom + 20),
              decoration: BoxDecoration(
                color: Colors.white,
                boxShadow: [
                  BoxShadow(
                    color:      Colors.black.withOpacity(0.05),
                    blurRadius: 12,
                    offset:     const Offset(0, -4),
                  ),
                ],
              ),
              child: SizedBox(
                width:  double.infinity,
                height: 52,
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  decoration: BoxDecoration(
                    gradient: _agreed
                        ? const LinearGradient(
                      colors: [Color(0xFF5800B3), Color(0xFF26004D)],
                      begin:  Alignment.centerLeft,
                      end:    Alignment.centerRight,
                    )
                        : LinearGradient(colors: [
                      Colors.grey.shade300,
                      Colors.grey.shade400,
                    ]),
                    borderRadius: BorderRadius.circular(16),
                    boxShadow: _agreed
                        ? [
                      BoxShadow(
                        color:      _T.purple.withOpacity(0.35),
                        blurRadius: 14,
                        offset:     const Offset(0, 6),
                      ),
                    ]
                        : [],
                  ),
                  child: ElevatedButton.icon(
                    onPressed: _agreed ? widget.onConfirm : null,
                    icon: const Icon(Icons.chat_bubble_outline_rounded,
                        color: Colors.white, size: 18),
                    label: const Text(
                      'Send Request',
                      style: TextStyle(
                          color:         Colors.white,
                          fontSize:      15,
                          fontWeight:    FontWeight.w600,
                          letterSpacing: 0.2),
                    ),
                    style: ElevatedButton.styleFrom(
                      backgroundColor:         Colors.transparent,
                      shadowColor:             Colors.transparent,
                      disabledBackgroundColor: Colors.transparent,
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16)),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _rule({
    required String   number,
    required IconData icon,
    required Color    iconBg,
    required Color    iconFg,
    required String   title,
    required String   body,
  }) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color:        Colors.white,
        borderRadius: BorderRadius.circular(14),
        border:       Border.all(color: Colors.grey.shade100, width: 1.5),
        boxShadow: [
          BoxShadow(
            color:      Colors.black.withOpacity(0.04),
            blurRadius: 10,
            offset:     const Offset(0, 3),
          ),
        ],
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        // Numbered icon
        Stack(
          clipBehavior: Clip.none,
          children: [
            Container(
              width: 42, height: 42,
              decoration: BoxDecoration(
                  color: iconBg, borderRadius: BorderRadius.circular(12)),
              child: Icon(icon, color: iconFg, size: 20),
            ),
            Positioned(
              top: -5, right: -5,
              child: Container(
                width: 17, height: 17,
                decoration: BoxDecoration(
                  color:  _T.purple,
                  shape:  BoxShape.circle,
                  border: Border.all(color: Colors.white, width: 1.5),
                ),
                child: Center(
                  child: Text(
                    number,
                    style: const TextStyle(
                        color:      Colors.white,
                        fontSize:   9,
                        fontWeight: FontWeight.w800),
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(width: 14),
        // Text
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title,
                  style: const TextStyle(
                      fontSize:   13.5,
                      fontWeight: FontWeight.w700,
                      color:      _T.textDark,
                      height:     1.2)),
              const SizedBox(height: 4),
              Text(body,
                  style: TextStyle(
                      fontSize: 12,
                      color:    Colors.grey[600],
                      height:   1.5)),
            ],
          ),
        ),
      ]),
    );
  }
}