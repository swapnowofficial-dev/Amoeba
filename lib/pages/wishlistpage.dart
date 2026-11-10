import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import '../user_product/model/user_product_listing.dart';
import '../user_product/product_lists.dart';
import '../services/wishlist_service.dart';

// ---------------------------------------------------------------------------
// WishlistPage – converted to StatefulWidget for safe context usage and
// proper stream lifecycle management.
// ---------------------------------------------------------------------------
class WishlistPage extends StatefulWidget {
  const WishlistPage({super.key});

  @override
  State<WishlistPage> createState() => _WishlistPageState();
}

class _WishlistPageState extends State<WishlistPage> {
  // ── Firestore & Auth ──────────────────────────────────────────────────────
  final FirebaseFirestore _db = FirebaseFirestore.instance;
  final FirebaseAuth _auth = FirebaseAuth.instance;

  // Cached reference so we never call currentUser! in build-time callbacks
  late final String _uid;

  // Shared, app-wide wishlist state (ONE Firestore listener for Home +
  // this page). Favourite ids arrive newest-saved-first.
  final WishlistService _wishlist = WishlistService.instance;

  // Product docs for the wishlisted ids, cached for the life of this page.
  // OLD: every wishlist snapshot — and, because the stream was a getter
  // evaluated inside build(), every setState — re-subscribed and re-read
  // EVERY wishlisted product. NEW: a product is read once; later changes to
  // the wishlist only read ids we haven't fetched yet.
  // Value null = confirmed missing (product deleted) → silently skipped,
  // exactly like the old `!productSnap.exists` branch.
  final Map<String, Map<String, dynamic>?> _products = {};
  final Set<String> _fetching = {};
  bool _fetchFailed = false;

  // Current user's own coordinates — fetched once so every card in the
  // grid can show "distance to this listing's owner" without each item
  // re-reading the user's profile doc.
  double? _myLat;
  double? _myLng;

  @override
  void initState() {
    super.initState();
    // FIX: obtain uid once; avoids repeated nullable-bang inside callbacks
    _uid = _auth.currentUser!.uid;
    _wishlist.acquire();
    _wishlist.favoriteIds.addListener(_onIdsChanged);
    _onIdsChanged(); // ids may already be loaded (opened from Home)
    _loadMyLocation();
  }

  @override
  void dispose() {
    _wishlist.favoriteIds.removeListener(_onIdsChanged);
    _wishlist.release();
    super.dispose();
  }

  Future<void> _loadMyLocation() async {
    try {
      final doc = await _db.collection('users').doc(_uid).get();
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
      // Distance badges just won't show — not worth surfacing an error for.
    }
  }

  /// Distance (km) from the current user to a listing's stored lat/lng, or
  /// null when either side is missing. Kept a plain sync helper since both
  /// coordinates are already loaded/available by the time cards build.
  double? _distanceKmTo(Map<String, dynamic> data) {
    if (_myLat == null || _myLng == null) return null;
    final lat = data['lat'];
    final lng = data['lng'];
    if (lat == null || lng == null) return null;
    return Geolocator.distanceBetween(
        _myLat!, _myLng!, (lat as num).toDouble(), (lng as num).toDouble()) /
        1000;
  }

  // ── Product loading ───────────────────────────────────────────────────────
  /// Fetches only the wishlisted products we don't have yet, up to 30 per
  /// query (`whereIn` on document id). Safe to call repeatedly.
  Future<void> _onIdsChanged() async {
    final missing = _wishlist.favoriteIds.value
        .where((id) => !_products.containsKey(id) && !_fetching.contains(id))
        .toList();
    if (missing.isEmpty) return;
    _fetching.addAll(missing);
    if (mounted) setState(() => _fetchFailed = false);

    try {
      for (var i = 0; i < missing.length; i += 30) {
        final chunk =
            missing.sublist(i, i + 30 > missing.length ? missing.length : i + 30);
        final snap = await _db
            .collection('UserProductList')
            .where(FieldPath.documentId, whereIn: chunk)
            .get();
        final found = <String>{};
        for (final d in snap.docs) {
          found.add(d.id);
          _products[d.id] = d.data();
        }
        for (final id in chunk) {
          if (!found.contains(id)) _products[id] = null; // deleted product
        }
      }
    } catch (_) {
      _fetchFailed = true;
    } finally {
      _fetching.removeAll(missing);
      if (mounted) setState(() {});
    }
  }

