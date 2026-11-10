import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:amoeba/chats/chatservice.dart';
import 'package:amoeba/custom_loader.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import '../chats/chatscreen.dart';
import '../services/paged_feed.dart';

// ─── Responsive Layout Helper ────────────────────────────────────────────────
class _RL {
  final double w;
  const _RL(this.w);

  bool get isMobile  => w < 600;
  bool get isTablet  => w >= 600 && w < 1024;
  bool get isDesktop => w >= 1024;

  EdgeInsets get listPadding {
    if (isDesktop) return EdgeInsets.symmetric(horizontal: w * 0.2, vertical: 12);
    if (isTablet)  return const EdgeInsets.symmetric(horizontal: 24, vertical: 10);
    return const EdgeInsets.symmetric(horizontal: 12, vertical: 8);
  }

  double get cardMarginBottom {
    if (isDesktop) return 10.0;
    if (isTablet)  return 8.0;
    return 6.0;
  }

  // Compact vertical padding
  EdgeInsets get cardPadding {
    if (isDesktop) return const EdgeInsets.symmetric(horizontal: 16, vertical: 10);
    if (isTablet)  return const EdgeInsets.symmetric(horizontal: 14, vertical: 9);
    return const EdgeInsets.symmetric(horizontal: 12, vertical: 8);
  }

  double get cardRadius {
    if (isDesktop) return 16.0;
    if (isTablet)  return 14.0;
    return 12.0;
  }

  // Smaller avatar
  double get avatarSize {
    if (isDesktop) return 52.0;
    if (isTablet)  return 48.0;
    return 44.0;
  }

  double get avatarRadius {
    if (isDesktop) return 14.0;
    if (isTablet)  return 13.0;
    return 12.0;
  }

  double get avatarFontSize {
    if (isDesktop) return 20.0;
    if (isTablet)  return 18.0;
    return 17.0;
  }

  double get onlineDotSize {
    if (isDesktop) return 11.0;
    if (isTablet)  return 10.0;
    return 9.0;
  }

  double get avatarGap {
    if (isDesktop) return 14.0;
    if (isTablet)  return 12.0;
    return 10.0;
  }

  double get nameFontSize {
    if (isDesktop) return 15.0;
    if (isTablet)  return 14.5;
    return 14.0;
  }

  double get timeFontSize {
    if (isDesktop) return 12.0;
    if (isTablet)  return 11.5;
    return 11.0;
  }

  double get previewFontSize {
    if (isDesktop) return 13.0;
    if (isTablet)  return 12.5;
    return 12.0;
  }

  double get tickSize {
    if (isDesktop) return 15.0;
    if (isTablet)  return 14.0;
    return 13.0;
  }

  double get badgeFontSize {
    if (isDesktop) return 11.0;
    if (isTablet)  return 10.5;
    return 10.0;
  }

  double get badgeMinSize {
    if (isDesktop) return 20.0;
    if (isTablet)  return 19.0;
    return 18.0;
  }

  double get pillFontSize {
    if (isDesktop) return 10.0;
    if (isTablet)  return 9.5;
    return 9.0;
  }

  double get pillIconSize => pillFontSize;

  EdgeInsets get pillPadding {
    if (isDesktop) return const EdgeInsets.symmetric(horizontal: 7, vertical: 2);
    if (isTablet)  return const EdgeInsets.symmetric(horizontal: 6, vertical: 2);
    return const EdgeInsets.symmetric(horizontal: 5, vertical: 2);
  }

  double get emptyIconSize {
    if (isDesktop) return 72.0;
    if (isTablet)  return 64.0;
    return 56.0;
  }

  double get emptyFontSize {
    if (isDesktop) return 17.0;
    if (isTablet)  return 16.0;
    return 15.0;
  }
}

// ─── ChatsPage ────────────────────────────────────────────────────────────────
class ChatsPage extends StatefulWidget {
  const ChatsPage({super.key});

  @override
  State<ChatsPage> createState() => _ChatsPageState();
}

class _ChatsPageState extends State<ChatsPage> {
  final ChatService _chatService = ChatService();
  String get _currentUserId => FirebaseAuth.instance.currentUser?.uid ?? '';

