import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';

/// App-wide wishlist state: ONE Firestore listener on
/// `users/{uid}/wishlist`, shared by the homepage, the wishlist page and any
/// future screen (product details, etc.).
///
/// OLD: HomePage owned a private subscription + notifier, and WishlistPage
/// opened a second one — and re-created it on every `setState` because its
/// stream was a getter evaluated inside `build`, re-reading every wishlisted
/// product each time.
/// NEW: screens call [acquire] in initState / [release] in dispose. The
/// listener lives while at least one screen holds it, so Home + Wishlist
/// together still cost a single subscription, and state stays consistent
/// between them by construction.
///
/// Favourite ids live in a Set (O(1) lookup per product card). The Set keeps
/// newest-first insertion order, which WishlistPage uses for display order.
class WishlistService {
  WishlistService._();
  static final WishlistService instance = WishlistService._();

  /// Favourite product ids, newest first. Notifier → only widgets that
  /// listen (the heart icons) rebuild, never the whole page.
  final ValueNotifier<Set<String>> favoriteIds =
      ValueNotifier<Set<String>>(const <String>{});

  /// False until the first snapshot for the current user has arrived.
  final ValueNotifier<bool> isReady = ValueNotifier<bool>(false);

  /// True when the live listener died (permission / network). Screens show
  /// an error + retry instead of an endless spinner; see [retry].
  final ValueNotifier<bool> hasError = ValueNotifier<bool>(false);

  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _sub;
  int _holders = 0;
  String? _uid;

  // Last server-confirmed ids (newest first).
  List<String> _serverIds = const [];
  // Optimistic overrides for taps whose write hasn't finished: id → desired.
  final Map<String, bool> _pending = {};

  bool isFavorite(String productId) => favoriteIds.value.contains(productId);

  /// Call from initState of every screen that needs wishlist state.
  void acquire() {
    _holders++;
    _ensureListening();
  }

  /// Call from dispose of every screen that called [acquire].
  void release() {
    if (_holders > 0) _holders--;
    if (_holders == 0) _stop(clearState: true);
  }

  /// Re-attaches the listener after an error.
  void retry() {
    hasError.value = false;
    _ensureListening();
  }

  void _ensureListening() {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) return;

    // Account switched while the app was running → never leak the previous
    // user's favourites.
    if (_uid != null && _uid != uid) _stop(clearState: true);
    if (_sub != null) return;

    _uid = uid;
    _sub = FirebaseFirestore.instance
        .collection('users')
        .doc(uid)
        .collection('wishlist')
        .snapshots()
        .listen(
      (snap) {
        final docs = snap.docs.toList()
          ..sort((a, b) {
            // Pending serverTimestamp is null locally → treat as newest.
            final ta = a.data()['addedAt'];
            final tb = b.data()['addedAt'];
            final ma = ta is Timestamp ? ta.millisecondsSinceEpoch : 1 << 62;
            final mb = tb is Timestamp ? tb.millisecondsSinceEpoch : 1 << 62;
            return mb.compareTo(ma);
          });
        _serverIds = docs.map((d) => d.id).toList(growable: false);
        isReady.value = true;
        hasError.value = false;
        _publish();
      },
      onError: (Object e) {
        if (kDebugMode) debugPrint('WishlistService listener error: $e');
        // Keep whatever we have; retry() / the next acquire() re-listens.
        _sub?.cancel();
        _sub = null;
        hasError.value = true;
      },
    );
  }

  void _stop({required bool clearState}) {
    _sub?.cancel();
    _sub = null;
    _uid = null;
    _pending.clear();
    if (clearState) {
      _serverIds = const [];
      isReady.value = false;
      hasError.value = false;
      favoriteIds.value = const <String>{};
    }
  }

  /// server state + optimistic overrides → what the UI should show.
  void _publish() {
    final result = <String>{};
    // Optimistic adds (not yet on the server) go first = newest.
    for (final e in _pending.entries) {
      if (e.value) result.add(e.key);
    }
    for (final id in _serverIds) {
      if (_pending[id] == false) continue; // optimistic removal
      result.add(id);
    }
    favoriteIds.value = result;
  }

  final Set<String> _inFlight = {};

  /// Flips the favourite state of [productId].
  ///
  /// The UI updates immediately (optimistic). If the Firestore write fails
  /// the previous state is restored and `false` is returned so the caller can
  /// show an error. Double-taps while a write is still running are ignored
  /// (they would otherwise race and could leave the heart out of sync).
  Future<bool> toggle(String productId) async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) return false;
    if (_inFlight.contains(productId)) return true;

    final target = !isFavorite(productId);
    _inFlight.add(productId);
    _pending[productId] = target;
    _publish();

    final ref = FirebaseFirestore.instance
        .collection('users')
        .doc(uid)
        .collection('wishlist')
        .doc(productId);

    try {
      if (target) {
        await ref.set({
          'productId': productId,
          'addedAt': FieldValue.serverTimestamp(),
        });
      } else {
        await ref.delete();
      }
      return true;
    } catch (e) {
      if (kDebugMode) debugPrint('Wishlist toggle failed: $e');
      return false;
    } finally {
      // Success: the listener already reflected the local write (latency
      // compensation), so dropping the override changes nothing visible.
      // Failure: dropping it restores the server-confirmed state.
      _pending.remove(productId);
      _inFlight.remove(productId);
      _publish();
    }
  }
}
