import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'chatservice.dart';
import 'extra_offer.dart';

/// Handles the swap-request lifecycle:
/// create (pending, with dedup check) → accept (creates chat, sets intent)
/// / decline, plus an "active swaps" stream so an accepted chat stays
/// reachable even if the user backs out without sending a message, and
/// logging completed OR cancelled exchanges to history.
///
/// FIRESTORE RULES NOTE:
///   List-style queries (acceptedRequestsForProduct, myActiveSwaps, the
///   dedup check) all filter on `participants` (arrayContains) because
///   Firestore security rules can only authorize a *list* query if the rule
///   can be proven true from the query's own filters — it can't evaluate
///   `fromUserId == auth.uid || toUserId == auth.uid` per document before
///   deciding whether to run the query. `participants` lets the rule be
///   `request.auth.uid in resource.data.participants`, which Firestore CAN
///   verify directly against the query filter.
///
/// FIRESTORE INDEXES NEEDED (Console → Firestore → Indexes, or
/// firestore.indexes.json — Firestore will also throw a console error with
/// a direct "create index" link the first time each query runs):
///   swapRequests: (toUserId ASC, status ASC, createdAt DESC)
///   swapRequests: (fromUserId ASC, createdAt DESC)
///   swapRequests: (participants ARRAY_CONTAINS, fromUserId ASC, listedProduct.id ASC, status ASC)
///   swapRequests: (participants ARRAY_CONTAINS, status ASC, respondedAt DESC)
///   swapRequests: (fromUserId ASC, toUserId ASC, status ASC)
///   exchangeHistory: (participants ARRAY_CONTAINS, completedAt DESC)
///
///   NOTE: the third index above changed shape (added `fromUserId ASC`) as
///   part of the "same user can send multiple requests for the same
///   product" fix — see getMyActiveRequestForProduct / _hasActiveRequest
///   below. If you already deployed the old 3-field version, Firestore
///   will prompt for a new composite index the first time this runs;
///   follow the console link (or update firestore.indexes.json) rather
///   than reusing the old index.
///
///   NOTE: the fifth index (fromUserId, toUserId, status) is used by
///   getMyActiveRequestWithUser for the "one active swap per user pair"
///   check — it covers both directions since the two uid values are just
///   swapped between the two queries, so only one composite index is
///   needed for all four of that method's point queries.
///
/// FIRESTORE RULES NEEDED for swapRequests:
///   match /swapRequests/{requestId} {
///     allow read: if request.auth != null &&
///       request.auth.uid in resource.data.participants;
///     allow create: if request.auth != null &&
///       request.auth.uid == request.resource.data.fromUserId &&
///       request.resource.data.participants ==
///         [request.resource.data.fromUserId, request.resource.data.toUserId];
///     allow update: if request.auth != null &&
///       request.auth.uid in resource.data.participants;
///   }
class SwapRequestService {
  final _firestore = FirebaseFirestore.instance;
  final _auth = FirebaseAuth.instance;
  final _chatService = ChatService();

  // ── CREATE ────────────────────────────────────────────────────────────────

  /// FIX(dedup): returns MY OWN pending/accepted request for this product,
  /// if one exists — as a full data map (with its doc id under 'id'),
  /// not just a bool. This is what lets the product page show "Request
  /// already sent" / "Continue chat" up front, instead of only detecting
  /// the duplicate after the user has re-selected an item and gone
  /// through the whole swap + safety-sheet flow again.
  ///
  /// Filters on `fromUserId == me` in addition to `participants
  /// arrayContains me` so this only ever matches requests *I sent* — not
  /// a request someone else sent *to* me for the same product (which
  /// would also have me in `participants`). That case shouldn't currently
  /// be reachable (sellers are blocked from swapping their own listing),
  /// but the explicit filter keeps this method correct even if that
  /// changes later, and makes the intent unambiguous at the call site.
  Future<Map<String, dynamic>?> getMyActiveRequestForProduct(
      String productId) async {
    if (productId.isEmpty) return null; // can't look up without a real id
    final me = _auth.currentUser?.uid;
    if (me == null) return null;

    final results = await Future.wait([
      _firestore
          .collection('swapRequests')
          .where('participants', arrayContains: me)
          .where('fromUserId', isEqualTo: me)
          .where('listedProduct.id', isEqualTo: productId)
          .where('status', isEqualTo: 'pending')
          .limit(1)
          .get(),
      _firestore
          .collection('swapRequests')
          .where('participants', arrayContains: me)
          .where('fromUserId', isEqualTo: me)
          .where('listedProduct.id', isEqualTo: productId)
          .where('status', isEqualTo: 'accepted')
          .limit(1)
          .get(),
    ]);

    for (final snap in results) {
      if (snap.docs.isNotEmpty) {
        final doc = snap.docs.first;
        return {'id': doc.id, ...doc.data() as Map<String, dynamic>};
      }
    }
    return null;
  }

