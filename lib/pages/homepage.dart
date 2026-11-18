import 'dart:async';
import 'dart:convert';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:amoeba/pages/wishlistpage.dart';
import 'package:amoeba/pages/profilepage_screen.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_svg/svg.dart';
import 'package:geocoding/geocoding.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import '../user_product/product_lists.dart';
import '../user_product/model/user_product_listing.dart';
import '../Advertisement/location_ad.dart';
import '../services/paged_feed.dart';
import '../services/product_feed.dart';
import '../services/wishlist_service.dart';

/// Centralised breakpoints — tweak once, affects everything.
class _BP {
  static bool isTablet(BuildContext ctx) =>
      MediaQuery.of(ctx).size.width >= 600;
  static bool isDesktop(BuildContext ctx) =>
      MediaQuery.of(ctx).size.width >= 900;

  static double hPad(BuildContext ctx) => isTablet(ctx) ? 28.0 : 18.0;
  static double headerHeight(BuildContext ctx) => isTablet(ctx) ? 280.0 : 230.0;

  static double fontSize(BuildContext ctx, double base) {
    if (isDesktop(ctx)) return base * 1.2;
    if (isTablet(ctx)) return base * 1.1;
    return base;
  }

  static int gridCols(BuildContext ctx) {
    if (isDesktop(ctx)) return 4;
    if (isTablet(ctx)) return 3;
    return 2;
  }

  static double cardAspectRatio(BuildContext ctx) =>
      isTablet(ctx) ? 0.72 : 0.75;

  static double avatarRadius(BuildContext ctx) => isTablet(ctx) ? 38.0 : 30.0;
  static double iconBtnSize(BuildContext ctx) => isTablet(ctx) ? 24.0 : 20.0;
  static double searchFontSize(BuildContext ctx) =>
      isTablet(ctx) ? 15.0 : 14.0;
}

/// Updated category list.
const List<String> _kCategories = [
  'Books',
  'Courses',
  'Laptops',
  'Mobile Phones',
  'Electronics',
  'Vehicles',
  'Cycles',
  'Kitchen',
  'Home Decor',
  'Toys',
  'Sports & Fitness',
  'Plants & Gardening',
  'Pets & Pet Items',
  'Furniture',
  'Agriculture Equipment',
  'Tools & Hardware',
  'Automotive',
  'Clothes',
  'Personal Care & Beauty',
  'Musical Instruments',
  'Paints',
  'Other',
];