  // ── Paged chat feed ────────────────────────────────────────────────────────
  // OLD: one listener over EVERY chat the user has (no limit), re-created on
  // each rebuild because getUserChats() was called inside build().
  // NEW: a live listener on the newest 20 chats + one-time startAfterDocument
  // pages for older ones. Created ONCE here and disposed in dispose().
  late final PagedFeed<QueryDocumentSnapshot<Map<String, dynamic>>> _feed;
  final ScrollController _scroll = ScrollController();

  // ── Chat partners (name / photo / online / banned) ────────────────────────
  // OLD: one live users/{uid} listener PER ROW (every presence flip of every
  // partner was a billed read while this page was open).
  // NEW: partner profiles are fetched in batches (whereIn documentId) and
  // cached; entries older than _partnerTtl are refreshed in the background
  // when the list changes, and on pull-to-refresh. The open ChatScreen keeps
  // its own live presence for the conversation you're actually in.
  static const Duration _partnerTtl = Duration(minutes: 5);
  final Map<String, _Partner> _partners = {};
  final Set<String> _partnersInFlight = {};

  // ── Unread counts ─────────────────────────────────────────────────────────
  // chatId → unseen count, and the "signature" of the chat doc the count was
  // computed for. A count can only change when the chat doc changes (new
  // message → timestamp/lastSenderId, read → lastStatus), so we re-count only
  // when the signature changes — no per-row listeners.
  final Map<String, int> _unseen = {};
  final Map<String, String> _unseenSig = {};
  bool _syncingUnseen = false;
  bool _syncUnseenAgain = false;

  List<QueryDocumentSnapshot<Map<String, dynamic>>>? _lastItemsRef;

  @override
  void initState() {
    super.initState();
    _feed = _chatService.createChatFeed()
      ..addListener(_onFeedChanged)
      ..start();
    _scroll.addListener(_onScroll);
  }

  @override
  void dispose() {
    _scroll
      ..removeListener(_onScroll)
      ..dispose();
    _feed
      ..removeListener(_onFeedChanged)
      ..dispose(); // cancels the live listener
    super.dispose();
  }

