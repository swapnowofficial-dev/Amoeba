import 'dart:async';

import 'package:flutter/foundation.dart';

/// Opens the live "head" of a feed: a limited real-time listener over the
/// newest [limit] items. Each emission is the FULL current window, ordered
/// newest-first (this is exactly what a Firestore `limit(n).snapshots()`
/// listener produces via `snap.docs`).
typedef FeedHeadOpener<D> = Stream<List<D>> Function(int limit);

/// Fetches ONE older page strictly after [cursor] with a one-time read
/// (Firestore: `startAfterDocument(cursor).limit(n).get()`).
typedef FeedPageFetcher<D> = Future<List<D>> Function(D cursor, int limit);

/// Backend-agnostic "live head + cursor-paginated tail" feed.
///
/// WHY THIS SHAPE (read-cost + correctness):
///   * The newest [pageSize] items stay on ONE real-time listener, so new
///     products / chat updates show up immediately and cost only the docs
///     that actually change after the first load.
///   * Older items are fetched with one-time reads, one page per scroll
///     trigger. Pages already downloaded are never downloaded again, and no
///     listener is created per scroll event.
///   * Everything is merged by document id into one map, so a doc that
///     appears in both the head window and a tail page (or moves between
///     them) is never duplicated.
///
/// HEAD-WINDOW SUBTLETY: a `limit(n)` listener reports a doc as "removed"
/// both when it is really deleted AND when newer docs push it out of the
/// window. We tell them apart by sort key: a doc that disappeared while its
/// key is still INSIDE the window's range (newer than the window's oldest
/// item) was really deleted / stopped matching; one that is older than the
/// window's tail merely slipped out and must be kept. If the window isn't
/// full, it covers the whole result set, so any missing doc is a real removal.
///
/// Pure Dart (only `ChangeNotifier` from foundation) so it is unit-testable
/// without Firebase — see test/paged_feed_test.dart.
class PagedFeed<D> extends ChangeNotifier {
  PagedFeed({
    required this.pageSize,
    required this.idOf,
    required this.sortKeyOf,
    required this.openHead,
    required this.fetchAfter,
  }) : assert(pageSize > 0);

  final int pageSize;
  final String Function(D) idOf;

  /// Larger = newer. Must be stable for a given doc (createdAt) or move only
  /// forward (chat `timestamp`).
  final int Function(D) sortKeyOf;
  final FeedHeadOpener<D> openHead;
  final FeedPageFetcher<D> fetchAfter;

  // ── State ────────────────────────────────────────────────────────────────
  final Map<String, D> _items = {};
  Set<String> _headIds = {};
  List<D> _sorted = const [];

  StreamSubscription<List<D>>? _headSub;
  D? _cursor;
  bool _hasMore = true;
  bool _initialLoading = true;
  bool _loadingMore = false;
  bool _firstEventSeen = false;
  bool _tailFetched = false; // once true, the cursor is owned by tail pages
  bool _pendingReset = false; // refresh(): drop stale items on first event
  Object? _error;
  Object? _loadMoreError;
  bool _disposed = false;

  /// Bumped on every (re)start so late results from an old run are ignored.
  int _generation = 0;
  Completer<void>? _firstEventCompleter;

  // ── Public read-only state ───────────────────────────────────────────────
  /// Newest-first, de-duplicated snapshot of everything loaded so far.
  List<D> get items => _sorted;
  bool get isInitialLoading => _initialLoading;
  bool get isLoadingMore => _loadingMore;
  bool get hasMore => _hasMore;

  /// Error from the live head / first load (nothing to show yet, or the
  /// listener died). Cleared by a successful head event or [retry].
  Object? get error => _error;

  /// Error from the last "load older" attempt. Cleared on the next attempt.
  Object? get loadMoreError => _loadMoreError;

  /// True once everything has been loaded and there is at least one item.
  bool get reachedEnd =>
      !_initialLoading && !_hasMore && _sorted.isNotEmpty && _error == null;

  // ── Lifecycle ────────────────────────────────────────────────────────────
  /// Starts (or fully restarts) the feed from scratch.
  void start() => _begin(keepStaleItems: false);

  /// Pull-to-refresh: re-opens the head and discards loaded tail pages, but
  /// keeps the current items on screen until fresh data arrives.
  Future<void> refresh() {
    _begin(keepStaleItems: true);
    return _firstEventCompleter?.future ?? Future.value();
  }

  /// Retry after a head/initial error. Keeps what is already loaded.
  void retry() {
    if (_disposed) return;
    if (_items.isEmpty) {
      _begin(keepStaleItems: false);
    } else {
      _error = null;
      _subscribeHead(_generation);
      _notify();
    }
  }