// ─── Brand colours ────────────────────────────────────────────────────────────
const Color _kPrimary = Color(0xFF5800B3);
const Color _kPrimaryDark = Color(0xFF26004D);

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final Map<String, double> _distanceCache = {};
  // Hard cap so a long session with many distinct locations can't let this
  // map grow unbounded — cheap perf/memory guardrail.
  static const int _distanceCacheCap = 500;

  String userLocation = "";
  double? userLat;
  double? userLng;
  String? _profileImageUrl;
  List<String> _selectedFilters = [];

  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = "";
  String name = "";

  Timer? _debounce;
  List<Map<String, dynamic>> _processedItems = [];

  bool _isProcessingItems = false;
  // Set when a Firestore snapshot arrives while _processItems is already
  // running for a previous snapshot. Without this, that update would just
  // be silently dropped (the `if (_isProcessingItems) return;` guard below
  // had no retry), which is why newly added items sometimes didn't show up
  // until a manual pull-to-refresh forced a fresh call at a moment nothing
  // was in flight. Now the latest pending docs are remembered and
  // processed immediately once the in-flight run finishes.
  List<QueryDocumentSnapshot>? _pendingDocs;
  List<QueryDocumentSnapshot>? _lastDocs;
  String _lastDocsFingerprint = '';

  // Fingerprint of the docs that _processItems has actually FINISHED
  // processing (stamped inside the setState at the end of _processItems).
  // Comparing this against `_lastDocsFingerprint` (which is set the
  // instant new docs are SEEN, synchronously during build) gives a
  // reliable "processing is still pending" signal that doesn't depend on
  // `_isProcessingItems` having flipped true yet — see the big comment in
  // `_buildProductStream` for why that distinction matters.
  String _processedFingerprint = '';

  // Count of listings that are neither the current user's own nor
  // 'exchanged' — computed BEFORE the search/category filters are
  // applied. Used to tell "nothing is actually available" (all
  // remaining docs are exchanged/own) apart from "a search or filter
  // narrowed an otherwise-non-empty list down to zero", since those two
  // cases need different empty-state artwork (see _buildProductStream).
  int _availableCount = 0;

  // ── Pagination (Firestore cursor pagination — see ProductFeed) ────────────
  // OLD: one live listener over limit(200) + a client-side "show 10 more"
  // counter (_visibleCount). All 200 docs were read/held up front.
  // NEW: `_feed` keeps a live listener on only the newest 24 products and
  // fetches older pages with one-time startAfterDocument reads as the user
  // scrolls. Pages are merged by id, so nothing is duplicated or re-downloaded.
  late PagedFeed<ProductDoc> _feed;

  // The search box and distance cut-off (100 km) are applied on the client,
  // so a freshly fetched page can contribute few or zero visible cards. When
  // fewer than this many cards are eligible, the next page is fetched
  // automatically instead of leaving the user staring at a near-empty screen.
  static const int _kMinEligible = 12;

  // Max consecutive automatic page fetches per trigger (filter change,
  // search, refresh, first load). Bounds worst-case reads when a narrow
  // search matches almost nothing. A real scroll to the bottom always works
  // and re-arms the budget.
  static const int _kAutoFetchBudget = 4;
  int _autoBudget = _kAutoFetchBudget;

  // Cards that passed the filters AND are within the 100 km visibility cap.
  int _eligibleCount = 0;
  // Identity of the last items list we turned into _processedItems, so a
  // notify that only toggled loading flags doesn't trigger reprocessing.
  List<QueryDocumentSnapshot>? _lastItemsRef;

  final ScrollController _scrollController = ScrollController();
  bool _showPinnedSearch = false;

  // Wishlist state now lives in the app-wide WishlistService: ONE shared
  // Firestore listener for Home + Wishlist (+ anything else), exposed as a
  // ValueNotifier<Set<String>> so only heart icons rebuild on change.
  final WishlistService _wishlist = WishlistService.instance;

  // ─── Lifecycle ────────────────────────────────────────────────────────────

  @override
  void initState() {
    super.initState();
    // Product list renders immediately via the paged feed below —
    // location/profile data loads quietly in the background and patches
    // in (header text, distance sorting) whenever it's ready, without
    // blocking the first frame or the product grid.
    _createFeed();
    _fetchUserData();
    _wishlist.acquire();
    _searchController.addListener(_onSearchChanged);
    _scrollController.addListener(_onScroll);
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _distanceCache.clear();
    _wishlist.release();
    _feed
      ..removeListener(_onFeedChanged)
      ..dispose(); // cancels the live head listener
    _searchController
      ..removeListener(_onSearchChanged)
      ..dispose();
    _scrollController
      ..removeListener(_onScroll)
      ..dispose();
    super.dispose();
  }

  // ─── Paged feed wiring ────────────────────────────────────────────────────

  /// (Re)creates the feed for the current category selection. Called once
  /// from initState and again only when the category filter changes — NEVER
  /// on scroll, so scrolling can't create listeners.
  void _createFeed() {
    final old = _isFeedInitialised ? _feed : null;
    old?.removeListener(_onFeedChanged);

    _feed = ProductFeed.create(categories: _selectedFilters.toSet())
      ..addListener(_onFeedChanged)
      ..start();
    _isFeedInitialised = true;

    _autoBudget = _kAutoFetchBudget;
    _lastItemsRef = null;
    _lastDocs = null;
    _lastDocsFingerprint = '';
    _processedFingerprint = '';
    _processedItems = [];
    _eligibleCount = 0;
    _availableCount = 0;

    // Dispose after the frame so a ListenableBuilder still holding the old
    // notifier can detach cleanly first.
    if (old != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
    }
  }

  bool _isFeedInitialised = false;

  /// Runs on every feed notification (new products, page loaded, errors…).
  /// Only re-processes when the actual item list changed.
  void _onFeedChanged() {
    if (!mounted) return;
    final items = _feed.items;
    if (identical(items, _lastItemsRef)) return; // only loading flags changed
    _lastItemsRef = items;

    final fp = _fingerprint(items);
    if (fp == _lastDocsFingerprint) return; // same docs/status — skip
    _lastDocsFingerprint = fp;
    _lastDocs = items;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _processItems(items);
    });
  }

  /// After each processing run: if the screen would be (nearly) empty and
  /// more pages exist, fetch the next one automatically (bounded budget).
  void _maybeAutoLoadMore() {
    if (!mounted) return;
    if (!_feed.hasMore || _feed.isLoadingMore || _feed.isInitialLoading) return;
    if (_feed.loadMoreError != null || _feed.error != null) return;

    final needsMore = _eligibleCount < _kMinEligible;
    final shortContent = _scrollController.hasClients &&
        _scrollController.position.maxScrollExtent -
            _scrollController.position.pixels <
            400;
    if ((needsMore || shortContent) && _autoBudget > 0) {
      _autoBudget--;
      _feed.loadMore();
    }
  }

  /// User-initiated retry of a failed "load older" request.
  void _retryLoadMore() {
    _autoBudget = _kAutoFetchBudget;
    _feed.loadMore();
  }

  void _onScroll() {
    if (!mounted) return;
    final threshold = _BP.headerHeight(context) - kToolbarHeight - 10;
    final shouldShow = _scrollController.offset > threshold;
    if (shouldShow != _showPinnedSearch) {
      setState(() => _showPinnedSearch = shouldShow);
    }

    // Near the bottom → ask for the next page. PagedFeed ignores the call if
    // a request is already running or nothing is left, and we skip it while
    // a "load older" error is showing so a failing network isn't hammered on
    // every scroll tick (the footer's Retry button is the way out).
    if (_scrollController.position.pixels >=
        _scrollController.position.maxScrollExtent - 400 &&
        _feed.loadMoreError == null) {
      _autoBudget = _kAutoFetchBudget;
      _feed.loadMore();
    }
  }

  void _onSearchChanged() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 350), () {
      if (!mounted) return;
      final newQuery = _searchController.text.trim().toLowerCase();
      if (newQuery == _searchQuery) return;
      setState(() {
        _searchQuery = newQuery;
      });
      _autoBudget = _kAutoFetchBudget;
      if (_lastDocs != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _processItems(_lastDocs!);
        });
      }
    });
  }

  // ─── Refresh ──────────────────────────────────────────────────────────────

  /// Pull-to-refresh handler. Re-checks the user's location (in case it
  /// changed), clears stale distance/geocode caching, and restarts the feed
  /// from page one (older pages are dropped — they are not live, so this is
  /// how deletions/status changes in already-scrolled pages get picked up).
  Future<void> _handleRefresh() async {
    _distanceCache.clear();
    _autoBudget = _kAutoFetchBudget;
    await Future.wait([
      _fetchUserData(),
      _feed.refresh(),
    ]);
    if (mounted && _lastDocs != null) {
      await _processItems(_lastDocs!);
    }
  }

  // ─── Location ─────────────────────────────────────────────────────────────

  Future<void> _fetchUserData() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;

    try {
      final doc = await FirebaseFirestore.instance
          .collection('users')
          .doc(user.uid)
          .get();
      if (!doc.exists) return;

      final data = doc.data();
      if (data == null) return;

      final fetchedName = (data['name'] as String?) ?? '';
      final fetchedImage = data['profileImage'] as String?;

      // Push name to UI immediately — don't wait on geocoding.
      if (mounted) {
        setState(() {
          name = fetchedName;
          _profileImageUrl = fetchedImage;
        });
      }

      final loc = data['location'];
      final topLat = data['lat'];
      final topLng = data['lng'];

      // FIX(consistency): the profile page saves the user's own
      // coordinates as top-level 'lat'/'lng' fields (see profilepage.dart)
      // — the exact same fields product docs use, and the exact same
      // fields the details/wishlist pages read directly. This branch used
      // to skip those and always re-geocode the 'location' text through
      // the device's geocoder instead, which can land on a different
      // point than the one originally picked when the address was saved
      // (different geocoding backend/precision) — that drift is what was
      // making home's distance disagree with the details page's, even for
      // the exact same two users/products. Preferring the stored fields
      // makes every screen agree on "where am I" the same way they
      // already agree on "where is this listing".
      if (topLat != null && topLng != null) {
        final latVal = (topLat as num).toDouble();
        final lngVal = (topLng as num).toDouble();
        if (mounted) {
          setState(() {
            userLat = latVal;
            userLng = lngVal;
            if (loc is String && loc.isNotEmpty) userLocation = loc;
          });
          if (_lastDocs != null) _processItems(_lastDocs!);
        }
        if (loc == null || (loc is String && loc.isEmpty)) {
          try {
            final p = await placemarkFromCoordinates(latVal, lngVal);
            if (mounted) {
              setState(() {
                userLocation =
                p.isNotEmpty ? (p.first.locality ?? 'Unknown') : 'Unknown';
              });
            }
          } catch (_) {}
        }
      } else if (loc is String && loc.isNotEmpty) {
        // No stored coordinates at all (older profile, saved before the
        // lat/lng fields existed) — geocoding the text is the only option.
        if (mounted) setState(() => userLocation = loc);
        try {
          final geo = await locationFromAddress(loc);
          if (geo.isNotEmpty && mounted) {
            setState(() {
              userLat = geo.first.latitude;
              userLng = geo.first.longitude;
            });
            if (_lastDocs != null) _processItems(_lastDocs!);
          }
        } catch (_) {}
      } else if (loc is Map) {
        final lat = loc['lat'];
        final lng = loc['lng'];
        if (lat != null && lng != null) {
          final latVal = (lat as num).toDouble();
          final lngVal = (lng as num).toDouble();
          if (mounted) {
            setState(() {
              userLat = latVal;
              userLng = lngVal;
            });
            if (_lastDocs != null) _processItems(_lastDocs!);
          }
          try {
            final p = await placemarkFromCoordinates(latVal, lngVal);
            if (mounted) {
              setState(() {
                userLocation =
                p.isNotEmpty ? (p.first.locality ?? 'Unknown') : 'Unknown';
              });
            }
          } catch (_) {}
        }
      }
    } catch (e) {
      if (kDebugMode) debugPrint('fetchUserData error: $e');
    }
  }

  /// Opens the tap-to-edit location sheet (typing w/ autocomplete + GPS
  /// detect, mirrors ProfilePage's location editor) and, if the user saves
  /// a new value, updates the header instantly and persists it to
  /// Firestore under the same `users/{uid}` fields (`location`, `lat`,
  /// `lng`) that ProfilePage reads on its own initState — so opening
  /// ProfilePage afterwards shows the new location right away, without
  /// any extra wiring on that page.
  Future<void> _showLocationEditSheet() async {
    final result = await showModalBottomSheet<Map<String, dynamic>>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _LocationEditSheet(initialLocation: userLocation),
    );

    if (result == null || !mounted) return;

    final newLocation = result['location'] as String;
    final newLat = result['lat'] as double?;
    final newLng = result['lng'] as double?;

    // Reflect on THIS screen immediately: update the header text and
    // re-sort the already-loaded product list against the new coordinates
    // (old distance cache is invalid once the user's own location moves).
    setState(() {
      userLocation = newLocation;
      userLat = newLat;
      userLng = newLng;
    });
    _distanceCache.clear();
    if (_lastDocs != null) {
      _processItems(_lastDocs!);
    }

    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    try {
      await FirebaseFirestore.instance.collection('users').doc(user.uid).update({
        'location': newLocation,
        'lat': newLat,
        'lng': newLng,
      });
    } catch (e) {
      if (kDebugMode) debugPrint('Failed to save location: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Could not save your location. Try again.'),
          ),
        );
      }
    }
  }

  double _calcDistance(double lat1, double lon1, double lat2, double lon2) =>
      Geolocator.distanceBetween(lat1, lon1, lat2, lon2) / 1000;

  void _cacheDistance(String key, double value) {
    if (_distanceCache.length >= _distanceCacheCap) {
      // Cheap eviction: drop the oldest entry (first key) rather than
      // paying for an LRU structure for what's just a soft memory guard.
      _distanceCache.remove(_distanceCache.keys.first);
    }
    _distanceCache[key] = value;
  }

  // ─── Item processing ──────────────────────────────────────────────────────

  Future<void> _processItems(List<QueryDocumentSnapshot> docs) async {
    if (_isProcessingItems) {
      // A run is already in flight — remember this newer snapshot instead
      // of dropping it, and process it as soon as the current run ends
      // (see the check at the bottom of this method).
      _pendingDocs = docs;
      return;
    }
    _isProcessingItems = true;

    // Captured up front so the setState below can stamp exactly which
    // "version" of the doc list this run finished processing — see
    // `_processedFingerprint`.
    final fp = _fingerprint(docs);

    final currentUser = FirebaseAuth.instance.currentUser;
    final query = _searchQuery;
    // Set instead of List: filter membership checks below go from O(n) to
    // O(1) per candidate, which matters once categories list grows.
    final filters = Set<String>.from(_selectedFilters);

    final List<Map<String, dynamic>> candidates = [];
    // address string -> every candidate entry waiting on that address.
    // Multiple items sharing a location string only pay for one geocode.
    final Map<String, List<Map<String, dynamic>>> pendingGeocode = {};
    int availableCount = 0;
    int eligible = 0;

    try {
      for (final doc in docs) {
        final raw = doc.data();
        if (raw == null || raw is! Map<String, dynamic>) continue;
        final data = raw;

        if (currentUser != null && data['userId'] == currentUser.uid) continue;

        // NEW: once a swap for this listing is marked successful, the
        // onSwapCompleted Cloud Function sets status: 'exchanged' on the
        // UserProductList doc — hide it from the homepage from that point on.
        if (data['status'] == 'exchanged') continue;

        // Counted before search/category filters below: this is "how many
        // listings actually exist to show at all", independent of whatever
        // the user typed/selected. Lets the empty state tell "everything's
        // exchanged / nothing left" apart from "your search/filter matched
        // nothing".
        availableCount++;

        if (filters.isNotEmpty) {
          final cat = (data['category'] as String?) ?? '';
          if (!filters.contains(cat)) continue;
        }

        if (query.isNotEmpty) {
          final title = (data['title'] as String? ?? '').toLowerCase();
          final desc = (data['description'] as String? ?? '').toLowerCase();
          if (!title.contains(query) && !desc.contains(query)) continue;
        }

        final entry = <String, dynamic>{'distance': 9999.0, 'doc': doc};
        candidates.add(entry);

        if (userLat == null || userLng == null) continue;

        final lat = data['lat'];
        final lng = data['lng'];
        if (lat != null && lng != null) {
          final key =
              '${(lat as num).toStringAsFixed(5)}_${(lng as num).toStringAsFixed(5)}';
          final cached = _distanceCache[key];
          if (cached != null) {
            entry['distance'] = cached;
          } else {
            final d = _calcDistance(
              userLat!,
              userLng!,
              lat.toDouble(),
              (lng as num).toDouble(),
            );
            _cacheDistance(key, d);
            entry['distance'] = d;
          }
        } else {
          final locStr = (data['location'] as String?) ?? '';
          if (locStr.isEmpty) continue;
          if (_distanceCache.containsKey(locStr)) {
            entry['distance'] = _distanceCache[locStr]!;
          } else {
            pendingGeocode.putIfAbsent(locStr, () => []).add(entry);
          }
        }
      }

      // Resolve every uncached address concurrently instead of one at a
      // time — this was the biggest latency sink: N products with no
      // stored lat/lng meant N sequential network round-trips.
      if (pendingGeocode.isNotEmpty) {
        await Future.wait(pendingGeocode.entries.map((e) async {
          try {
            final geo = await locationFromAddress(e.key);
            if (geo.isNotEmpty) {
              final d = _calcDistance(
                userLat!,
                userLng!,
                geo.first.latitude,
                geo.first.longitude,
              );
              _cacheDistance(e.key, d);
              for (final entry in e.value) {
                entry['distance'] = d;
              }
            }
          } catch (_) {}
        }));
      }

      candidates.sort(
            (a, b) =>
            (a['distance'] as double).compareTo(b['distance'] as double),
      );
      // Only cards within the 100 km visibility cap are actually rendered.
      eligible = candidates
          .where((e) => (e['distance'] as double) <= 100)
          .length;
    } catch (e) {
      if (kDebugMode) debugPrint('_processItems error: $e');
    } finally {
      _isProcessingItems = false;
    }

    if (mounted) {
      setState(() {
        _processedItems = candidates;
        _availableCount = availableCount;
        _processedFingerprint = fp;
        _eligibleCount = eligible;
      });
    }

    // If a newer snapshot came in while we were busy, run it now instead
    // of waiting for the next unrelated rebuild/refresh to surface it.
    if (_pendingDocs != null) {
      final next = _pendingDocs!;
      _pendingDocs = null;
      _processItems(next);
    } else {
      // Settled → decide whether the (filtered) screen needs another page.
      WidgetsBinding.instance.addPostFrameCallback((_) => _maybeAutoLoadMore());
    }
  }

  // ─── Build ────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      body: SafeArea(
        top: false,
        child: Stack(
          children: [
            RefreshIndicator(
              onRefresh: _handleRefresh,
              color: _kPrimaryDark,
              child: CustomScrollView(
                controller: _scrollController,
                // Ensures the refresh gesture still works even when
                // content is shorter than the viewport (e.g. empty state).
                physics: const AlwaysScrollableScrollPhysics(
                  parent: BouncingScrollPhysics(),
                ),
                // Builds a little ahead of/behind the viewport so cards
                // are ready before they're visible instead of popping in.
                cacheExtent: 600,
                slivers: [
                  SliverAppBar(
                    automaticallyImplyLeading: false,
                    pinned: true,
                    floating: false,
                    snap: false,
                    elevation: 0,
                    expandedHeight: _BP.headerHeight(context),
                    backgroundColor: _kPrimary,
                    foregroundColor: Colors.white,
                    // When collapsed: show "SwapNow" + icons in the title row.
                    // When expanded: title is hidden — _buildHeader owns everything.
                    title: _showPinnedSearch
                        ? Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text(
                          'Amoeba',
                          style: TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.w700,
                            fontSize: 24,
                          ),
                        ),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _iconBtn(context, 'assets/icons/favourite.svg',
                                const WishlistPage()),
                            const SizedBox(width: 8),
                            _profileAvatarBtn(context),
                          ],
                        ),
                      ],
                    )
                        : null,
                    actions: const [],
                    flexibleSpace: FlexibleSpaceBar(
                      collapseMode: CollapseMode.pin,
                      background: _buildHeader(context),
                    ),
                  ),
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.only(top: 15),
                      child: _buildFilterRow(context),
                    ),
                  ),
                  // Real sliver-based product list — cards are built lazily
                  // as they scroll into view, instead of the old
                  // shrinkWrap GridView which built all ~200 cards eagerly
                  // on every rebuild regardless of what was on screen.
                  _buildProductStream(context),
                  const SliverToBoxAdapter(child: SizedBox(height: 28)),
                  SliverToBoxAdapter(
                    child: _buildTrustBanner(context),
                  ),
                ],
              ),
            ),

            // Pinned search bar — only the search bar slides in/out.
            AnimatedPositioned(
              duration: const Duration(milliseconds: 200),
              top: _showPinnedSearch
                  ? kToolbarHeight + MediaQuery.of(context).padding.top
                  : -80,
              left: 0,
              right: 0,
              child: Container(
                color: _kPrimary,
                padding: EdgeInsets.symmetric(
                  horizontal: _BP.hPad(context),
                  vertical: 8,
                ),
                child: _buildSearchBar(context),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTrustBanner(BuildContext context) {
    return Container(
      width: double.infinity,
      color: Colors.white,
      child: Image.asset(
        'assets/images/trust_banner.png',
        width: double.infinity,
        fit: BoxFit.fitWidth,
      ),
    );
  }

  // ─── Header ────────────────────────────────────────────────────────────

  Widget _buildHeader(BuildContext context) {
    final hPad = _BP.hPad(context);
    final isTablet = _BP.isTablet(context);
    final screenW = MediaQuery.of(context).size.width;
    final topPadding = MediaQuery.of(context).padding.top;

    return Container(
      width: double.infinity,
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          colors: [_kPrimary, Colors.white],
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
        ),
      ),
      padding: EdgeInsets.fromLTRB(hPad, topPadding + 12, hPad, 0),
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    "Amoeba",
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                      fontSize: _BP.fontSize(context, 24),
                    ),
                  ),
                  if (!_showPinnedSearch)
                    Row(
                      children: [
                        _iconBtn(context, 'assets/icons/favourite.svg',
                            const WishlistPage()),
                        const SizedBox(width: 8),
                        _profileAvatarBtn(context),
                      ],
                    ),
                ],
              ),

              SizedBox(height: isTablet ? 4 : 2),

              // ── Location ──
              // Now tappable: opens a bottom sheet to update the location
              // (type-ahead search or GPS detect). Wrapped in Material +
              // InkWell (instead of GestureDetector) so there's a visible
              // tap response, and a small edit pencil makes it discoverable.
              Material(
                color: Colors.transparent,
                child: InkWell(
                  borderRadius: BorderRadius.circular(6),
                  onTap: _showLocationEditSheet,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Row(
                      children: [
                        Icon(Icons.add_location_alt_outlined,
                            color: Colors.white, size: isTablet ? 20 : 18),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            userLocation.isNotEmpty
                                ? userLocation
                                : "Location not set",
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: isTablet ? 13 : 12,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                      ],
                    ),
                  ),
                ),
              ),

              SizedBox(height: isTablet ? 18 : 20),

              // ── Tagline ──
              Text(
                "Let's exchange\nmaterials",
                style: TextStyle(
                  color: Colors.white,
                  fontSize: _BP.fontSize(context, 20),
                  fontWeight: FontWeight.w600,
                ),
              ),

              SizedBox(height: isTablet ? 70 : 60),
            ],
          ),

          // ── Decorative image ──
          if (screenW >= 360)
            Positioned(
              right: isTablet ? 0 : 12,
              top: isTablet ? 48 : 54,
              child: Image.asset(
                'assets/images/items.png',
                width: isTablet ? 160 : 120,
                height: isTablet ? 160 : 120,
                fit: BoxFit.contain,
              ),
            ),

          // ── Inline search bar (visible while header is expanded) ──
          Positioned(
            left: 0,
            right: 0,
            bottom: 5,
            child: _buildSearchBar(context),
          ),
        ],
      ),
    );
  }

  Widget _buildSearchBar(BuildContext context) {
    final isTablet = _BP.isTablet(context);
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(isTablet ? 20 : 16),
        border: Border.all(
          color: _kPrimaryDark.withOpacity(0.08),
          width: 1,
        ),
        boxShadow: [
          BoxShadow(
            color: _kPrimaryDark.withOpacity(0.06),
            blurRadius: 16,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: TextField(
        controller: _searchController,
        style: TextStyle(
          fontSize: _BP.searchFontSize(context),
          fontWeight: FontWeight.w500,
        ),
        textInputAction: TextInputAction.search,
        decoration: InputDecoration(
          hintText: "Search products...",
          hintStyle: TextStyle(
            color: Colors.grey.shade400,
            fontSize: _BP.searchFontSize(context),
            fontWeight: FontWeight.w400,
          ),
          border: InputBorder.none,
          contentPadding: EdgeInsets.symmetric(vertical: isTablet ? 16 : 14),
          prefixIcon: Container(
            margin: const EdgeInsets.only(left: 4, right: 2),
            child: Icon(
              Icons.search_rounded,
              color: _kPrimaryDark.withOpacity(0.6),
              size: isTablet ? 22 : 20,
            ),
          ),
          suffixIcon: AnimatedSwitcher(
            duration: const Duration(milliseconds: 150),
            child: _searchQuery.isNotEmpty
                ? IconButton(
              key: const ValueKey('clear'),
              icon: Icon(Icons.close_rounded,
                  color: Colors.grey.shade500, size: isTablet ? 20 : 18),
              onPressed: () {
                _searchController.clear();
                FocusScope.of(context).unfocus();
              },
            )
                : const SizedBox.shrink(key: ValueKey('empty')),
          ),
        ),
      ),
    );
  }

  Widget _circleIcon(Widget child) {
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: Colors.white,
        shape: BoxShape.circle,
        border: Border.all(color: _kPrimaryDark.withOpacity(0.06), width: 1),
        boxShadow: [
          BoxShadow(
            color: _kPrimaryDark.withOpacity(0.08),
            blurRadius: 10,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: child,
    );
  }

  Widget _iconBtn(BuildContext context, String svgPath, Widget page) {
    final size = _BP.iconBtnSize(context);
    return Material(
      color: Colors.transparent,
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        splashColor: _kPrimaryDark.withOpacity(0.1),
        highlightColor: _kPrimaryDark.withOpacity(0.05),
        onTap: () =>
            Navigator.push(context, MaterialPageRoute(builder: (_) => page)),
        child: _circleIcon(
          SvgPicture.asset(
            svgPath,
            width: size,
            height: size,
            colorFilter: const ColorFilter.mode(
              _kPrimaryDark,
              BlendMode.srcIn,
            ),
          ),
        ),
      ),
    );
  }

  // NEW: profile picture, top-right beside the wishlist icon — the header
  // otherwise ended on the wishlist heart alone, which read as unfinished/
  // empty on that side. Tapping it opens the same Profile tab as the
  // bottom nav. Falls back to a person icon (same circle chrome as the
  // wishlist button) until/unless the user has a saved photo.
  Widget _profileAvatarBtn(BuildContext context) {
    final size = _BP.iconBtnSize(context);
    final hasPhoto = _profileImageUrl != null && _profileImageUrl!.isNotEmpty;
    return Material(
      color: Colors.transparent,
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        splashColor: _kPrimaryDark.withOpacity(0.1),
        highlightColor: _kPrimaryDark.withOpacity(0.05),
        onTap: () => Navigator.push(
            context, MaterialPageRoute(builder: (_) => const ProfilePageScreen())),
        // FIX: with a photo, the image now fills the WHOLE circle (same
        // outer diameter as the wishlist button: icon size + 2*8 padding +
        // 2*1 border) instead of sitting in a tiny `size` x `size` box
        // inside the padded chrome, which made it look small.
        child: hasPhoto
            ? Container(
          width: size + 18,
          height: size + 18,
          decoration: BoxDecoration(
            color: Colors.white,
            shape: BoxShape.circle,
            border: Border.all(
                color: _kPrimaryDark.withOpacity(0.06), width: 1),
            boxShadow: [
              BoxShadow(
                color: _kPrimaryDark.withOpacity(0.08),
                blurRadius: 10,
                offset: const Offset(0, 2),
              ),
            ],
          ),
          child: ClipOval(
            child: Image.network(
              _profileImageUrl!,
              width: size + 16,
              height: size + 16,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => Center(
                child: Icon(Icons.person_rounded,
                    size: size, color: _kPrimaryDark),
              ),
            ),
          ),
        )
            : _circleIcon(
          Icon(Icons.person_rounded, size: size, color: _kPrimaryDark),
        ),
      ),
    );
  }

  // ─── Filter row ───────────────────────────────────────────────────────────

  Widget _buildFilterRow(BuildContext context) {
    final hPad = _BP.hPad(context);
    final hasFilters = _selectedFilters.isNotEmpty;
    return Padding(
      padding: EdgeInsets.only(left: hPad, right: hPad - 8),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Row(
            children: [
              Text(
                "Nearby Items",
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: _BP.fontSize(context, 16),
                ),
              ),
              if (hasFilters) ...[
                const SizedBox(width: 6),
                Container(
                  padding:
                  const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: _kPrimaryDark,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    '${_selectedFilters.length}',
                    style:
                    const TextStyle(color: Colors.white, fontSize: 11),
                  ),
                ),
              ],
            ],
          ),
          // Now shows a "Filter" label alongside the icon, so the control
          // reads clearly instead of relying on the icon alone.
          Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(20),
            child: InkWell(
              borderRadius: BorderRadius.circular(20),
              onTap: _showFilterSheet,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                    horizontal: 10, vertical: 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.filter_list_rounded,
                      color: hasFilters ? _kPrimaryDark : Colors.grey,
                      size: _BP.isTablet(context) ? 22 : 20,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      "Categories",
                      style: TextStyle(
                        color: hasFilters ? _kPrimaryDark : Colors.grey[700],
                        fontWeight: FontWeight.w600,
                        fontSize: _BP.fontSize(context, 13),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ─── Filter sheet ─────────────────────────────────────────────────────────

  void _showFilterSheet() async {
    List<String> selected = List.from(_selectedFilters);
    final isTablet = _BP.isTablet(context);

    final filters = await showModalBottomSheet<List<String>>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      backgroundColor: Colors.white,
      builder: (context) => StatefulBuilder(
        builder: (context, setModalState) {
          return DraggableScrollableSheet(
            expand: false,
            initialChildSize: 0.6,
            minChildSize: 0.4,
            maxChildSize: 0.9,
            builder: (context, scrollController) {
              return Container(
                constraints: BoxConstraints(
                  maxWidth: isTablet ? 520 : double.infinity,
                ),
                padding: EdgeInsets.fromLTRB(
                  isTablet ? 24 : 18,
                  isTablet ? 24 : 18,
                  isTablet ? 24 : 18,
                  (isTablet ? 24 : 18) + MediaQuery.of(context).padding.bottom + 15, // ← added
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Center(
                      child: Container(
                        width: 40,
                        height: 4,
                        margin: const EdgeInsets.only(bottom: 12),
                        decoration: BoxDecoration(
                          color: Colors.grey[300],
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          "Categories",
                          style: TextStyle(
                            fontSize: isTablet ? 18 : 16,
                            fontWeight: FontWeight.w600,
                            color: _kPrimaryDark,
                          ),
                        ),
                        TextButton(
                          onPressed: () =>
                              setModalState(() => selected.clear()),
                          child: const Text(
                            "Clear All",
                            style: TextStyle(
                              color: _kPrimaryDark,
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Expanded(
                      child: ListView.builder(
                        controller: scrollController,
                        itemCount: _kCategories.length,
                        itemBuilder: (context, index) {
                          final cat = _kCategories[index];
                          return CheckboxListTile(
                            dense: true,
                            visualDensity: const VisualDensity(vertical: -2),
                            contentPadding: const EdgeInsets.symmetric(
                                horizontal: 4),
                            title: Text(
                              cat,
                              style: TextStyle(
                                fontSize: isTablet ? 15 : 14,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            value: selected.contains(cat),
                            activeColor: _kPrimaryDark,
                            onChanged: (value) => setModalState(() {
                              value == true
                                  ? selected.add(cat)
                                  : selected.remove(cat);
                            }),
                          );
                        },
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              side: const BorderSide(color: _kPrimaryDark),
                              shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(10)),
                              padding: EdgeInsets.symmetric(
                                  vertical: isTablet ? 14 : 12),
                            ),
                            onPressed: () =>
                                Navigator.pop(context, <String>[]),
                            child: Text(
                              "Clear Filters",
                              style: TextStyle(
                                color: _kPrimaryDark,
                                fontSize: isTablet ? 15 : 14,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: ElevatedButton(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: _kPrimaryDark,
                              shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(10)),
                              padding: EdgeInsets.symmetric(
                                  vertical: isTablet ? 14 : 12),
                            ),
                            onPressed: () =>
                                Navigator.pop(context, selected),
                            child: Text(
                              "Apply Filters",
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: isTablet ? 15 : 14,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              );
            },
          );
        },
      ),
    );

    if (filters != null && mounted) {
      // Categories are filtered server-side (whereIn), so a change means a
      // new query → a fresh feed (one listener swapped for another).
      final changed = !setEquals(filters.toSet(), _selectedFilters.toSet());
      setState(() {
        _selectedFilters = filters;
        if (changed) _createFeed();
      });
      if (!changed && _lastDocs != null) _processItems(_lastDocs!);
    }
  }

  // ─── Product list (sliver-based) ───────────────────────────────────────────

  /// Includes each doc's status alongside its id, not just list shape —
  /// a plain count+first+last-id fingerprint doesn't change when a
  /// listing's status flips to 'exchanged' in the middle of the list
  /// (e.g. via the onSwapCompleted Cloud Function), so that update was
  /// silently never triggering a re-run of _processItems and the sold
  /// item kept showing on the homepage.
  static String _fingerprint(List<QueryDocumentSnapshot> docs) {
    if (docs.isEmpty) return '';
    final buffer = StringBuffer('${docs.length}');
    for (final doc in docs) {
      final raw = doc.data();
      final status =
      (raw is Map<String, dynamic>) ? (raw['status'] ?? '') : '';
      buffer.write('_${doc.id}:$status');
    }
    return buffer.toString();
  }

  /// Returns a single sliver (via [SliverMainAxisGroup]) that plugs
  /// directly into the outer CustomScrollView. Cards are only built when
  /// they scroll into view.
  ///
  /// Driven by the PagedFeed (ChangeNotifier) instead of a StreamBuilder over
  /// a 200-doc listener. Side effects (re-processing, auto-loading) live in
  /// [_onFeedChanged], NOT here, so build stays pure.
  Widget _buildProductStream(BuildContext context) {
    return ListenableBuilder(
      listenable: _feed,
      builder: (context, _) {
        // Initial load failed and there is nothing to show → error + retry.
        if (_feed.error != null && _feed.items.isEmpty) {
          if (kDebugMode) debugPrint('Product feed error: ${_feed.error}');
          return SliverToBoxAdapter(
            child: _buildStatePlaceholder(
              context,
              assetPath: 'assets/images/error_state.png',
              fallbackIcon: Icons.error_outline,
              onRetry: _feed.retry,
            ),
          );
        }

        if (_feed.isInitialLoading && _processedItems.isEmpty) {
          // Skeleton grid instead of a spinner: the layout the real grid
          // will occupy is already on screen (same columns, same card
          // shape), just with shimmering placeholders instead of content.
          return _buildSkeletonSliver(context);
        }

        if (_feed.items.isEmpty) {
          // Empty collection (or empty for the chosen category) — a real
          // "nothing here" state, not an error.
          return SliverToBoxAdapter(
            child: _buildStatePlaceholder(
              context,
              assetPath: 'assets/images/no_items.png',
              fallbackIcon: Icons.inventory_2_outlined,
            ),
          );
        }

        // `_lastDocsFingerprint` is stamped synchronously when new docs are
        // seen (in _onFeedChanged), `_processedFingerprint` only once
        // `_processItems` finishes. Their difference is a reliable
        // "processing pending" signal with no frame in between where an
        // empty placeholder could flash (see the original FIX (flash) note).
        final docsPending = _lastDocsFingerprint != _processedFingerprint;
        if ((docsPending || _isProcessingItems) && _processedItems.isEmpty) {
          return _buildSkeletonSliver(context);
        }

        if (_processedItems.isEmpty) {
          // Everything loaded so far was filtered out client-side (own
          // listings / exchanged / search / distance). If more pages exist
          // we are either fetching them right now or the auto-fetch budget
          // ran out — in both cases don't claim "no results" prematurely.
          if (_feed.hasMore && (_feed.isLoadingMore || _autoBudget > 0)) {
            return _buildSkeletonSliver(context);
          }
          if (_feed.hasMore) {
            return SliverToBoxAdapter(child: _buildFooter(context));
          }
          // ROOT CAUSE FIX (kept): `_availableCount` is computed BEFORE
          // search/category filters, so ==0 means nothing exists to show
          // at all — the real "no items" case.
          if (_availableCount == 0) {
            return SliverToBoxAdapter(
              child: _buildStatePlaceholder(
                context,
                assetPath: 'assets/images/no_items.png',
                fallbackIcon: Icons.inventory_2_outlined,
              ),
            );
          }
          return SliverToBoxAdapter(
            child: _buildStatePlaceholder(
              context,
              assetPath: _searchQuery.isNotEmpty
                  ? 'assets/images/no_search_results.png'
                  : 'assets/images/no_nearby_items.png',
              fallbackIcon: _searchQuery.isNotEmpty
                  ? Icons.search_off
                  : Icons.location_off_outlined,
            ),
          );
        }

        // No more client-side "show 10 more" slicing: every item in
        // _processedItems is already one server page (or more) the user
        // scrolled to, so all of them are shown.
        final nearby = _processedItems
            .where((e) => (e['distance'] as double) <= 15)
            .toList();
        final midRange = _processedItems
            .where((e) =>
        (e['distance'] as double) > 15 &&
            (e['distance'] as double) <= 100)
            .toList();

        // Only nearby (0-15km) and midRange (15-100km) are shown — items
        // beyond 100km (or whose distance never resolved) are deliberately
        // not displayed.
        if (nearby.isEmpty && midRange.isEmpty) {
          if (_feed.hasMore) {
            return SliverToBoxAdapter(
              child: (_feed.isLoadingMore || _autoBudget > 0)
                  ? const Padding(
                padding: EdgeInsets.symmetric(vertical: 40),
                child: Center(
                  child: SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: _kPrimaryDark,
                    ),
                  ),
                ),
              )
                  : _buildFooter(context),
            );
          }
          return SliverToBoxAdapter(
            child: _buildStatePlaceholder(
              context,
              assetPath: 'assets/images/no_nearby_items.png',
              fallbackIcon: Icons.location_off_outlined,
            ),
          );
        }

        return SliverMainAxisGroup(
          slivers: [
            // If there are no items within the nearby (0-15km) bucket,
            // show a small inline note instead of silently skipping
            // straight to "Around You".
            if (nearby.isNotEmpty)
              _buildGridSliver(context, nearby)
            else
              SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: _BP.hPad(context),
                    vertical: 16,
                  ),
                  child: Text(
                    "No nearby items found",
                    style: TextStyle(
                      fontSize: _BP.fontSize(context, 13),
                      fontWeight: FontWeight.w500,
                      color: Colors.grey[600],
                    ),
                  ),
                ),
              ),
            if (midRange.isNotEmpty) ...[
              SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.only(
                    left: _BP.hPad(context),
                    top: 12,
                    bottom: 5,
                  ),
                  child: Text(
                    "Around You",
                    style: TextStyle(
                      fontSize: _BP.fontSize(context, 16),
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
              _buildGridSliver(context, midRange),
            ],
            SliverToBoxAdapter(child: _buildFooter(context)),
          ],
        );
      },
    );
  }

  /// Bottom-of-list state: spinner while loading more, retry row if a page
  /// failed, end-of-list message once everything has been loaded.
  Widget _buildFooter(BuildContext context) {
    if (_feed.loadMoreError != null) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              "Couldn't load more items",
              style: TextStyle(
                fontSize: _BP.fontSize(context, 13),
                color: Colors.grey[600],
              ),
            ),
            TextButton(
              onPressed: _retryLoadMore,
              child: const Text('Retry'),
            ),
          ],
        ),
      );
    }
    if (_feed.isLoadingMore || _feed.hasMore) {
      // hasMore && !loading: the next page is requested by the scroll
      // listener / auto-load; keep a spinner so the bottom never looks
      // like the end.
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 16),
        child: Center(
          child: SizedBox(
            width: 22,
            height: 22,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: _kPrimaryDark,
            ),
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 24),
      child: Center(
        child: Text(
          "You're all caught up",
          style: TextStyle(
            fontSize: _BP.fontSize(context, 13),
            fontWeight: FontWeight.w500,
            color: Colors.grey[500],
          ),
        ),
      ),
    );
  }

  /// FIX: `asset` here is always a `.svg` path (no_items.svg, error_state.svg,
  /// no_search_results.svg, no_nearby_items.svg). This previously used
  /// `Image.asset`, which only decodes raster formats (PNG/JPG/WebP) — it
  /// cannot rasterize SVG at all. Every call was silently failing and
  /// falling through to `errorBuilder`, which is why the fallback
  /// `Icon` (`inventory_2_outlined`, `search_off`, etc.) was showing
  /// instead of the actual illustration on every empty/error state.
  /// Switched to `SvgPicture.asset` (already imported via `flutter_svg`
  /// and used elsewhere in this file, e.g. `_iconBtn` and `items.svg`
  /// in `_buildHeader`) so these actually render as vector graphics.
  Widget _buildStatePlaceholder(
      BuildContext context, {
        required String assetPath,
        required IconData fallbackIcon,
        VoidCallback? onRetry,
      }) {
    return Padding(
      padding: const EdgeInsets.all(40),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Image.asset(
              assetPath,
              width: 200,
              height: 200,
              fit: BoxFit.contain,
              errorBuilder: (context, error, stackTrace) => Icon(
                fallbackIcon,
                size: 80,
                color: Colors.grey[400],
              ),
            ),
            // Error state only: let the user retry without pull-to-refresh.
            if (onRetry != null) ...[
              const SizedBox(height: 12),
              TextButton(onPressed: onRetry, child: const Text('Retry')),
            ],
          ],
        ),
      ),
    );
  }

  // ─── Grid (real sliver, lazily built) ──────────────────────────────────────

  // Ads are inserted as a full-width banner after every `_adInterval`
  // product cards. The banner is `LocationAdWidget`, which itself:
  //   1. Looks up the docs in the Firestore `ads` collection (the ones
  //      published from `AdvertisementPage` / the ad uploader) and shows
  //      the nearest one within `_radiusKm` of the user's GPS position.
  //   2. Falls back to an AdMob banner when no nearby custom ad matches.
  // So "ads posted from the ad uploader" and "location ad" are the same
  // widget — the uploader writes the doc, `LocationAdWidget` reads it.
  static const int _adInterval = 4;

  Widget _buildGridSliver(
      BuildContext context, List<Map<String, dynamic>> items) {
    final cols = _BP.gridCols(context);
    final hPad = _BP.isTablet(context) ? 16.0 : 12.0;
    final spacing = _BP.isTablet(context) ? 14.0 : 12.0;

    final slivers = <Widget>[];

    for (var start = 0; start < items.length; start += _adInterval) {
      final end = (start + _adInterval < items.length)
          ? start + _adInterval
          : items.length;
      final chunk = items.sublist(start, end);

      slivers.add(
        SliverPadding(
          padding: EdgeInsets.symmetric(horizontal: hPad),
          sliver: SliverGrid(
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: cols,
              mainAxisSpacing: spacing,
              crossAxisSpacing: spacing,
              childAspectRatio: _BP.cardAspectRatio(context),
            ),
            delegate: SliverChildBuilderDelegate(
                  (context, index) {
                final doc = chunk[index]['doc'] as QueryDocumentSnapshot;
                // Cards are stateless and cheap to rebuild, so we don't need
                // Flutter to keep them alive off-screen — disabling that
                // bookkeeping saves work on large grids. RepaintBoundary is
                // still on (the default) so scrolling doesn't repaint the
                // whole grid every frame, just the cards that changed.
                final rawDistance = chunk[index]['distance'] as double?;
                // 9999.0 is the "unresolved/unknown" sentinel used while
                // processing items — treat it as no distance at all.
                final distanceKm =
                (rawDistance != null && rawDistance < 9999.0)
                    ? rawDistance
                    : null;
                return _ProductCard(
                  key: ValueKey(doc.id),
                  doc: doc,
                  favoriteIdsListenable: _wishlist.favoriteIds,
                  distanceKm: distanceKm,
                );
              },
              childCount: chunk.length,
              addAutomaticKeepAlives: false,
              addRepaintBoundaries: true,
              addSemanticIndexes: false,
            ),
          ),
        ),
      );

      // Only drop an ad after a FULL batch of `_adInterval` products —
      // never after a trailing partial batch at the very end of the list,
      // so we don't tack an ad onto the bottom of the feed just because
      // it happened to end mid-group.
      if (chunk.length == _adInterval) {
        slivers.add(
          SliverToBoxAdapter(
            child: Padding(
              key: ValueKey('ad_after_${start + chunk.length}'),
              padding: EdgeInsets.symmetric(horizontal: hPad, vertical: 10),
              child: const LocationAdWidget(),
            ),
          ),
        );
      }
    }

    return SliverMainAxisGroup(slivers: slivers);
  }

  // ─── Skeleton grid (shown instead of a spinner while loading) ─────────────

  /// Same column count, spacing, and card aspect ratio as `_buildGridSliver`
  /// — so when real data swaps in, nothing shifts or resizes, it just
  /// looks like the placeholders "become" the real cards.
  Widget _buildSkeletonSliver(BuildContext context) {
    final cols = _BP.gridCols(context);
    final hPad = _BP.isTablet(context) ? 16.0 : 12.0;
    final spacing = _BP.isTablet(context) ? 14.0 : 12.0;
    // Enough tiles to fill a typical first screen without overbuilding —
    // two rows' worth per column count.
    final count = cols * 3;

    return SliverPadding(
      padding: EdgeInsets.symmetric(horizontal: hPad),
      sliver: SliverGrid(
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: cols,
          mainAxisSpacing: spacing,
          crossAxisSpacing: spacing,
          childAspectRatio: _BP.cardAspectRatio(context),
        ),
        delegate: SliverChildBuilderDelegate(
              (context, index) => const _SkeletonProductCard(),
          childCount: count,
          addAutomaticKeepAlives: false,
          addRepaintBoundaries: true,
          addSemanticIndexes: false,
        ),
      ),
    );
  }
}