  /// Returns true if I already have a pending or accepted swap request for
  /// this product. Kept as a server-side backstop inside createSwapRequest
  /// (race conditions, stale UI, a second device, etc.) — the product page
  /// now also checks this up front via getMyActiveRequestForProduct so the
  /// user isn't even offered the flow again in the common case.
  Future<bool> _hasActiveRequest(String productId) async {
    final existing = await getMyActiveRequestForProduct(productId);
    return existing != null;
  }

  /// FIX(one-swap-per-user): returns the pending/accepted swap request that
  /// already exists between me and [otherUserId] — on ANY product, in
  /// EITHER direction (I sent it, or they sent it to me) — if one exists.
  /// This is what stops a user from opening a second, unrelated swap with
  /// someone they already have a live swap with; the pair has to resolve
  /// (complete or cancel) the current one first.
  ///
  /// Two directions × two statuses = 4 point queries rather than a single
  /// `whereIn`, mirroring getMyActiveRequestForProduct above — Firestore
  /// can't combine `status in [...]` with the other equality filters
  /// without a different composite index per combination anyway, so
  /// separate queries keep the index list short and predictable.
  Future<Map<String, dynamic>?> getMyActiveRequestWithUser(
      String otherUserId) async {
    final me = _auth.currentUser?.uid;
    if (me == null || otherUserId.isEmpty) return null;

    final results = await Future.wait([
      _firestore
          .collection('swapRequests')
          .where('fromUserId', isEqualTo: me)
          .where('toUserId', isEqualTo: otherUserId)
          .where('status', isEqualTo: 'pending')
          .limit(1)
          .get(),
      _firestore
          .collection('swapRequests')
          .where('fromUserId', isEqualTo: me)
          .where('toUserId', isEqualTo: otherUserId)
          .where('status', isEqualTo: 'accepted')
          .limit(1)
          .get(),
      _firestore
          .collection('swapRequests')
          .where('fromUserId', isEqualTo: otherUserId)
          .where('toUserId', isEqualTo: me)
          .where('status', isEqualTo: 'pending')
          .limit(1)
          .get(),
      _firestore
          .collection('swapRequests')
          .where('fromUserId', isEqualTo: otherUserId)
          .where('toUserId', isEqualTo: me)
          .where('status', isEqualTo: 'accepted')
          .limit(1)
          .get(),
    ]);

    for (final snap in results) {
      if (snap.docs.isNotEmpty) {
        final doc = snap.docs.first;
        return {'id': doc.id, ...doc.data() as Map<String, dynamic>};
      }
    }
    return null;
  }

