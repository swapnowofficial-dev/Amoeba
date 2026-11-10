import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:amoeba/services/paged_feed.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Fake backend that behaves like a Firestore collection ordered by a sort key
// DESC, with:
//   • a live `limit(n)` listener  → openHead
//   • a one-time `startAfterDocument(cursor).limit(n)` read → fetchAfter
// No Firebase credentials or network are involved.
// ─────────────────────────────────────────────────────────────────────────────

class Item {
  Item(this.id, this.key);
  final String id;
  int key; // larger = newer
  @override
  String toString() => '$id@$key';
}

class FakeBackend {
  FakeBackend(int count) {
    for (var i = 1; i <= count; i++) {
      docs.add(Item('p$i', i));
    }
  }

  final List<Item> docs = [];
  final List<StreamController<List<Item>>> _heads = [];
  int fetchCalls = 0;
  int headOpens = 0;
  Object? failNextFetch;
  Completer<void>? fetchGate;

  List<Item> _sortedDesc() => (docs.toList()
    ..sort((a, b) => b.key.compareTo(a.key)));

  List<Item> window(int limit) => _sortedDesc().take(limit).toList();

  /// Pushes the current window to every open listener (what Firestore does
  /// after any write that affects the query).
  void emit(int limit) {
    for (final c in _heads) {
      if (!c.isClosed) c.add(window(limit));
    }
  }

  Stream<List<Item>> openHead(int limit) {
    headOpens++;
    late StreamController<List<Item>> c;
    c = StreamController<List<Item>>(
      onListen: () => scheduleMicrotask(() {
        if (!c.isClosed) c.add(window(limit));
      }),
      onCancel: () => _heads.remove(c),
    );
    _heads.add(c);
    return c.stream;
  }

  int get openListeners => _heads.length;

  Future<List<Item>> fetchAfter(Item cursor, int limit) async {
    fetchCalls++;
    if (fetchGate != null) await fetchGate!.future;
    final err = failNextFetch;
    if (err != null) {
      failNextFetch = null;
      throw err;
    }
    return _sortedDesc().where((d) => d.key < cursor.key).take(limit).toList();
  }
}

PagedFeed<Item> makeFeed(FakeBackend b, {int pageSize = 20}) => PagedFeed<Item>(
      pageSize: pageSize,
      idOf: (d) => d.id,
      sortKeyOf: (d) => d.key,
      openHead: b.openHead,
      fetchAfter: b.fetchAfter,
    );

Future<void> settle() => Future<void>.delayed(Duration.zero);

void expectNoDuplicates(PagedFeed<Item> f) {
  final ids = f.items.map((e) => e.id).toList();
  expect(ids.toSet().length, equals(ids.length));
}