// ─── Location edit bottom sheet ─────────────────────────────────────────────
// Tap-to-edit location widget for the HomePage header. Mirrors
// ProfilePage's location editor (Nominatim autocomplete + GPS detect) but
// renders suggestions inline in the sheet instead of an overlay, since a
// modal bottom sheet already has its own scroll surface.
//
// Returns a Map with keys 'location' (String), 'lat' (double?), 'lng'
// (double?) via Navigator.pop when the user saves, or null on cancel.

class _LocationEditSheet extends StatefulWidget {
  final String initialLocation;

  const _LocationEditSheet({required this.initialLocation});

  @override
  State<_LocationEditSheet> createState() => _LocationEditSheetState();
}

class _LocationEditSheetState extends State<_LocationEditSheet> {
  late final TextEditingController _controller =
  TextEditingController(text: widget.initialLocation);
  final FocusNode _focusNode = FocusNode();

  Timer? _debounce;
  bool _isFetchingSuggestions = false;
  bool _isDetectingLocation = false;
  List<String> _suggestions = [];
  List<Map<String, double>?> _suggestionCoords = [];

  // Coordinates for whatever is currently in the field / was just picked.
  // Reset to null the moment the user types manually (same rule as
  // ProfilePage) so we never save stale lat/lng that no longer matches
  // the text on screen.
  double? _lat;
  double? _lng;