  /// Throws if I already have an active (pending/accepted) request for this
  /// product, OR an active request with this same person on ANY OTHER
  /// product — prevents spamming the same seller from repeat visits to the
  /// product page, and stops a second, unrelated swap from being opened
  /// with someone the current swap hasn't been resolved with yet.
  Future<String> createSwapRequest({
    required String toUserId,
    required String toUserName,
    required String toUserImage,
    required Map<String, dynamic> listedProduct, // must include a real 'id'
    required List<Map<String, dynamic>> offeredProducts,
    // NEW: 'swap' (default — unchanged behaviour) or 'buy'. A buy request is
    // for users with nothing to offer: it carries NO offeredProducts, and the
    // Firestore rules only allow it for users who have lifetime access.
    String requestType = 'swap',
    // NEW: optional sweetener on a swap — see lib/chats/extra_offer.dart for
    // the exact shape ({type:'product'|'cash', amount?, message}). Pass null
    // for none; the key is then left out of the doc entirely.
    Map<String, dynamic>? extraOffer,
  }) async {
    final me = _auth.currentUser!;
    final productId = (listedProduct['id'] as String?) ?? '';

    final isBuy = requestType == 'buy';
    if (requestType != 'swap' && !isBuy) {
      throw Exception('Unknown request type.');
    }
    if (isBuy && offeredProducts.isNotEmpty) {
      throw Exception('A buy request cannot include offered products.');
    }
    if (!isBuy && offeredProducts.isEmpty) {
      throw Exception('Pick a product to offer.');
    }

    // Validate + normalise the extra offer (mirrors the Firestore rules, so a
    // bad value fails here with a readable message instead of a bare
    // permission-denied).
    Map<String, dynamic>? cleanExtra;
    if (extraOffer != null) {
      if (isBuy) throw Exception('A buy request cannot include an extra offer.');
      final type = extraOffer['type'];
      final message =
      ((extraOffer['message'] as String?) ?? '').trim();
      if (message.length > kExtraOfferMaxMessage) {
        throw Exception('Your message is too long (max $kExtraOfferMaxMessage characters).');
      }
      if (type == 'product') {
        if (offeredProducts.length != 2) {
          throw Exception('Pick the additional product to include.');
        }
        cleanExtra = {'type': 'product', 'message': message};
      } else if (type == 'cash') {
        final amount = extraOffer['amount'];
        if (amount is! int || amount <= 0 || amount > kExtraOfferMaxAmount) {
          throw Exception('Enter a valid additional amount.');
        }
        if (offeredProducts.length != 1) {
          throw Exception('An additional amount goes with a single product.');
        }
        cleanExtra = {'type': 'cash', 'amount': amount, 'message': message};
      } else {
        throw Exception('Unknown extra offer type.');
      }
    }

    if (await _hasActiveRequest(productId)) {
      throw Exception('You already have an active swap request for this item.');
    }

    // FIX(one-swap-per-user): same check, but across the whole relationship
    // with this person rather than just this product — this is the case
    // where product A's swap is already pending/accepted between us and
    // the user tries to start a fresh request on product B.
    if (await getMyActiveRequestWithUser(toUserId) != null) {
      throw Exception(
          'You already have an active swap with this user on another item. '
              'Complete or cancel it before starting a new one.');
    }

    final meDoc = await _firestore.collection('users').doc(me.uid).get();
    final meData = meDoc.data();
    final meName = (meData?['name'] as String?) ?? 'User';
    final meImage = (meData?['profileImage'] as String?) ?? '';

    // FIX(cross-notify-other-requesters): flat array of every UserProductList
    // id this request touches (the listing itself + whatever was offered for
    // it). A seller can have several *different* people's pending/accepted
    // requests open on the same listing at once — nothing before this
    // stopped that — so when one of them is completed, the
    // `onSwapCompleted` Cloud Function needs a cheap way to find every OTHER
    // swapRequests doc referencing the same product id(s) and auto-cancel
    // them. `offeredProducts`/`listedProduct` are maps (and a list of maps),
    // which Firestore can't query into directly — this flat top-level array
    // is what makes an `array-contains-any` lookup possible server-side.
    final productIds = <String>{
      if (productId.isNotEmpty) productId,
      for (final p in offeredProducts)
        if ((p['id'] as String?)?.isNotEmpty == true) p['id'] as String,
    }.toList();

    final ref = await _firestore.collection('swapRequests').add({
      'fromUserId': me.uid,
      'fromUserName': meName,
      'fromUserImage': meImage,
      'toUserId': toUserId,
      'toUserName': toUserName,
      'toUserImage': toUserImage,
      // Required so list-style queries can be authorized by a Firestore
      // rule without per-document evaluation.
      'participants': [me.uid, toUserId],
      'listedProduct': listedProduct,
      'offeredProducts': offeredProducts,
      // NEW: 'swap' | 'buy'. Requests created before this field existed have
      // none and are always treated as swaps by every reader.
      'requestType': isBuy ? 'buy' : 'swap',
      // NEW: only present when the requester added an extra offer. Omitted
      // (not null) otherwise — the Firestore rules check key presence.
      if (cleanExtra != null) 'extraOffer': cleanExtra,
      'productIds': productIds,
      // pending | accepted | declined | completed | cancelled
      'status': 'pending',
      // Set only when `status` is auto-flipped to 'cancelled' by the
      // onSwapCompleted Cloud Function because the item was swapped with
      // someone else first — lets the UI show "Item unavailable" instead
      // of a generic "Cancelled" for this case. Null for every other path.
      'cancelReason': null,
      'chatId': null,
      'createdAt': FieldValue.serverTimestamp(),
      'respondedAt': null,
      'completedAt': null,
    });
    return ref.id;
  }