  void _onFeedChanged() {
    if (!mounted) return;
    final items = _feed.items;
    if (identical(items, _lastItemsRef)) return; // only loading flags changed
    _lastItemsRef = items;
    _prefetchPartners(items);
    _syncUnseen();
    // Short list (e.g. several chats hidden) with more pages → keep filling.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      if (_scroll.position.maxScrollExtent <= 0 &&
          _feed.hasMore &&
          _feed.loadMoreError == null) {
        _feed.loadMore();
      }
    });
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    // PagedFeed ignores calls while a request runs / nothing is left. Skip
    // while an error is showing so a bad network isn't hammered per tick —
    // the footer's Retry button is the way out.
    if (_scroll.position.pixels >= _scroll.position.maxScrollExtent - 300 &&
        _feed.loadMoreError == null) {
      _feed.loadMore();
    }
  }

  Future<void> _handleRefresh() async {
    _partners.clear();
    _unseenSig.clear();
    await _feed.refresh();
  }

  // ── Helpers ────────────────────────────────────────────────────────────────
  String _formatTime(Timestamp? timestamp) {
    if (timestamp == null) return '';
    final date = timestamp.toDate();
    final now  = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final d     = DateTime(date.year, date.month, date.day);
    if (d == today) return DateFormat('h:mm a').format(date);
    if (d == today.subtract(const Duration(days: 1))) return 'Yesterday';
    if (now.difference(date).inDays < 7) return DateFormat('EEEE').format(date);
    return DateFormat('d/M/yy').format(date);
  }

  Widget _buildTick(String status, double size) {
    switch (status) {
      case 'seen':
        return Icon(Icons.done_all, size: size, color: const Color(0xFF53BDEB));
      case 'delivered':
        return Icon(Icons.done_all, size: size, color: Colors.grey[400]);
      default:
        return Icon(Icons.done, size: size, color: Colors.grey[400]);
    }
  }

  Widget? _intentBadge(Map<String, dynamic>? intent, _RL rl) {
    if (intent == null) return null;
    switch (intent['type'] as String? ?? '') {
      case 'sell':
        return _pill('Sell', const Color(0xFFD84315), Icons.storefront_outlined, rl);
      case 'swap':
        return _pill('Swap', const Color(0xFF00796B), Icons.swap_horiz_rounded, rl);
      default:
        return null;
    }
  }

  Widget _pill(String label, Color color, IconData icon, _RL rl) {
    return Container(
      padding: rl.pillPadding,
      decoration: BoxDecoration(
        color: color.withOpacity(0.08),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withOpacity(0.22)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: rl.pillIconSize, color: color),
          const SizedBox(width: 3),
          Text(label,
              style: TextStyle(
                  fontSize: rl.pillFontSize,
                  color: color,
                  fontWeight: FontWeight.w600)),
        ],
      ),
    );
  }

  // ── Partner profile batching ──────────────────────────────────────────────
  String? _receiverIdOf(Map<String, dynamic> chatData) {
    final raw = chatData['participants'];
    if (raw is! List) return null;
    for (final id in raw) {
      if (id is String && id.isNotEmpty && id != _currentUserId) return id;
    }
    return null;
  }

  Future<void> _prefetchPartners(
      List<QueryDocumentSnapshot<Map<String, dynamic>>> items) async {
    final now = DateTime.now();
    final need = <String>{};
    for (final d in items) {
      final id = _receiverIdOf(d.data());
      if (id == null || _partnersInFlight.contains(id)) continue;
      final cached = _partners[id];
      if (cached == null || now.difference(cached.fetchedAt) > _partnerTtl) {
        need.add(id);
      }
    }
    if (need.isEmpty) return;
    _partnersInFlight.addAll(need);

    final ids = need.toList();
    try {
      // whereIn(documentId) accepts up to 30 ids → 1 round trip per 30
      // partners. Billing is still 1 read per profile, but never per rebuild.
      for (var i = 0; i < ids.length; i += 30) {
        final chunk = ids.sublist(i, i + 30 > ids.length ? ids.length : i + 30);
        final snap = await FirebaseFirestore.instance
            .collection('users')
            .where(FieldPath.documentId, whereIn: chunk)
            .get();
        final found = <String>{};
        for (final u in snap.docs) {
          found.add(u.id);
          _partners[u.id] = _Partner.fromData(u.data());
        }
        // Profile no longer exists → remembered as missing (row stays hidden,
        // exactly like the old `!userSnap.data!.exists` branch).
        for (final id in chunk) {
          if (!found.contains(id)) _partners[id] = _Partner.missing();
        }
      }
    } catch (e) {
      // Rows fall back to a neutral label instead of vanishing; the entry is
      // already "stale", so the next list change / refresh retries.
      debugPrint('Chat partner fetch failed: $e');
      for (final id in need) {
        _partners.putIfAbsent(id, _Partner.unavailable);
      }
    } finally {
      _partnersInFlight.removeAll(need);
      if (mounted) setState(() {});
    }
  }

  // ── Unread-count syncing ──────────────────────────────────────────────────
  String _signature(Map<String, dynamic> d) {
    final ts = d['timestamp'];
    final micros = ts is Timestamp ? ts.microsecondsSinceEpoch : 0;
    return '$micros|${d['lastStatus']}|${d['lastSenderId']}';
  }

  Future<void> _syncUnseen() async {
    if (_syncingUnseen) {
      _syncUnseenAgain = true;
      return;
    }
    _syncingUnseen = true;
    try {
      do {
        _syncUnseenAgain = false;
        final uid = _currentUserId;
        if (uid.isEmpty) break;

        final stale = <String, String>{};
        for (final d in _feed.items) {
          final sig = _signature(d.data());
          if (_unseenSig[d.id] != sig) stale[d.id] = sig;
        }
        if (stale.isEmpty) break;

        final results = await Future.wait(stale.entries.map((e) async {
          try {
            final n = await _chatService.getUnseenCountOnce(e.key, uid);
            return MapEntry(e.key, (n, e.value));
          } catch (_) {
            // Chat deleted / permission lost / offline → leave the signature
            // unset so a later change retries. Never crash the list.
            return null;
          }
        }));
        if (!mounted) return;
        setState(() {
          for (final r in results) {
            if (r == null) continue;
            _unseen[r.key] = r.value.$1;
            _unseenSig[r.key] = r.value.$2;
          }
        });
      } while (_syncUnseenAgain);
    } finally {
      _syncingUnseen = false;
    }
  }

  /// Opens a conversation and re-counts its unread messages on return —
  /// required for older (non-live) pages, whose chat doc isn't being listened
  /// to, so nothing else would tell us the messages were just read.
  Future<void> _openChat({
    required String chatId,
    required String receiverId,
    required String receiverName,
    required String receiverImage,
  }) async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => ChatScreen(
          chatId: chatId,
          receiverId: receiverId,
          receiverName: receiverName,
          receiverImage: receiverImage,
        ),
      ),
    );
    if (!mounted) return;
    _unseenSig.remove(chatId);
    _syncUnseen();
  }

  Widget _buildEmptyState(_RL rl) {
    return Center(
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
                        width: rl.emptyIconSize + 66,
                        height: rl.emptyIconSize + 66,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: const Color(0xFF4A148C).withOpacity(0.06),
                        ),
                      ),
                      Container(
                        width: rl.emptyIconSize + 46,
                        height: rl.emptyIconSize + 46,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: const Color(0xFF4A148C).withOpacity(0.10),
                        ),
                      ),
                      Container(
                        width: rl.emptyIconSize + 30,
                        height: rl.emptyIconSize + 30,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: const Color(0xFF4A148C).withOpacity(0.14),
                        ),
                        child: Icon(
                          Icons.chat_bubble_outline_rounded,
                          size: rl.emptyIconSize * 0.6,
                          color: const Color(0xFF4A148C),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 24),
                  Text(
                    'No chats yet',
                    style: TextStyle(
                      color: Colors.black,
                      fontSize: rl.emptyFontSize,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Start a conversation to see it here',
                    style: TextStyle(
                      color: Colors.grey[600],
                      fontSize: (rl.emptyFontSize ?? 14) * 0.78,
                    ),
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            );
  }

  // ── Build ──────────────────────────────────────────────────────────────────
  @override
  Widget build(BuildContext context) {
    final rl = _RL(MediaQuery.of(context).size.width);

    return Scaffold(
      backgroundColor: const Color(0xFFFFFFFF),
      appBar: AppBar(
        scrolledUnderElevation: 0,
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.white,
        elevation: 0,
        centerTitle: true,
        title: const Text(
          'Chats',
          style: TextStyle(
              color: Colors.black,
              fontSize: 18,
              fontWeight: FontWeight.w600),
        ),
        bottom: const PreferredSize(
          preferredSize: Size.fromHeight(1),
          child: Divider(height: 1, thickness: 1, color: Color(0xFFF0ECFF)),
        ),
      ),
      body: ListenableBuilder(
        listenable: _feed,
        builder: (context, _) {
          // First load failed and nothing to show → error + retry.
          if (_feed.error != null && _feed.items.isEmpty) {
            return Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.error_outline, size: 48, color: Colors.grey[400]),
                  const SizedBox(height: 12),
                  Text("Couldn't load your chats",
                      style: TextStyle(color: Colors.grey[600])),
                  TextButton(onPressed: _feed.retry, child: const Text('Retry')),
                ],
              ),
            );
          }

          if (_feed.isInitialLoading) {
            return const Center(child: CustomLoader());
          }

          final chats = _feed.items;

          if (chats.isEmpty) {
            return _buildEmptyState(rl);
          }

          final showFooter = _feed.isLoadingMore || _feed.loadMoreError != null;

          return RefreshIndicator(
            onRefresh: _handleRefresh,
            color: const Color(0xFF4A148C),
            child: ListView.builder(
              controller: _scroll,
              physics: const AlwaysScrollableScrollPhysics(),
              padding: rl.listPadding,
              itemCount: chats.length + (showFooter ? 1 : 0),
              itemBuilder: (context, index) {
                if (index >= chats.length) {
                  // Footer: spinner while an older page loads, retry if it failed.
                  if (_feed.loadMoreError != null) {
                    return Center(
                      child: TextButton(
                        onPressed: _feed.loadMore,
                        child: const Text("Couldn't load more · Retry"),
                      ),
                    );
                  }
                  return const Padding(
                    padding: EdgeInsets.symmetric(vertical: 16),
                    child: Center(
                      child: SizedBox(
                        width: 22,
                        height: 22,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    ),
                  );
                }

                final chat = chats[index];
                final chatData = chat.data();

                // FIX 3: guard against malformed participants list
                final receiverId = _receiverIdOf(chatData);
                if (receiverId == null) return const SizedBox.shrink();

                // Partner profile not loaded yet → hold the row (same as the
                // old "no user snapshot yet" behaviour); a missing or banned
                // profile hides the row (FIX 6, unchanged).
                final partner = _partners[receiverId];
                if (partner == null) return const SizedBox.shrink();
                if (!partner.exists || partner.banned) {
                  return const SizedBox.shrink();
                }

                final lastMessage = (chatData['lastMessage'] ?? '') as String;
                final lastTs = chatData['timestamp'] as Timestamp?;
                final lastSenderId = (chatData['lastSenderId'] ?? '') as String;
                final lastStatus = (chatData['lastStatus'] ?? 'sent') as String;
                final isMine = lastSenderId == _currentUserId;
                final intentRaw = chatData['intent'];
                final intent = intentRaw is Map
                    ? Map<String, dynamic>.from(intentRaw)
                    : null;

                final unseen = _unseen[chat.id] ?? 0;

                return _ChatTile(
                  key: ValueKey(chat.id),
                  rl: rl,
                  chatId: chat.id,
                  receiverId: receiverId,
                  receiverName: partner.name,
                  profileImage: partner.profileImage,
                  online: partner.online,
                  lastMessage: lastMessage,
                  lastTimestamp: lastTs,
                  isMine: isMine,
                  lastStatus: lastStatus,
                  hasUnread: unseen > 0,
                  unseenCount: unseen,
                  badge: _intentBadge(intent, rl),
                  tick: _buildTick(lastStatus, rl.tickSize),
                  formattedTime: _formatTime(lastTs),
                  onOpen: () => _openChat(
                    chatId: chat.id,
                    receiverId: receiverId,
                    receiverName: partner.name,
                    receiverImage: partner.profileImage,
                  ),
                );
              },
            ),
          );
        },
      ),
    );
  }
}