  @override
  void dispose() {
    _debounce?.cancel();
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _onChanged(String value) {
    _lat = null;
    _lng = null;
    _debounce?.cancel();
    if (value.trim().length < 3) {
      setState(() {
        _suggestions = [];
        _suggestionCoords = [];
      });
      return;
    }
    _debounce = Timer(
      const Duration(milliseconds: 500),
          () => _fetchSuggestions(value.trim()),
    );
  }

  Future<void> _fetchSuggestions(String input) async {
    if (!mounted) return;
    setState(() => _isFetchingSuggestions = true);
    try {
      final url = Uri.parse(
        'https://nominatim.openstreetmap.org/search'
            '?q=${Uri.encodeComponent(input)}'
            '&format=json&limit=5&addressdetails=1',
      );
      final response = await http
          .get(url, headers: {'User-Agent': 'SwapNow/1.0 (com.credbro.app)'});

      if (!mounted) return;

      if (response.statusCode == 200) {
        final List data = json.decode(response.body);
        setState(() {
          _suggestions = data
              .map<String>((item) => item['display_name'] as String)
              .toList();
          _suggestionCoords = data.map<Map<String, double>?>((item) {
            final lat = double.tryParse(item['lat']?.toString() ?? '');
            final lon = double.tryParse(item['lon']?.toString() ?? '');
            if (lat == null || lon == null) return null;
            return {'lat': lat, 'lng': lon};
          }).toList();
        });
      } else {
        setState(() {
          _suggestions = [];
          _suggestionCoords = [];
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _suggestions = [];
          _suggestionCoords = [];
        });
      }
    } finally {
      if (mounted) setState(() => _isFetchingSuggestions = false);
    }
  }

  void _selectSuggestion(int index) {
    if (index < 0 || index >= _suggestions.length) return;
    final suggestion = _suggestions[index];
    final parts = suggestion.split(',').map((s) => s.trim()).toList();
    final coords =
    index < _suggestionCoords.length ? _suggestionCoords[index] : null;
    _controller.text = parts.take(3).join(', ');
    _lat = coords?['lat'];
    _lng = coords?['lng'];
    _focusNode.unfocus();
    setState(() {
      _suggestions = [];
      _suggestionCoords = [];
    });
  }

  Future<void> _useCurrentLocation() async {
    try {
      final serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) return;

      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        permission = await Geolocator.requestPermission();
        if (permission == LocationPermission.denied ||
            permission == LocationPermission.deniedForever) return;
      }

      if (!mounted) return;
      setState(() => _isDetectingLocation = true);

      final position = await Geolocator.getCurrentPosition(
          desiredAccuracy: LocationAccuracy.high);
      final placemarks = await placemarkFromCoordinates(
          position.latitude, position.longitude);

      if (!mounted) return;

      if (placemarks.isNotEmpty) {
        final place = placemarks.first;
        setState(() {
          _controller.text =
          "${place.locality}, ${place.administrativeArea}, ${place.country}";
          _suggestions = [];
          _suggestionCoords = [];
          _lat = position.latitude;
          _lng = position.longitude;
        });
      }
    } catch (_) {
      // Kept silent to match ProfilePage's existing GPS-error handling —
      // this sheet has no ScaffoldMessenger of its own to surface a snack.
    } finally {
      if (mounted) setState(() => _isDetectingLocation = false);
    }
  }

  void _save() {
    final text = _controller.text.trim();
    if (text.isEmpty) {
      Navigator.pop(context);
      return;
    }
    Navigator.pop(context, {
      'location': text,
      'lat': _lat,
      'lng': _lng,
    });
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    return Padding(
      // Pushes the sheet above the keyboard while it's open.
      padding: EdgeInsets.only(bottom: bottomInset),
      child: DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.5,
        minChildSize: 0.35,
        maxChildSize: 0.85,
        builder: (context, scrollController) {
          return Container(
            padding: const EdgeInsets.fromLTRB(18, 12, 18, 18),
            decoration: const BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
            ),
            child: ListView(
              controller: scrollController,
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    margin: const EdgeInsets.only(bottom: 14),
                    decoration: BoxDecoration(
                      color: Colors.grey[300],
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const Text(
                  "Update Location",
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: _kPrimaryDark,
                  ),
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: _controller,
                  focusNode: _focusNode,
                  autofocus: true,
                  keyboardType: TextInputType.streetAddress,
                  onChanged: _onChanged,
                  decoration: InputDecoration(
                    hintText: "Type your location",
                    prefixIcon: _isFetchingSuggestions
                        ? const Padding(
                      padding: EdgeInsets.all(14),
                      child: SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: _kPrimaryDark),
                      ),
                    )
                        : const Icon(Icons.location_on_outlined,
                        color: _kPrimary),
                    suffixIcon: _isDetectingLocation
                        ? const Padding(
                      padding: EdgeInsets.all(14),
                      child: SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: _kPrimaryDark),
                      ),
                    )
                        : IconButton(
                      tooltip: "Use current location",
                      icon: const Icon(Icons.my_location_rounded,
                          color: _kPrimary),
                      onPressed: _useCurrentLocation,
                    ),
                    filled: true,
                    fillColor: Colors.white,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: const BorderSide(color: Color(0xFFDDD6F0)),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: const BorderSide(color: Color(0xFFDDD6F0)),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide:
                      const BorderSide(color: Color(0xFFECEAFF), width: 1.5),
                    ),
                  ),
                ),
                if (_suggestions.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  ...List.generate(_suggestions.length, (i) {
                    return InkWell(
                      onTap: () => _selectSuggestion(i),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            vertical: 10, horizontal: 4),
                        child: Row(
                          children: [
                            const Icon(Icons.location_on_outlined,
                                size: 16, color: _kPrimary),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                _suggestions[i],
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 13),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  }),
                ],
                const SizedBox(height: 18),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          side: const BorderSide(color: _kPrimary),
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10)),
                          padding: const EdgeInsets.symmetric(vertical: 14),
                        ),
                        onPressed: () => Navigator.pop(context),
                        child: const Text("Cancel",
                            style: TextStyle(color: _kPrimary)),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: _kPrimary,
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10)),
                          padding: const EdgeInsets.symmetric(vertical: 14),
                        ),
                        onPressed: _save,
                        child: const Text("Save",
                            style: TextStyle(color: Colors.white)),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