  // ── STREAMS ───────────────────────────────────────────────────────────────

  /// Requests other people have sent ME, awaiting my response.
  Stream<QuerySnapshot> incomingRequests() {
    final uid = _auth.currentUser!.uid;
    return _firestore
        .collection('swapRequests')
        .where('toUserId', isEqualTo: uid)
        .where('status', isEqualTo: 'pending')
        .orderBy('createdAt', descending: true)
    // PERF: bounded. Live (a new request / a status flip must show up
    // instantly), but never an unbounded result set.
        .limit(50)
        .snapshots();
  }

  /// Requests I've sent, with their current status.
  Stream<QuerySnapshot> sentRequests() {
    final uid = _auth.currentUser!.uid;
    return _firestore
        .collection('swapRequests')
        .where('fromUserId', isEqualTo: uid)
        .orderBy('createdAt', descending: true)
    // PERF: bounded (most recent 100). Status changes stay live.
        .limit(100)
        .snapshots();
  }

  /// Accepted swaps where I'm a participant on EITHER side — this is the
  /// reentry point so an accepted chat is never "lost" just because the
  /// user backed out without sending a message. Once a swap is resolved
  /// (marked successful OR cancelled) its status changes away from
  /// 'accepted' so it drops out of this list and shows up in
  /// myExchangeHistory() instead.
  Stream<QuerySnapshot> myActiveSwaps() {
    final uid = _auth.currentUser!.uid;
    return _firestore
        .collection('swapRequests')
        .where('participants', arrayContains: uid)
        .where('status', isEqualTo: 'accepted')
        .orderBy('respondedAt', descending: true)
    // PERF: bounded; a user realistically has few simultaneous swaps.
        .limit(50)
        .snapshots();
  }

  /// Accepted requests tied to a specific product where I'm a participant
  /// (either side).
  Stream<QuerySnapshot> acceptedRequestsForProduct(String productId) {
    final uid = _auth.currentUser!.uid;
    return _firestore
        .collection('swapRequests')
        .where('listedProduct.id', isEqualTo: productId)
        .where('status', isEqualTo: 'accepted')
        .where('participants', arrayContains: uid)
        .snapshots();
  }

  /// Both completed AND cancelled swaps land here (distinguished by the
  /// `status` field on the exchangeHistory doc) so ExchangeHistoryPage can
  /// show a single combined timeline.
  Stream<QuerySnapshot> myExchangeHistory() {
    final uid = _auth.currentUser!.uid;
    return _firestore
        .collection('exchangeHistory')
        .where('participants', arrayContains: uid)
        .orderBy('completedAt', descending: true)
    // PERF: completed/cancelled history is static — bounded to the most
    // recent 100 (add startAfterDocument paging if users exceed this).
        .limit(100)
        .snapshots();
  }

  // ── ACCEPT / DECLINE ──────────────────────────────────────────────────────