// ─── Cached chat-partner profile ──────────────────────────────────────────────
class _Partner {
  final bool exists;
  final String name;
  final String profileImage;
  final bool online;
  final bool banned;
  final DateTime fetchedAt;

  _Partner({
    required this.exists,
    required this.name,
    required this.profileImage,
    required this.online,
    required this.banned,
    DateTime? fetchedAt,
  }) : fetchedAt = fetchedAt ?? DateTime.now();

  factory _Partner.fromData(Map<String, dynamic> d) => _Partner(
        exists: true,
        name: (d['name'] ?? 'Unknown') as String,
        profileImage: (d['profileImage'] ?? '') as String,
        online: (d['online'] ?? false) as bool,
        banned: (d['banned'] ?? false) as bool,
      );

  /// Profile fetch failed (offline / transient error): show the chat with a
  /// neutral label rather than hiding it. Dated at the epoch so it counts as
  /// stale and is retried on the very next list change or refresh.
  factory _Partner.unavailable() => _Partner(
        exists: true,
        name: 'Chat',
        profileImage: '',
        online: false,
        banned: false,
        fetchedAt: DateTime.fromMillisecondsSinceEpoch(0),
      );

  factory _Partner.missing() => _Partner(
        exists: false,
        name: '',
        profileImage: '',
        online: false,
        banned: false,
      );
}