// ─── Skeleton widgets ────────────────────────────────────────────────────
// Shimmering grey placeholders shown in place of a spinner while the
// product grid is still loading — see _buildSkeletonSliver above.

/// A single shimmering block. Owns its own AnimationController rather than
/// sharing one across the grid — cards are cheap enough that this is
/// simpler than threading a shared controller down, and it matches how
/// `_ProductCard` is already built (self-contained, no external ticker).
class _ShimmerBox extends StatefulWidget {
  final double? width;
  final double height;
  final BorderRadius borderRadius;

  const _ShimmerBox({
    this.width,
    required this.height,
    this.borderRadius = const BorderRadius.all(Radius.circular(8)),
  });

  @override
  State<_ShimmerBox> createState() => _ShimmerBoxState();
}

class _ShimmerBoxState extends State<_ShimmerBox>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        return Container(
          width: widget.width,
          height: widget.height,
          decoration: BoxDecoration(
            borderRadius: widget.borderRadius,
            color: Color.lerp(
              Colors.grey.shade200,
              Colors.grey.shade100,
              _controller.value,
            ),
          ),
        );
      },
    );
  }
}

/// Placeholder card matching `UserProductListing`'s rough shape (image
/// block + title line + price line) so the skeleton grid reads as "product
/// cards loading" rather than generic grey boxes.
class _SkeletonProductCard extends StatelessWidget {
  const _SkeletonProductCard();

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: _ShimmerBox(
            width: double.infinity,
            height: double.infinity,
            borderRadius: BorderRadius.circular(14),
          ),
        ),
        const SizedBox(height: 8),
        const _ShimmerBox(width: double.infinity, height: 13),
        const SizedBox(height: 6),
        const _ShimmerBox(width: 70, height: 12),
      ],
    );
  }
}