  /// Retry after a failed product fetch.
  void _retryFetch() => _onIdsChanged();

  // ── Actions ───────────────────────────────────────────────────────────────
  /// Removes the item. The card disappears immediately (optimistic update in
  /// WishlistService); if the write fails the service restores it and we show
  /// the error. Double-taps are ignored inside the service.
  Future<void> _removeFromWishlist(Map<String, dynamic> item) async {
    final id = item['id'] as String;
    final ok = await _wishlist.toggle(id);
    if (!mounted) return;
    if (ok) {
      _showRemovedSnack();
    } else {
      _showErrorSnack();
    }
  }

  void _showRemovedSnack() {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: const Row(
            children: [
              Icon(Icons.favorite_border, color: Colors.white, size: 18),
              SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Removed from wishlist',
                  style: TextStyle(
                    fontSize: 13,
                    color: Colors.white,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
          backgroundColor: const Color(0xFFB00020),
          behavior: SnackBarBehavior.floating,
          shape:
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          margin:
          const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          duration: const Duration(seconds: 2),
        ),
      );
  }

  void _showErrorSnack() {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: const Row(
            children: [
              Icon(Icons.error_outline, color: Colors.white, size: 18),
              SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Could not remove item. Please try again.',
                  style: TextStyle(
                    fontSize: 13,
                    color: Colors.white,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
          backgroundColor: const Color(0xFF333333),
          behavior: SnackBarBehavior.floating,
          shape:
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          margin:
          const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          duration: const Duration(seconds: 3),
        ),
      );
  }

  // ── UI Helpers ────────────────────────────────────────────────────────────
  /// Trust / assurance banner shown at the very bottom of the wishlist.
  Widget _buildTrustBanner() {
    return Container(
      width: double.infinity,
      color: Colors.white,
      child: Image.asset(
        'assets/images/trust-banner.png',
        width: double.infinity,
        fit: BoxFit.fitWidth,
        // RELIABILITY: silent fallback — hides banner if asset is missing
        errorBuilder: (_, __, ___) => const SizedBox.shrink(),
      ),
    );
  }

  Widget _buildEmptyState(bool isSmall) {
    final accent = const Color(0xFFE91E63);
    final iconSize = isSmall ? 52.0 : 64.0;

    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 40),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Layered tinted badge — soft outer ring + solid inner
            // circle, matching the empty-state pattern used across
            // chats/wishlist/payments/listings/support.
            Stack(
              alignment: Alignment.center,
              children: [
                Container(
                  width: iconSize + 56,
                  height: iconSize + 56,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: accent.withOpacity(0.06),
                  ),
                ),
                Container(
                  width: iconSize + 36,
                  height: iconSize + 36,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: accent.withOpacity(0.10),
                  ),
                ),
                Container(
                  width: iconSize + 20,
                  height: iconSize + 20,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: accent.withOpacity(0.14),
                  ),
                  child: Icon(
                    Icons.favorite_border_rounded,
                    size: iconSize * 0.5,
                    color: accent,
                  ),
                ),
              ],
            ),
            SizedBox(height: isSmall ? 16 : 20),
            Text(
              'Your wishlist is empty',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Colors.grey[800],
                fontSize: isSmall ? 15 : 16,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Tap the heart on any item to save it here',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Colors.grey[500],
                fontSize: isSmall ? 12 : 13,
                height: 1.4,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildErrorState({VoidCallback? onRetry}) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.wifi_off_rounded, size: 52, color: Colors.grey[300]),
          const SizedBox(height: 16),
          Text(
            'Something went wrong.\nPlease check your connection.',
            textAlign: TextAlign.center,
            style: TextStyle(
              color: Colors.grey[400],
              fontSize: 14,
              fontWeight: FontWeight.w500,
            ),
          ),
          if (onRetry != null)
            TextButton(onPressed: onRetry, child: const Text('Retry')),
        ],
      ),
    );
  }

  // ── Build ─────────────────────────────────────────────────────────────────
  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width; // PERFORMANCE: sizeOf avoids full rebuild on padding/orientation changes
    final isSmall = width < 360;
    final isTablet = width >= 600;

    final crossAxisCount = isTablet ? 3 : 2;
    final gridAspectRatio = isTablet ? 0.78 : (isSmall ? 0.70 : 0.75);
    final gridPadding = isTablet ? 16.0 : 12.0;
    final gridSpacing = isTablet ? 14.0 : 12.0;

    return Scaffold(
      backgroundColor: Colors.white,
      appBar: AppBar(
        scrolledUnderElevation: 0,
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.white,
        elevation: 0,
        centerTitle: true,
        title: const Text(
          'Wishlist',
          style: TextStyle(
            color: Colors.black,
            fontSize: 18,
            fontWeight: FontWeight.w600,
          ),
        ),
        bottom: const PreferredSize(
          preferredSize: Size.fromHeight(1),
          child: Divider(height: 1, thickness: 1, color: Color(0xFFF0ECFF)),
        ),
        leading: IconButton(
          icon:
          const Icon(Icons.arrow_back_ios, color: Colors.black, size: 18),
          onPressed: () => Navigator.pop(context),
        ),
      ),
      body: ListenableBuilder(
        listenable: Listenable.merge(
            [_wishlist.favoriteIds, _wishlist.isReady, _wishlist.hasError]),
        builder: (context, _) {
          final ids = _wishlist.favoriteIds.value;

          // The shared wishlist listener failed and we have nothing to show.
          if (_wishlist.hasError.value && ids.isEmpty) {
            return _buildErrorState(onRetry: _wishlist.retry);
          }

          // Waiting for the first wishlist snapshot.
          if (!_wishlist.isReady.value && ids.isEmpty) {
            return const Center(
              child: CircularProgressIndicator(color: Color(0xFF6A00FF)),
            );
          }

          // Newest-saved first (order comes from WishlistService); products
          // that were deleted (null) or are still loading are skipped.
          final wishlist = <Map<String, dynamic>>[
            for (final id in ids)
              if (_products[id] != null)
                <String, dynamic>{
                  'type': 'user',
                  'id': id,
                  'data': _products[id],
                },
          ];

          if (wishlist.isEmpty) {
            // RELIABILITY: explicit error state (product fetch failed).
            if (_fetchFailed) return _buildErrorState(onRetry: _retryFetch);
            // Products still being fetched → loader, not a false "empty".
            if (_fetching.isNotEmpty ||
                ids.any((id) => !_products.containsKey(id))) {
              return const Center(
                child: CircularProgressIndicator(color: Color(0xFF6A00FF)),
              );
            }
            return _buildEmptyState(isSmall);
          }

          // SCALABILITY: Column + Expanded so the trust banner always sits
          // below the scrollable grid without overlapping content.
          return Column(
            children: [
              Expanded(
                child: GridView.builder(
                  padding: EdgeInsets.all(gridPadding),
                  itemCount: wishlist.length,
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: crossAxisCount,
                    mainAxisSpacing: gridSpacing,
                    crossAxisSpacing: gridSpacing,
                    childAspectRatio: gridAspectRatio,
                  ),
                  itemBuilder: (context, index) {
                    final item = wishlist[index];
                    final data =
                        item['data'] as Map<String, dynamic>? ?? {};

                    // FIX: safe cast — avoids runtime crash when field type
                    // unexpectedly differs from List
                    final images = data['images'] is List
                        ? data['images'] as List<dynamic>
                        : <dynamic>[];

                    final productId = item['id'] as String;

                    return UserProductListing(
                      imageUrl: images.isNotEmpty
                          ? images.first as String
                          : '', // RELIABILITY: empty string triggers errorBuilder instead of crash
                      title: (data['title'] as String?) ?? 'Unnamed Product',
                      price: data['price'],
                      condition: data['condition'],
                      location: data['location'],
                      distanceKm: _distanceKmTo(data),
                      // Wishlist is an "other page" — pair the distance
                      // value with the owner's location in one badge.
                      showDistanceWithLocation: true,
                      // Everything on this page is a favourite; removal is
                      // optimistic, so the card simply leaves the list.
                      isFavorite: true,
                      onPressed: () => Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) =>
                              UserProductDetailsPage(productId: productId, productData: data),
                        ),
                      ),
                      onFavoriteToggle: () => _removeFromWishlist(item),
                    );
                  },
                ),
              ),

              // ── Trust banner (always visible, below scroll area) ──────────
              _buildTrustBanner(),
            ],
          );
        },
      ),
    );
  }
}