// ─── Chat Tile (extracted widget = avoids anonymous closure rebuilds) ─────────
// Extracting to a const-capable widget means Flutter can skip rebuilding tiles
// whose data hasn't changed.
class _ChatTile extends StatelessWidget {
  final _RL     rl;
  final String  chatId;
  final String  receiverId;
  final String  receiverName;
  final String  profileImage;
  final bool    online;
  final String  lastMessage;
  final Timestamp? lastTimestamp;
  final bool    isMine;
  final String  lastStatus;
  final bool    hasUnread;
  final int     unseenCount;
  final Widget? badge;
  final Widget  tick;
  final String  formattedTime;
  final VoidCallback onOpen;

  const _ChatTile({
    super.key,
    required this.rl,
    required this.chatId,
    required this.receiverId,
    required this.receiverName,
    required this.profileImage,
    required this.online,
    required this.lastMessage,
    required this.lastTimestamp,
    required this.isMine,
    required this.lastStatus,
    required this.hasUnread,
    required this.unseenCount,
    required this.badge,
    required this.tick,
    required this.formattedTime,
    required this.onOpen,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onOpen,
      child: Container(
        margin: EdgeInsets.only(bottom: rl.cardMarginBottom),
        padding: rl.cardPadding,
        decoration: BoxDecoration(
          color: hasUnread
              ? const Color(0xFFFAF5FF)   // subtle tint when unread
              : Colors.white,
          borderRadius: BorderRadius.circular(rl.cardRadius),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withOpacity(0.04),
              blurRadius: 6,
              offset: const Offset(0, 2),
            ),
          ],
          // FIX UI: left accent bar for unread chats
          border: hasUnread
              ? const Border(
              left: BorderSide(color: Color(0xFF7B1FA2), width: 3))
              : null,
        ),
        child: Row(
          children: [
            // ── Avatar ────────────────────────────────────────────────────
            Stack(
              children: [
                Container(
                  width:  rl.avatarSize,
                  height: rl.avatarSize,
                  decoration: BoxDecoration(
                    color: const Color(0xFFEDE7F6),
                    borderRadius: BorderRadius.circular(rl.avatarRadius),
                  ),
                  clipBehavior: Clip.hardEdge,
                  // FIX 4: errorBuilder so malformed URLs don't throw
                  child: profileImage.isNotEmpty
                      ? Image.network(
                    profileImage,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => _AvatarFallback(
                        name: receiverName, fontSize: rl.avatarFontSize),
                  )
                      : _AvatarFallback(
                      name: receiverName, fontSize: rl.avatarFontSize),
                ),
                if (online)
                  Positioned(
                    right:  1,
                    bottom: 1,
                    child: Container(
                      width:  rl.onlineDotSize,
                      height: rl.onlineDotSize,
                      decoration: BoxDecoration(
                        color: const Color(0xFF4CAF50),
                        shape: BoxShape.circle,
                        border: Border.all(color: Colors.white, width: 1.5),
                      ),
                    ),
                  ),
              ],
            ),

            SizedBox(width: rl.avatarGap),

            // ── Content ───────────────────────────────────────────────────
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  // Name + timestamp
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          receiverName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize:   rl.nameFontSize,
                            fontWeight: hasUnread
                                ? FontWeight.w700
                                : FontWeight.w600,
                            color: Colors.black87,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        formattedTime,
                        style: TextStyle(
                          fontSize: rl.timeFontSize,
                          color: hasUnread
                              ? const Color(0xFF7B1FA2)
                              : Colors.grey[400],
                          fontWeight: hasUnread
                              ? FontWeight.w600
                              : FontWeight.normal,
                        ),
                      ),
                    ],
                  ),