  void _begin({required bool keepStaleItems}) {
    if (_disposed) return;
    _generation++;
    _headSub?.cancel();
    _headSub = null;

    _firstEventSeen = false;
    _tailFetched = false;
    _cursor = null;
    _hasMore = true;
    _loadingMore = false;
    _error = null;
    _loadMoreError = null;
    _headIds = {};
    _firstEventCompleter = Completer<void>();

    if (keepStaleItems && _items.isNotEmpty) {
      _pendingReset = true;
      _initialLoading = false;
    } else {
      _pendingReset = false;
      _items.clear();
      _sorted = const [];
      _initialLoading = true;
    }
    _subscribeHead(_generation);
    _notify();
  }

  void _subscribeHead(int gen) {
    _headSub?.cancel();
    _headSub = openHead(pageSize).listen(
      (docs) => _onHead(gen, docs),
      onError: (Object e, StackTrace st) {
        if (gen != _generation || _disposed) return;
        _error = e;
        _initialLoading = false;
        _completeFirstEvent();
        _notify();
      },
      cancelOnError: false,
    );
  }

  void _onHead(int gen, List<D> docs) {
    if (gen != _generation || _disposed) return;

    final newIds = <String>{for (final d in docs) idOf(d)};

    if (_pendingReset) {
      // First fresh data after a pull-to-refresh: stale tail pages and
      // anything deleted meanwhile are dropped in one step (no flicker).
      _items.clear();
      _headIds = {};
      _pendingReset = false;
    }

    if (_firstEventSeen) {
      // Real removals only — see "HEAD-WINDOW SUBTLETY" above.
      final windowFull = docs.length >= pageSize;
      int? tailKey;
      for (final d in docs) {
        final k = sortKeyOf(d);
        if (tailKey == null || k < tailKey) tailKey = k;
      }
      for (final id in _headIds) {
        if (newIds.contains(id)) continue;
        final old = _items[id];
        if (old == null) continue;
        final slippedOut =
            windowFull && tailKey != null && sortKeyOf(old) <= tailKey;
        if (!slippedOut) _items.remove(id);
      }
    }

    // Newest server data always wins for docs in the live window.
    for (final d in docs) {
      _items[idOf(d)] = d;
    }
    _headIds = newIds;

    // Until the first "load older", the pagination cursor simply tracks the
    // tail of the live window (this also self-corrects if the very first
    // emission was a partial cache snapshot).
    if (!_tailFetched) {
      _cursor = docs.isEmpty ? null : docs.last;
      _hasMore = docs.length >= pageSize;
    }

    _firstEventSeen = true;
    _initialLoading = false;
    _error = null;
    _rebuildSorted();
    _completeFirstEvent();
    _notify();
  }

  /// Loads the next older page. Safe to call from a scroll listener on every
  /// tick: concurrent / redundant calls are ignored.
  Future<void> loadMore() async {
    if (_disposed ||
        _loadingMore ||
        _initialLoading ||
        !_hasMore ||
        _cursor == null ||
        !_firstEventSeen) {
      return;
    }
    final gen = _generation;
    _loadingMore = true;
    _loadMoreError = null;
    _notify();

    try {
      final page = await fetchAfter(_cursor as D, pageSize);
      if (gen != _generation || _disposed) return;

      for (final d in page) {
        // putIfAbsent: never overwrite fresher live-window data with a
        // one-time read of the same doc.
        _items.putIfAbsent(idOf(d), () => d);
      }
      _tailFetched = true;
      if (page.isNotEmpty) _cursor = page.last;
      _hasMore = page.length >= pageSize;
      _rebuildSorted();
    } catch (e) {
      if (gen == _generation && !_disposed) _loadMoreError = e;
    } finally {
      if (gen == _generation && !_disposed) {
        _loadingMore = false;
        _notify();
      }
    }
  }

  /// Drops an item locally (e.g. after the user deleted a chat) without
  /// waiting for the live window to notice. Tail pages are not live, so this
  /// is also how deletions made on this device reach already-loaded pages.
  void removeLocally(String id) {
    if (_disposed) return;
    if (_items.remove(id) != null) {
      _headIds.remove(id);
      _rebuildSorted();
      _notify();
    }
  }

  void _rebuildSorted() {
    final list = _items.values.toList()
      ..sort((a, b) {
        final c = sortKeyOf(b).compareTo(sortKeyOf(a));
        return c != 0 ? c : idOf(a).compareTo(idOf(b));
      });
    _sorted = List.unmodifiable(list);
  }

  void _completeFirstEvent() {
    final c = _firstEventCompleter;
    if (c != null && !c.isCompleted) c.complete();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _headSub?.cancel();
    _headSub = null;
    _completeFirstEvent();
    super.dispose();
  }
}