void main() {
  group('initial load', () {
    test('fetches only one page, not the whole collection', () async {
      final b = FakeBackend(60);
      final f = makeFeed(b)..start();
      expect(f.isInitialLoading, isTrue);
      await settle();
      expect(f.isInitialLoading, isFalse);
      expect(f.items, hasLength(20));
      expect(f.hasMore, isTrue);
      expect(f.items.first.id, equals('p60')); // newest first
      expect(b.fetchCalls, equals(0)); // head only, no extra reads
      f.dispose();
    });

    test('empty collection → empty, no more, not an error', () async {
      final b = FakeBackend(0);
      final f = makeFeed(b)..start();
      await settle();
      expect(f.items, isEmpty);
      expect(f.hasMore, isFalse);
      expect(f.isInitialLoading, isFalse);
      expect(f.error, isNull);
      expect(f.reachedEnd, isFalse);
      f.dispose();
    });

    test('fewer docs than a page → hasMore is false immediately', () async {
      final f = makeFeed(FakeBackend(7))..start();
      await settle();
      expect(f.items, hasLength(7));
      expect(f.hasMore, isFalse);
      expect(f.reachedEnd, isTrue);
      f.dispose();
    });
  });

  group('pagination', () {
    test('loads multiple pages in order and reaches the end', () async {
      final b = FakeBackend(50);
      final f = makeFeed(b)..start();
      await settle();

      await f.loadMore();
      expect(f.items, hasLength(40));
      expect(f.hasMore, isTrue);

      await f.loadMore();
      expect(f.items, hasLength(50));
      expect(f.hasMore, isFalse);
      expect(f.reachedEnd, isTrue);
      expect(b.fetchCalls, equals(2));

      // Strictly newest → oldest, no gaps.
      final keys = f.items.map((e) => e.key).toList();
      expect(keys, equals(List.generate(50, (i) => 50 - i)));
      expectNoDuplicates(f);

      // Calling again at the end must not hit the backend.
      await f.loadMore();
      expect(b.fetchCalls, equals(2));
      f.dispose();
    });

    test('exact multiple of page size: one extra empty page, then end',
        () async {
      final b = FakeBackend(40);
      final f = makeFeed(b)..start();
      await settle();
      await f.loadMore();
      expect(f.items, hasLength(40));
      expect(f.hasMore, isTrue); // can't know yet
      await f.loadMore();
      expect(f.hasMore, isFalse);
      expect(f.items, hasLength(40));
      f.dispose();
    });

    test('concurrent loadMore calls issue only ONE request', () async {
      final b = FakeBackend(60)..fetchGate = Completer<void>();
      final f = makeFeed(b)..start();
      await settle();

      final a = f.loadMore();
      final c = f.loadMore();
      final d = f.loadMore();
      expect(f.isLoadingMore, isTrue);
      expect(b.fetchCalls, equals(1));

      b.fetchGate!.complete();
      await Future.wait([a, c, d]);
      expect(f.items, hasLength(40));
      expect(b.fetchCalls, equals(1));
      expect(f.isLoadingMore, isFalse);
      f.dispose();
    });

    test('scrolling never opens another listener', () async {
      final b = FakeBackend(100);
      final f = makeFeed(b)..start();
      await settle();
      for (var i = 0; i < 4; i++) {
        await f.loadMore();
      }
      expect(b.headOpens, equals(1));
      expect(b.openListeners, equals(1));
      f.dispose();
    });
  });

  group('live updates', () {
    test('newly published product appears on top with no duplicates',
        () async {
      final b = FakeBackend(50);
      final f = makeFeed(b)..start();
      await settle();

      b.docs.add(Item('new1', 100));
      b.emit(20);
      await settle();

      expect(f.items.first.id, equals('new1'));
      // The doc pushed out of the live window is KEPT (slipped, not deleted).
      expect(f.items, hasLength(21));
      expectNoDuplicates(f);

      // Paginating afterwards neither loses nor duplicates anything.
      await f.loadMore();
      await f.loadMore();
      await f.loadMore();
      expect(f.items, hasLength(51));
      expectNoDuplicates(f);
      f.dispose();
    });

    test('publishing after pages were loaded keeps pagination consistent',
        () async {
      final b = FakeBackend(50);
      final f = makeFeed(b)..start();
      await settle();
      await f.loadMore(); // 40 loaded

      b.docs.add(Item('new1', 100));
      b.emit(20);
      await settle();
      expect(f.items.first.id, equals('new1'));
      expect(f.items, hasLength(41));

      await f.loadMore();
      expect(f.items, hasLength(51));
      expectNoDuplicates(f);
      f.dispose();
    });

    test('deleted product inside the live window is removed', () async {
      final b = FakeBackend(50);
      final f = makeFeed(b)..start();
      await settle();

      b.docs.removeWhere((d) => d.id == 'p45'); // inside newest 20
      b.emit(20);
      await settle();

      expect(f.items.any((e) => e.id == 'p45'), isFalse);
      // Window refilled by the next-oldest doc → still a full page.
      expect(f.items, hasLength(20));
      expectNoDuplicates(f);
      f.dispose();
    });

    test('product that slips out of the window is NOT mistaken for a delete',
        () async {
      final b = FakeBackend(30);
      final f = makeFeed(b)..start();
      await settle();
      expect(f.items.any((e) => e.id == 'p11'), isTrue); // oldest in window

      for (var i = 0; i < 3; i++) {
        b.docs.add(Item('n$i', 100 + i));
      }
      b.emit(20);
      await settle();
      expect(f.items.any((e) => e.id == 'p11'), isTrue);
      expect(f.items, hasLength(23));
      f.dispose();
    });

    test('older chat-style doc that gets updated moves to top once', () async {
      final b = FakeBackend(50);
      final f = makeFeed(b)..start();
      await settle();
      await f.loadMore();
      await f.loadMore(); // everything loaded

      final old = b.docs.firstWhere((d) => d.id == 'p3');
      old.key = 500; // "new message arrives" → timestamp jumps to newest
      b.emit(20);
      await settle();

      expect(f.items.first.id, equals('p3'));
      expect(f.items, hasLength(50));
      expectNoDuplicates(f);
      f.dispose();
    });

    test('removeLocally drops an already-loaded tail item', () async {
      final b = FakeBackend(50);
      final f = makeFeed(b)..start();
      await settle();
      await f.loadMore();
      f.removeLocally('p15'); // in the already-loaded tail page
      expect(f.items.any((e) => e.id == 'p15'), isFalse);
      expect(f.items, hasLength(39));
      f.dispose();
    });
  });

  group('errors', () {
    test('failed page keeps loaded items and can be retried', () async {
      final b = FakeBackend(60);
      final f = makeFeed(b)..start();
      await settle();

      b.failNextFetch = Exception('offline');
      await f.loadMore();
      expect(f.loadMoreError, isNotNull);
      expect(f.isLoadingMore, isFalse);
      expect(f.items, hasLength(20)); // nothing lost
      expect(f.hasMore, isTrue);

      await f.loadMore(); // retry
      expect(f.loadMoreError, isNull);
      expect(f.items, hasLength(40));
      f.dispose();
    });

    test('initial listener error → error state, retry() recovers', () async {
      var fail = true;
      final b = FakeBackend(30);
      final f = PagedFeed<Item>(
        pageSize: 20,
        idOf: (d) => d.id,
        sortKeyOf: (d) => d.key,
        openHead: (limit) {
          if (fail) {
            return Stream<List<Item>>.error(Exception('permission-denied'));
          }
          return b.openHead(limit);
        },
        fetchAfter: b.fetchAfter,
      )..start();
      await settle();

      expect(f.error, isNotNull);
      expect(f.isInitialLoading, isFalse);
      expect(f.items, isEmpty);

      fail = false;
      f.retry();
      await settle();
      expect(f.error, isNull);
      expect(f.items, hasLength(20));
      f.dispose();
    });
  });

  group('refresh & lifecycle', () {
    test('refresh drops loaded tail pages and re-reads from page one',
        () async {
      final b = FakeBackend(60);
      final f = makeFeed(b)..start();
      await settle();
      await f.loadMore();
      expect(f.items, hasLength(40));

      b.docs.removeWhere((d) => d.id == 'p2'); // deleted in an old page
      await f.refresh();
      expect(f.items, hasLength(20));
      expect(f.hasMore, isTrue);

      await f.loadMore();
      await f.loadMore();
      expect(f.items.any((e) => e.id == 'p2'), isFalse);
      expect(f.items, hasLength(59));
      expectNoDuplicates(f);
      f.dispose();
    });

    test('a page that finishes after refresh() is ignored (race)', () async {
      final gate = Completer<void>();
      final b = FakeBackend(60)..fetchGate = gate;
      final f = makeFeed(b)..start();
      await settle();

      final stale = f.loadMore(); // blocked on the gate
      b.fetchGate = null; // later requests are not gated
      await f.refresh(); // new generation: back to page one
      expect(f.items, hasLength(20));

      gate.complete(); // the OLD request now returns page two…
      await stale;
      // …and must be discarded: no stale page merged, no stuck spinner.
      expect(f.items, hasLength(20));
      expect(f.isLoadingMore, isFalse);

      // The feed is still fully usable afterwards.
      await f.loadMore();
      expect(f.items, hasLength(40));
      expectNoDuplicates(f);
      f.dispose();
    });

    test('dispose cancels the live listener', () async {
      final b = FakeBackend(30);
      final f = makeFeed(b)..start();
      await settle();
      expect(b.openListeners, equals(1));
      f.dispose();
      expect(b.openListeners, equals(0));
    });

    test('request finishing after dispose does not throw', () async {
      final b = FakeBackend(60)..fetchGate = Completer<void>();
      final f = makeFeed(b)..start();
      await settle();
      final pending = f.loadMore();
      f.dispose();
      b.fetchGate!.complete();
      await pending; // must complete without touching a disposed notifier
    });
  });
}