                  // Intent badge (only if present) — minimal vertical gap
                  if (badge != null) ...[
                    const SizedBox(height: 3),
                    badge!,
                  ],

                  const SizedBox(height: 3),

                  // Tick + preview + unread badge
                  Row(
                    children: [
                      if (isMine) ...[
                        tick,
                        const SizedBox(width: 3),
                      ],
                      Expanded(
                        child: Text(
                          lastMessage,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: rl.previewFontSize,
                            color: hasUnread
                                ? Colors.black54
                                : Colors.grey[400],
                            fontWeight: hasUnread
                                ? FontWeight.w500
                                : FontWeight.normal,
                          ),
                        ),
                      ),
                      if (hasUnread) ...[
                        const SizedBox(width: 6),
                        _UnreadBadge(count: unseenCount, rl: rl),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ─── Avatar fallback ──────────────────────────────────────────────────────────
class _AvatarFallback extends StatelessWidget {
  final String name;
  final double fontSize;
  const _AvatarFallback({required this.name, required this.fontSize});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Text(
        name.isNotEmpty ? name[0].toUpperCase() : '?',
        style: TextStyle(
            fontSize:   fontSize,
            fontWeight: FontWeight.bold,
            color:      const Color(0xFF7B1FA2)),
      ),
    );
  }
}

// ─── Unread badge ─────────────────────────────────────────────────────────────
class _UnreadBadge extends StatelessWidget {
  final int  count;
  final _RL  rl;
  const _UnreadBadge({required this.count, required this.rl});

  @override
  Widget build(BuildContext context) {
    return Container(
      constraints: BoxConstraints(
          minWidth: rl.badgeMinSize, minHeight: rl.badgeMinSize),
      padding:
      const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: const BoxDecoration(
        color: Color(0xFF7B1FA2),
        borderRadius: BorderRadius.all(Radius.circular(10)),
      ),
      child: Text(
        count > 99 ? '99+' : count.toString(),
        textAlign: TextAlign.center,
        style: TextStyle(
            color:      Colors.white,
            fontSize:   rl.badgeFontSize,
            fontWeight: FontWeight.w700),
      ),
    );
  }
}