  /// Receiver accepts → creates/reuses the chat, writes the swap intent
  /// (same shape ChatScreen already renders), marks request accepted.
  /// Returns the chatId so the caller can navigate straight there.
  Future<String> acceptRequest(String requestId) async {
    final doc = await _firestore.collection('swapRequests').doc(requestId).get();
    if (!doc.exists) throw Exception('Request no longer exists.');
    final data = doc.data()!;
    if (data['status'] != 'pending') throw Exception('Request already handled.');

    final fromUserId = data['fromUserId'] as String;
    final toUserId = data['toUserId'] as String;
    final myUid = _auth.currentUser!.uid;
    final otherUid = myUid == fromUserId ? toUserId : fromUserId;

    // myUid MUST be first — getOrCreateChat's query filters by
    // arrayContains on this param, and Firestore rules require that
    // value to be request.auth.uid or the query itself gets denied.
    final chatId = await _chatService.getOrCreateChat(myUid, otherUid);

    await _firestore.collection('chats').doc(chatId).set({
      'intent': {
        // NEW: ChatScreen already renders type 'buy' ("Wants to Buy" /
        // "Interested in"); anything without requestType is an old swap.
        'type': data['requestType'] == 'buy' ? 'buy' : 'swap',
        'listedProduct': data['listedProduct'],
        'swapProducts': data['offeredProducts'],
        // NEW: carried into the chat so the banner keeps showing the extra
        // offer after accepting. This write is a *merge*, which deep-merges
        // the nested `intent` map — so when THIS request has no extra offer
        // we must explicitly delete the field, otherwise a stale one from an
        // earlier swap between the same two people would stick around.
        'extraOffer': data['extraOffer'] ?? FieldValue.delete(),
        // Direction of the deal — without these the chat screen can't tell
        // who asked for what, and ends up showing the same "wants X /
        // offering Y" text to both sides regardless of which side they're on.
        'fromUserId': fromUserId,
        'toUserId': toUserId,
        // FIX(live-swap-status-in-chat): lets ChatScreen subscribe to this
        // exact swapRequests doc and react live if its status changes —
        // e.g. auto-cancelled by onSwapCompleted because the seller
        // completed the swap with someone ELSE on the same listing first.
        // Without this the chat's banner was a one-time snapshot that kept
        // showing "Wants to Swap" forever, even long after the request
        // behind it had been resolved one way or another.
        'requestId': requestId,
        'updatedAt': FieldValue.serverTimestamp(),
      }
    }, SetOptions(merge: true));

    await _firestore.collection('swapRequests').doc(requestId).update({
      'status': 'accepted',
      'chatId': chatId,
      'respondedAt': FieldValue.serverTimestamp(),
    });

    return chatId;
  }

  Future<void> declineRequest(String requestId) async {
    await _firestore.collection('swapRequests').doc(requestId).update({
      'status': 'declined',
      'respondedAt': FieldValue.serverTimestamp(),
    });
  }

  // ── EXCHANGE RESOLUTION (successful / cancelled) ────────────────────────

  /// Marks an accepted swap as successfully completed. Writes a matching
  /// exchangeHistory doc (status: 'completed') and flips the swapRequests
  /// doc's status so it drops out of myActiveSwaps().
  Future<void> markExchangeSuccessful({
    required String requestId,
    required String otherUserId,
    required String otherUserName,
    required Map<String, dynamic> listedProduct,
    required List<Map<String, dynamic>> offeredProducts,
    String? chatId,
  }) async {
    final me = _auth.currentUser!;
    final myName = me.displayName ?? 'You';

    await _firestore.collection('exchangeHistory').add({
      'participants': [me.uid, otherUserId],
      'participantNames': {me.uid: myName, otherUserId: otherUserName},
      'requestId': requestId,
      'chatId': chatId,
      'listedProduct': listedProduct,
      'offeredProducts': offeredProducts,
      // Distinguishes this from a cancelled entry in ExchangeHistoryPage.
      'status': 'completed',
      'completedBy': me.uid,
      'completedAt': FieldValue.serverTimestamp(),
    });

    await _firestore.collection('swapRequests').doc(requestId).update({
      'status': 'completed',
      'completedAt': FieldValue.serverTimestamp(),
    });
  }

  /// NEW: cancels an accepted swap instead of completing it (either side can
  /// cancel). Mirrors markExchangeSuccessful's shape so both show up in the
  /// same myExchangeHistory() stream, just tagged status: 'cancelled'.
  Future<void> cancelSwap({
    required String requestId,
    required String otherUserId,
    required String otherUserName,
    required Map<String, dynamic> listedProduct,
    required List<Map<String, dynamic>> offeredProducts,
    String? chatId,
  }) async {
    final me = _auth.currentUser!;
    final myName = me.displayName ?? 'You';

    await _firestore.collection('exchangeHistory').add({
      'participants': [me.uid, otherUserId],
      'participantNames': {me.uid: myName, otherUserId: otherUserName},
      'requestId': requestId,
      'chatId': chatId,
      'listedProduct': listedProduct,
      'offeredProducts': offeredProducts,
      'status': 'cancelled',
      // Reuse 'completedBy'/'completedAt' field names (rather than adding
      // cancelledBy/cancelledAt) so myExchangeHistory()'s single
      // orderBy('completedAt') keeps sorting both kinds of entries.
      'completedBy': me.uid,
      'completedAt': FieldValue.serverTimestamp(),
    });

    await _firestore.collection('swapRequests').doc(requestId).update({
      'status': 'cancelled',
      'completedAt': FieldValue.serverTimestamp(),
    });
  }
}