// ─── Product card ──────────────────────────────────────────────────────────
// Listens to the shared favourites ValueNotifier directly, so toggling a
// heart only rebuilds this one card instead of the whole HomePage tree.

class _ProductCard extends StatelessWidget {
  final QueryDocumentSnapshot doc;
  final ValueListenable<Set<String>> favoriteIdsListenable;
  final double? distanceKm;

  const _ProductCard({
    super.key,
    required this.doc,
    required this.favoriteIdsListenable,
    this.distanceKm,
  });

  @override
  Widget build(BuildContext context) {
    final raw = doc.data();
    final data =
    (raw is Map<String, dynamic>) ? raw : const <String, dynamic>{};

    final images =
    (data['images'] is List) ? data['images'] as List : const [];
    final imageUrl = images.isNotEmpty
        ? images[0].toString()
        : 'https://via.placeholder.com/150';

    return ValueListenableBuilder<Set<String>>(
      valueListenable: favoriteIdsListenable,
      builder: (context, favoriteIds, _) {
        final isFavorite = favoriteIds.contains(doc.id);
        return UserProductListing(
          imageUrl: imageUrl,
          title: (data['title'] as String? ?? 'Unnamed Product'),
          price: data['price'],
          condition: data['condition'],
          location: data['location'],
          isFavorite: isFavorite,
          distanceKm: distanceKm,
          // Home stays compact — just the "x.x km" badge, no location text
          // folded into it.
          showDistanceWithLocation: false,
          onPressed: () => _openDetail(context, data),
          onFavoriteToggle: () => _toggleWishlist(context),
        );
      },
    );
  }

  void _openDetail(BuildContext context, Map<String, dynamic> data) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => UserProductDetailsPage(
          productId: doc.id,
          productData: data,
        ),
      ),
    );
  }

  /// The heart flips instantly (optimistic update inside WishlistService);
  /// if the Firestore write fails the service restores the previous state
  /// and we just tell the user.
  Future<void> _toggleWishlist(BuildContext context) async {
    final ok = await WishlistService.instance.toggle(doc.id);
    if (!ok && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Could not update favorites. Try again.'),
        ),
      );
    }
  }
}