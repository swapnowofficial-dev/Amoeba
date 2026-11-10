import 'package:cloud_firestore/cloud_firestore.dart';

import 'paged_feed.dart';

typedef ProductDoc = QueryDocumentSnapshot<Map<String, dynamic>>;

/// Builds the homepage product feed on top of [PagedFeed].
///
/// Query (unchanged ordering from the old implementation):
///   UserProductList  [where category in (...)]  orderBy createdAt DESC
///
/// OLD: one real-time listener over `limit(200)` — all 200 docs billed on
/// every app open and every cold listener restart, and 200 docs held in
/// memory.
/// NEW: a live listener over the newest [pageSize] docs + one-time
/// `startAfterDocument` pages as the user scrolls.
class ProductFeed {
  ProductFeed._();

  /// Within the requested 20–25 window.
  static const int pageSize = 24;

  /// Firestore allows at most 30 values in a `whereIn`. The app has 22
  /// categories so this always fits; the guard just keeps a future category
  /// addition from throwing (it falls back to filtering on the client, which
  /// HomePage still does anyway).
  static const int _maxWhereIn = 30;

  static Query<Map<String, dynamic>> _query(Set<String> categories) {
    Query<Map<String, dynamic>> q =
        FirebaseFirestore.instance.collection('UserProductList');
    if (categories.isNotEmpty && categories.length <= _maxWhereIn) {
      // Server-side category filter: needs the composite index
      // (category ASC, createdAt DESC) — see firestore.indexes.json.
      q = q.where('category', whereIn: categories.toList());
    }
    return q.orderBy('createdAt', descending: true);
  }

  static PagedFeed<ProductDoc> create({Set<String> categories = const {}}) {
    return PagedFeed<ProductDoc>(
      pageSize: pageSize,
      idOf: (d) => d.id,
      sortKeyOf: (d) {
        final ts = d.data()['createdAt'];
        return ts is Timestamp ? ts.microsecondsSinceEpoch : 0;
      },
      openHead: (limit) =>
          _query(categories).limit(limit).snapshots().map((s) => s.docs),
      fetchAfter: (cursor, limit) async {
        final snap =
            await _query(categories).startAfterDocument(cursor).limit(limit).get();
        return snap.docs;
      },
    );
  }
}
