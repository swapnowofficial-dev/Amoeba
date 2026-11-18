import 'dart:async';
import 'dart:io';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:amoeba/chats/chatservice.dart';
import 'package:amoeba/chats/extra_offer.dart'; // NEW: ExtraOfferBox / readExtraOffer
import 'package:amoeba/chats/image_viewer.dart';
import 'package:amoeba/chats/video_player.dart';
import 'package:amoeba/chats/encryption_service.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:record/record.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:path_provider/path_provider.dart';
import 'package:intl/intl.dart';
import 'package:amoeba/chats/location_picker.dart';
import 'package:amoeba/chats/notification_service.dart';
import 'package:amoeba/pages/customer_products_page.dart';
import 'package:geocoding/geocoding.dart';
import 'package:dio/dio.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:gal/gal.dart';

class ChatScreen extends StatefulWidget {
  final String chatId;
  final String receiverId;
  final String receiverName;
  final String receiverImage;

  const ChatScreen({
    super.key,
    required this.chatId,
    required this.receiverId,
    required this.receiverName,
    required this.receiverImage,
  });

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> with WidgetsBindingObserver {
  final ChatService _chatService = ChatService();
  final EncryptionService _enc = EncryptionService();
  final TextEditingController _messageController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  final picker = ImagePicker();
  final Set<String> _selectedMessageIds = {};
  final AudioRecorder _audioRecorder = AudioRecorder();
  final AudioPlayer _audioPlayer = AudioPlayer();

  // Replaces the old single `_uploadProgress` double (which drove one
  // app-wide bottom progress bar) with a list of in-flight local sends —
  // each picked photo/video/voice-note gets its own entry so it can render
  // immediately from the local file with its own progress ring, WhatsApp-
  // style, instead of everyone waiting on one shared bar at the bottom.
  final List<_PendingUpload> _pendingUploads = [];
  final Map<String, String> _geocodeCache = {};
  final Map<String, double?> _downloadProgress = {};
  final Set<String> _downloadLock = {}; // prevents duplicate downloads of same file
  final List<Future<void> Function()> _pendingDownloads = []; // queued when at capacity
  int _activeDownloads = 0;
  static const int _maxConcurrentDownloads = 3;

  bool _isRecording = false;
  bool _isTyping = false;
  Duration _recordDuration = Duration.zero;
  Timer? _recordTimer;
  String? _currentlyPlayingUrl;
  // FIX (voice messages): tracks the URL currently being connected to, so
  // the play button can show a spinner instead of sitting on the old
  // play-arrow icon (looking "stuck"/unresponsive) during the network
  // handshake before playback actually starts.
  String? _connectingAudioUrl;
  bool _isPlaying = false;
  Duration _audioDuration = Duration.zero;
  Duration _audioPosition = Duration.zero;

  Map<String, dynamic>? _intent;
  bool _bannerCollapsed = false;

  // ── Live swap status (see swap_request_service.dart's acceptRequest,
  // which now stores `requestId` inside the chat's `intent` map) ──────────
  // `_intent` above is a one-time snapshot loaded in `_loadIntent()`, so
  // without this the banner kept showing "Wants to Swap" / "Offering: ..."
  // forever even after the underlying swapRequests doc resolved —
  // including the case where onSwapCompleted auto-cancels it because the
  // seller completed the swap with a DIFFERENT person on the same listing
  // first. This subscription is what lets the banner flip live once that
  // happens, instead of only the Sent/Active tabs and a push notification
  // reflecting it.
  StreamSubscription<DocumentSnapshot>? _swapRequestSub;

  // ── Streams created ONCE per screen ────────────────────────────────────────
  // These were previously built inline inside _buildMessageList() /
  // _buildPresenceText(), i.e. on EVERY rebuild of this screen (typing,
  // recording timer, keyboard, …). A new Stream object makes StreamBuilder
  // cancel its Firestore listener and open a fresh one each time. Holding
  // them in late-final fields keeps exactly one subscription per stream for
  // the lifetime of the open conversation (still fully real-time).
  late final Stream<QuerySnapshot> _messagesStream =
  _chatService.getMessages(widget.chatId);
  late final Stream<DocumentSnapshot> _receiverDocStream = FirebaseFirestore
      .instance
      .collection('users')
      .doc(widget.receiverId)
      .snapshots();
  late final Stream<DocumentSnapshot> _chatDocStream = FirebaseFirestore
      .instance
      .collection('chats')
      .doc(widget.chatId)
      .snapshots();
  String? _liveSwapStatus; // pending | accepted | completed | cancelled | declined
  String? _liveCancelReason; // 'item_unavailable' when auto-cancelled, else null

  final Set<String> _alreadySaved = {};

  // ── Encryption readiness ────────────────────────────────────────────────
  // EncryptionService.ensureReady() reads the cached key (or, the very first
  // time on a device, fetches it from a Cloud Function), so on a cold start it
  // may not be ready the instant this screen opens. The message list is held
  // back until it is (see _buildMessageList) and send/decrypt are gated on
  // these flags instead of letting encrypt()/decrypt() throw mid-gesture.
  bool _encReady = false;
  // FIX ("Decrypting…" flash): set when every automatic attempt to get the
  // key has failed (e.g. offline on a fresh install) so the message area can
  // show a real Retry instead of sitting on a placeholder forever.
  bool _encFailed = false;
  // Stops resume/retry taps from starting a second init loop while one runs.
  bool _encInitInFlight = false;

  // Tracks the last snapshot length for which we called markMessagesAsSeen.
  // Prevents calling it on every single stream rebuild (would be hundreds of
  // Firestore writes per second while the chat is open).
  int _lastSeenSnapshotLength = -1;

  // ── Design tokens ─────────────────────────────────────────────────────────
  static const Color _purple = Color(0xFF7B1FA2);
  static const Color _lightPurple = Color(0xFFEDE7F6);
  static const Color _teal = Color(0xFF4A148C);

  // ── Responsive helpers ────────────────────────────────────────────────────
  double get _sw => MediaQuery.of(context).size.width;
  bool get _isSmall => _sw < 360;
  bool get _isTablet => _sw >= 600;

  double get _bubbleMax => _isTablet ? _sw * 0.55 : _isSmall ? _sw * 0.82 : _sw * 0.72;
  double get _mediaW => _isTablet ? 280.0 : _isSmall ? _sw * 0.62 : _sw * 0.58;
  double get _mediaH => _isTablet ? 260.0 : _sw * 0.52;

  // ── Lifecycle ─────────────────────────────────────────────────────────────
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _chatService.setUserPresence(FirebaseAuth.instance.currentUser!.uid, online: true);
    _chatService.markMessagesAsSeen(widget.chatId);
    NotificationService().setActiveChatId(widget.chatId);
    NotificationService().cancelChatNotifications(widget.chatId);
    _messageController.addListener(_onTypingChanged);
    _loadIntent();
    _loadSavedUrls();
    // FIX ("Decrypting…" flash): EncryptionService is a singleton that keeps
    // its key in memory, so after the first load it's ALREADY ready the
    // moment any later chat opens. This screen used to start from
    // `_encReady = false` regardless and only flip to true a frame or more
    // later (after an async no-op), which is exactly when the first batch of
    // messages painted as "🔒 Decrypting…". Read the real status up front.
    _encReady = _enc.isReady;
    _initEncryption();

    _audioPlayer.setPlayerMode(PlayerMode.mediaPlayer); // ← add here

    _audioPlayer.onPlayerStateChanged.listen((state) {
      if (mounted) setState(() => _isPlaying = state == PlayerState.playing);
    });
    _audioPlayer.onDurationChanged.listen((d) {
      if (mounted) setState(() => _audioDuration = d);
    });
    _audioPlayer.onPositionChanged.listen((p) {
      if (mounted) setState(() => _audioPosition = p);
    });
    _audioPlayer.onPlayerComplete.listen((_) {
      if (mounted) setState(() {
        _isPlaying = false;
        _currentlyPlayingUrl = null;
        _audioPosition = Duration.zero;
      });
    });
  }

  Future<void> _initEncryption() async {
    if (_enc.isReady) {
      if (mounted && (!_encReady || _encFailed)) {
        setState(() {
          _encReady = true;
          _encFailed = false;
        });
      }
      return;
    }
    if (_encInitInFlight) return;
    _encInitInFlight = true;

    // FIX: the old snackbar promised "Will retry automatically" but nothing
    // ever did (only an app-resume did). Now it really retries — twice more,
    // with a short pause — before giving up and showing the Retry button.
    const retryDelays = [Duration(seconds: 2), Duration(seconds: 4)];
    try {
      for (var attempt = 0;; attempt++) {
        try {
          await _enc.ensureReady();
          if (mounted) {
            setState(() {
              _encReady = true;
              _encFailed = false;
            });
          }
          return;
        } catch (e, st) {
          debugPrint('EncryptionService init failed (attempt ${attempt + 1}): $e');
          debugPrintStack(stackTrace: st);
          if (!mounted) return;
          if (attempt >= retryDelays.length) {
            setState(() => _encFailed = true);
            return;
          }
          await Future.delayed(retryDelays[attempt]);
          if (!mounted) return;
        }
      }
    } finally {
      _encInitInFlight = false;
    }
  }

  // Shown in place of the message list when the chat key couldn't be loaded.
  Widget _buildEncryptionRetry() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: _purple.withOpacity(0.08),
                shape: BoxShape.circle,
              ),
              child: Icon(Icons.lock_outline_rounded,
                  size: 30, color: _purple.withOpacity(0.8)),
            ),
            const SizedBox(height: 14),
            Text("Couldn't load your secure chat",
                textAlign: TextAlign.center,
                style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: Colors.grey[700])),
            const SizedBox(height: 4),
            Text('Check your connection and try again.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12.5, color: Colors.grey[500])),
            const SizedBox(height: 16),
            ElevatedButton.icon(
              onPressed: () {
                setState(() => _encFailed = false);
                _initEncryption();
              },
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('Retry',
                  style: TextStyle(fontWeight: FontWeight.w700)),
              style: ElevatedButton.styleFrom(
                backgroundColor: _purple,
                foregroundColor: Colors.white,
                elevation: 0,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) return;
    if (state == AppLifecycleState.paused || state == AppLifecycleState.detached) {
      _chatService.setUserPresence(uid, online: false);
    } else if (state == AppLifecycleState.resumed) {
      _chatService.setUserPresence(uid, online: true);
      _chatService.markMessagesAsSeen(widget.chatId);
      // In case the first attempt failed (e.g. no network at cold start),
      // retry silently whenever the app comes back to foreground.
      if (!_encReady) _initEncryption();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _messageController.removeListener(_onTypingChanged);
    _messageController.dispose();
    _scrollController.dispose();
    _recordTimer?.cancel();
    _swapRequestSub?.cancel();
    _audioRecorder.dispose();
    _audioPlayer.dispose();
    _chatService.setTyping(widget.chatId, FirebaseAuth.instance.currentUser!.uid, false);
    _chatService.setUserPresence(FirebaseAuth.instance.currentUser!.uid, online: false);
    NotificationService().setActiveChatId(null);
    super.dispose();
  }

  // ── Snack helpers ─────────────────────────────────────────────────────────
  void _snack(String msg, {bool error = false, bool success = false}) {
    if (!mounted) return;
    final color = error
        ? const Color(0xFFB00020)
        : success
        ? const Color(0xFF1B8A4C)
        : Colors.black87;
    final icon = error
        ? Icons.error_outline
        : success
        ? Icons.check_circle_outline
        : Icons.info_outline;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Row(children: [
          Icon(icon, color: Colors.white, size: 18),
          const SizedBox(width: 10),
          Expanded(child: Text(msg, style: const TextStyle(color: Colors.white, fontSize: 13))),
        ]),
        backgroundColor: color,
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        margin: EdgeInsets.symmetric(
            horizontal: _isTablet ? _sw * 0.15 : 16, vertical: 12),
        duration: Duration(seconds: error ? 3 : 2),
      ));
  }

  // ── Typing ────────────────────────────────────────────────────────────────
  void _onTypingChanged() {
    final nowTyping = _messageController.text.isNotEmpty;
    if (nowTyping != _isTyping) {
      _isTyping = nowTyping;
      _chatService.setTyping(
          widget.chatId, FirebaseAuth.instance.currentUser!.uid, _isTyping);
    }
  }

  // ── Data loaders ──────────────────────────────────────────────────────────
  Future<void> _loadSavedUrls() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getStringList('saved_media_${widget.chatId}') ?? [];
    if (mounted) {
      setState(() {
        for (final url in saved) {
          _alreadySaved.add(url);
          _downloadProgress[url] = -1;
        }
      });
    }
  }

  Future<void> _markUrlAsSaved(String url) async {
    _alreadySaved.add(url);
    final prefs = await SharedPreferences.getInstance();
    final key = 'saved_media_${widget.chatId}';
    final existing = prefs.getStringList(key) ?? [];
    if (!existing.contains(url)) {
      existing.add(url);
      await prefs.setStringList(key, existing);
    }
  }

  Future<void> _loadIntent() async {
    try {
      final doc = await FirebaseFirestore.instance
          .collection('chats')
          .doc(widget.chatId)
          .get();
      if (!mounted) return;
      if (!doc.exists) return;
      var intent = (doc.data() as Map<String, dynamic>)['intent'] as Map<String, dynamic>?;
      if (intent == null) return;

      // Chats accepted before `fromUserId`/`toUserId` (and, later,
      // `requestId`) were added to `intent` (see swap_request_service.dart's
      // acceptRequest) still show the same un-personalized "wants X /
      // offering Y" text to both participants, and can't get live status
      // updates without a requestId to subscribe to. This fix only applies
      // going forward for new writes. Self-heal those older chats the first
      // time either person opens them: look up the matching ACCEPTED
      // swapRequests doc (the only case where a live subscription still
      // matters — anything already completed/cancelled by now doesn't need
      // one) and patch whichever of these fields are missing onto the chat,
      // so this only ever has to run once per chat, from either side.
      if (intent['type'] == 'swap' &&
          (intent['fromUserId'] == null || intent['requestId'] == null)) {
        final myUid = FirebaseAuth.instance.currentUser?.uid;
        if (myUid != null) {
          final reqSnap = await FirebaseFirestore.instance
              .collection('swapRequests')
              .where('chatId', isEqualTo: widget.chatId)
              .where('participants', arrayContains: myUid)
              .where('status', isEqualTo: 'accepted')
              .limit(1)
              .get();
          if (reqSnap.docs.isNotEmpty) {
            final reqDoc = reqSnap.docs.first;
            final reqData = reqDoc.data();
            final fromUserId = reqData['fromUserId'] as String?;
            final toUserId = reqData['toUserId'] as String?;
            if (fromUserId != null && toUserId != null) {
              intent = {
                ...intent,
                'fromUserId': fromUserId,
                'toUserId': toUserId,
                'requestId': reqDoc.id,
              };
              // Best-effort — don't block showing the banner on this write,
              // and don't fail the load if it can't write for some reason.
              unawaited(FirebaseFirestore.instance
                  .collection('chats')
                  .doc(widget.chatId)
                  .set({
                'intent': {
                  'fromUserId': fromUserId,
                  'toUserId': toUserId,
                  'requestId': reqDoc.id,
                }
              }, SetOptions(merge: true))
                  .catchError((_) {}));
            }
          }
        }
      }

      if (mounted) setState(() => _intent = intent);

      final requestId = intent['requestId'] as String?;
      // NEW: buy requests live in the same swapRequests collection and go
      // through the same accepted → completed/cancelled lifecycle, so they
      // get the same live status updates as swaps.
      if ((intent['type'] == 'swap' || intent['type'] == 'buy') &&
          requestId != null) {
        _subscribeToSwapRequest(requestId);
      }
    } on FirebaseException catch (_) {
      // chat deleted or no longer accessible — nothing to show
    }
  }

  // FIX(live-swap-status-in-chat): keeps `_liveSwapStatus`/
  // `_liveCancelReason` in sync with the swapRequests doc behind this
  // chat's swap intent, so `_buildIntentBanner()` can immediately reflect
  // a completion or (auto-)cancellation instead of the stale one-time
  // snapshot `_intent` was loaded from.
  void _subscribeToSwapRequest(String requestId) {
    _swapRequestSub?.cancel();
    _swapRequestSub = FirebaseFirestore.instance
        .collection('swapRequests')
        .doc(requestId)
        .snapshots()
        .listen((doc) {
      if (!mounted || !doc.exists) return;
      final data = doc.data() as Map<String, dynamic>;
      setState(() {
        _liveSwapStatus = data['status'] as String?;
        _liveCancelReason = data['cancelReason'] as String?;
      });
    });
  }

  // ── Send actions ──────────────────────────────────────────────────────────
  Future<void> _sendText() async {
    final text = _messageController.text.trim();
    if (text.isEmpty) return;

    if (!_encReady) {
      try {
        await _enc.ensureReady();
        if (mounted) {
          setState(() {
            _encReady = true;
            _encFailed = false;
          });
        }
      } catch (e) {
        debugPrint('EncryptionService retry failed: $e'); // TEMP DEBUG
        _snack('Secure chat isn\'t ready yet — please try again in a moment.', error: true);
        return;
      }
    }

    final encrypted = _enc.encrypt(text);
    _messageController.clear();
    await _chatService.sendMessage(
      chatId: widget.chatId,
      receiverId: widget.receiverId,
      type: 'text',
      text: encrypted,
      encrypted: true,
      plainTextPreview: text,
    );
  }

  Future<void> _pickMedia({required bool fromCamera}) async {
    try {
      final picked = await picker.pickImage(
        source: fromCamera ? ImageSource.camera : ImageSource.gallery,
        imageQuality: 80,
      );
      if (picked == null) return;
      // FIX (thin progress bar): previously this awaited the FULL upload
      // before the image appeared anywhere, driving one shared bar at the
      // bottom of the screen in the meantime. Now the picked file shows up
      // instantly as its own bubble (see _buildPendingBubble) and uploads
      // in the background — same feel as WhatsApp/Telegram.
      _startUpload(file: File(picked.path), type: 'image');
    } catch (_) {
      _snack('Error picking image', error: true);
    }
  }

  Future<void> _pickVideo({bool fromCamera = false}) async {
    try {
      final picked = await picker.pickVideo(
        source: fromCamera ? ImageSource.camera : ImageSource.gallery,
        maxDuration: const Duration(minutes: 5),
      );
      if (picked == null) return;
      _startUpload(file: File(picked.path), type: 'video');
    } catch (_) {
      _snack('Error picking video', error: true);
    }
  }

  // ── Optimistic upload pipeline ───────────────────────────────────────────
  // Queues a local file for instant display + background upload. This is
  // shared by images, videos, and voice notes — anything that needs
  // Storage upload before it can be written to Firestore.
  void _startUpload({required File file, required String type, Map<String, dynamic>? extra}) {
    final pending = _PendingUpload(
      id: '${DateTime.now().millisecondsSinceEpoch}_${_pendingUploads.length}',
      file: file,
      type: type,
      extra: extra,
    );
    setState(() => _pendingUploads.add(pending));
    _runUpload(pending);
  }

  Future<void> _runUpload(_PendingUpload pending) async {
    try {
      final folder = switch (pending.type) {
        'image' => 'chat_media',
        'video' => 'chat_videos',
        _ => 'chat_audio',
      };
      final ext = pending.type == 'audio' ? 'm4a' : pending.file.path.split('.').last;
      final path = '$folder/${widget.chatId}/${DateTime.now().millisecondsSinceEpoch}.$ext';

      final url = await _chatService.uploadFile(
        file: pending.file,
        path: path,
        onProgress: (p) {
          if (mounted) setState(() => pending.progress = p);
        },
      );

      await _chatService.sendMessage(
        chatId: widget.chatId,
        receiverId: widget.receiverId,
        type: pending.type,
        fileUrl: url,
        extra: pending.extra,
      );

      if (mounted) setState(() => _pendingUploads.remove(pending));
    } catch (_) {
      // Leave the bubble in place, but flip it into a failed/retry state
      // rather than silently discarding a photo/video/voice note the
      // person clearly intended to send.
      if (mounted) setState(() => pending.failed = true);
      _snack('Upload failed — tap to retry', error: true);
    }
  }

  void _retryPendingUpload(_PendingUpload pending) {
    setState(() {
      pending.failed = false;
      pending.progress = 0.0;
    });
    _runUpload(pending);
  }

  Future<void> _sendLocation() async {
    final result = await Navigator.push<Map<String, dynamic>>(
      context,
      MaterialPageRoute(builder: (_) => const LocationPickerScreen()),
    );
    if (result == null) return;
    await _chatService.sendMessage(
      chatId: widget.chatId,
      receiverId: widget.receiverId,
      type: 'location',
      text: 'Shared a location',
      extra: {'lat': result['lat'], 'lng': result['lng'], 'address': result['address'] ?? ''},
    );
  }

  // ── Recording ─────────────────────────────────────────────────────────────
  // CHANGED: voice notes are now started with a normal TAP (not a
  // long-press) on the mic button — see the send/mic button in
  // _buildInputBar(). The recording bar (cancel / waveform / send) is
  // unchanged, so once recording starts the person taps the red trash icon
  // to cancel or the send button to finish, same as before.
  Future<void> _startRecording() async {
    if (!await _audioRecorder.hasPermission()) {
      _snack('Microphone permission denied', error: true);
      return;
    }
    final dir = await getTemporaryDirectory();
    final path = '${dir.path}/voice_${DateTime.now().millisecondsSinceEpoch}.m4a';
    await _audioRecorder.start(
        RecordConfig(encoder: AudioEncoder.aacLc, bitRate: 128000), path: path);
    setState(() { _isRecording = true; _recordDuration = Duration.zero; });
    _recordTimer = Timer.periodic(
        const Duration(seconds: 1), (_) => setState(() => _recordDuration += const Duration(seconds: 1)));
  }

  Future<void> _stopAndSendRecording() async {
    _recordTimer?.cancel();
    final path = await _audioRecorder.stop();
    final recordedDuration = _recordDuration; // capture before it resets
    setState(() { _isRecording = false; _recordDuration = Duration.zero; });
    if (path == null) return;

    // FIX (voice messages): a tap-and-immediate-release used to still
    // start/stop the recorder and upload/send whatever the ~0ms file
    // contained — an unplayable, near-silent clip with a 0:00 duration
    // that just looked "broken" in the thread. Bail out and clean up the
    // temp file instead of sending something unusable.
    if (recordedDuration.inMilliseconds < 500) {
      _snack('Recording too short', error: true);
      final tmp = File(path);
      if (await tmp.exists()) await tmp.delete();
      return;
    }

    // Same optimistic pipeline as images/videos — the voice note shows up
    // immediately as a "Sending…" bubble instead of behind the shared
    // bottom progress bar.
    _startUpload(
      file: File(path),
      type: 'audio',
      extra: {'durationMs': recordedDuration.inMilliseconds},
    );
  }

  Future<void> _cancelRecording() async {
    _recordTimer?.cancel();
    await _audioRecorder.stop();
    setState(() { _isRecording = false; _recordDuration = Duration.zero; });
  }

  Future<void> _toggleAudio(String url) async {
    if (_currentlyPlayingUrl == url) {
      if (_isPlaying) {
        await _audioPlayer.pause();
      } else {
        await _audioPlayer.resume(); // resume, don't replay from start
      }
      return;
    }

    // FIX (voice messages, bug 1): `_currentlyPlayingUrl = url;` used to be
    // set OUTSIDE of setState, right below a setState() call for the other
    // two fields. That meant tapping a second voice note while a first was
    // playing didn't repaint this bubble as "now loading/playing" until
    // some unrelated stream event happened to trigger a rebuild — it could
    // look like the tap did nothing.
    setState(() {
      _audioPosition = Duration.zero;
      _audioDuration = Duration.zero;
      _currentlyPlayingUrl = url;
      _connectingAudioUrl = url;
    });

    // FIX (voice messages, bug 2): a failed/slow network fetch of the audio
    // file used to throw here with nothing catching it — the play button
    // would just sit there looking unresponsive with no error shown.
    try {
      await _audioPlayer.play(UrlSource(url));
    } catch (e) {
      debugPrint('Voice message playback failed: $e'); // TEMP DEBUG
      if (mounted) {
        setState(() {
          if (_currentlyPlayingUrl == url) _currentlyPlayingUrl = null;
        });
        _snack('Could not play voice message — check your connection', error: true);
      }
    } finally {
      if (mounted) setState(() => _connectingAudioUrl = null);
    }
  }

  // ── Delete ────────────────────────────────────────────────────────────────
  Future<void> _deleteSelected() async {
    if (_selectedMessageIds.isEmpty) return;
    await _chatService.deleteMessages(widget.chatId, _selectedMessageIds.toList());
    setState(() => _selectedMessageIds.clear());
  }

  Future<void> _deleteChat() async {
    const primaryPurple = Color(0xFF26004D);
    const dangerRed = Color(0xFFE53935);

    final confirm = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
        child: Container(
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(20),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withOpacity(0.12),
                blurRadius: 24,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          padding: const EdgeInsets.fromLTRB(20, 24, 20, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: dangerRed.withOpacity(0.1),
                  shape: BoxShape.circle,
                ),
                child: const Icon(Icons.delete_outline_rounded, color: dangerRed, size: 26),
              ),
              const SizedBox(height: 14),
              const Text(
                'Delete Chat',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: primaryPurple),
              ),
              const SizedBox(height: 8),
              const Text(
                'This will permanently delete this chat and all its messages. This action cannot be undone.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13.5, color: Colors.black54, height: 1.4),
              ),
              const SizedBox(height: 20),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => Navigator.pop(dialogContext, false),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.black54,
                        side: BorderSide(color: Colors.grey.shade300),
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      ),
                      child: const Text('Cancel', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5)),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: ElevatedButton(
                      onPressed: () => Navigator.pop(dialogContext, true),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: dangerRed,
                        foregroundColor: Colors.white,
                        elevation: 0,
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      ),
                      child: const Text('Delete', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5)),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );

    if (confirm == true) {
      if (mounted) Navigator.pop(context); // leave first, tears down listeners
      await _chatService.deleteChat(widget.chatId);
    }
  }

  // ── Report ────────────────────────────────────────────────────────────────
  Future<void> _showReportDialog() async {
    final reasonCtrl = TextEditingController();
    final selectedReason = ValueNotifier<String?>(null);

    const primaryPurple = Color(0xFF26004D);
    const dangerRed = Color(0xFFE53935);
    final quickReasons = ['Spam', 'Harassment', 'Scam', 'Fake profile', 'Inappropriate'];

    void safeDispose() {
      // Wait for the dialog's close transition to finish before disposing,
      // otherwise widgets still animating out can touch a disposed controller.
      Future.delayed(const Duration(milliseconds: 300), () {
        reasonCtrl.dispose();
        selectedReason.dispose();
      });
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
        child: Container(
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(20),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withOpacity(0.12),
                blurRadius: 24,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: dangerRed.withOpacity(0.1),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: const Icon(Icons.flag_rounded, color: dangerRed, size: 20),
                  ),
                  const SizedBox(width: 10),
                  const Text(
                    'Report User',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: primaryPurple),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    RichText(
                      text: TextSpan(
                        style: TextStyle(fontSize: 13, color: Colors.grey[600]),
                        children: [
                          const TextSpan(text: 'Reporting '),
                          TextSpan(
                            text: widget.receiverName,
                            style: const TextStyle(fontWeight: FontWeight.w700, color: primaryPurple),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    const Text('Quick select', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Colors.black54)),
                    const SizedBox(height: 8),
                    ValueListenableBuilder<String?>(
                      valueListenable: selectedReason,
                      builder: (_, selected, __) => Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: quickReasons.map((r) {
                          final isSelected = selected == r;
                          return GestureDetector(
                            onTap: () {
                              selectedReason.value = r;
                              if (reasonCtrl.text.trim().isEmpty) {
                                reasonCtrl.text = r;
                                reasonCtrl.selection = TextSelection.collapsed(offset: reasonCtrl.text.length);
                              }
                            },
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 150),
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                              decoration: BoxDecoration(
                                color: isSelected ? primaryPurple : primaryPurple.withOpacity(0.06),
                                borderRadius: BorderRadius.circular(20),
                                border: Border.all(
                                  color: isSelected ? primaryPurple : primaryPurple.withOpacity(0.15),
                                ),
                              ),
                              child: Text(
                                r,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: isSelected ? Colors.white : primaryPurple,
                                ),
                              ),
                            ),
                          );
                        }).toList(),
                      ),
                    ),
                    const SizedBox(height: 16),
                    const Text('Details', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Colors.black54)),
                    const SizedBox(height: 8),
                    TextField(
                      controller: reasonCtrl,
                      maxLines: 4,
                      maxLength: 500,
                      style: const TextStyle(fontSize: 13.5),
                      decoration: InputDecoration(
                        hintText: 'Describe the issue in more detail…',
                        hintStyle: TextStyle(fontSize: 13, color: Colors.grey[400]),
                        filled: true,
                        fillColor: const Color(0xFFF3F0FB),
                        counterStyle: const TextStyle(fontSize: 11, color: Colors.black38),
                        contentPadding: const EdgeInsets.all(12),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide.none,
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide.none,
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: const BorderSide(color: primaryPurple, width: 1.5),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.pop(dialogContext, false),
                    style: TextButton.styleFrom(foregroundColor: Colors.black54),
                    child: const Text('Cancel', style: TextStyle(fontWeight: FontWeight.w600)),
                  ),
                  const SizedBox(width: 8),
                  ElevatedButton(
                    onPressed: () => Navigator.pop(dialogContext, true),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: dangerRed,
                      foregroundColor: Colors.white,
                      elevation: 0,
                      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                    ),
                    child: const Text('Submit Report', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );

    if (confirmed != true || !mounted) {
      safeDispose();
      return;
    }

    if (reasonCtrl.text.trim().isEmpty) {
      _snack('Please enter a reason before submitting.', error: true);
      safeDispose();
      return;
    }

    final finalConfirm = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => Dialog(
        backgroundColor: Colors.transparent,
        child: Container(
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(20),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withOpacity(0.12),
                blurRadius: 24,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          padding: const EdgeInsets.fromLTRB(20, 24, 20, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: dangerRed.withOpacity(0.1),
                  shape: BoxShape.circle,
                ),
                child: const Icon(Icons.error_outline_rounded, color: dangerRed, size: 26),
              ),
              const SizedBox(height: 12),
              const Text(
                'Confirm Report',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: primaryPurple),
              ),
              const SizedBox(height: 8),
              RichText(
                textAlign: TextAlign.center,
                text: TextSpan(
                  style: const TextStyle(fontSize: 13.5, color: Colors.black87, height: 1.4),
                  children: [
                    const TextSpan(text: 'You are about to report '),
                    TextSpan(
                      text: widget.receiverName,
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    const TextSpan(text: '. This will be reviewed by our team. Continue?'),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  TextButton(
                    onPressed: () => Navigator.pop(dialogContext, false),
                    style: TextButton.styleFrom(foregroundColor: Colors.black54),
                    child: const Text('Go Back', style: TextStyle(fontWeight: FontWeight.w600)),
                  ),
                  const SizedBox(width: 8),
                  ElevatedButton(
                    onPressed: () => Navigator.pop(dialogContext, true),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: dangerRed,
                      foregroundColor: Colors.white,
                      elevation: 0,
                      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                    ),
                    child: const Text('Yes, Report', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );

    if (finalConfirm != true || !mounted) {
      safeDispose();
      return;
    }

    try {
      await _chatService.reportUser(
        reportedUserId: widget.receiverId,
        reportedUserName: widget.receiverName,
        chatId: widget.chatId,
        reason: reasonCtrl.text.trim(),
      );
      if (mounted) _snack('Report submitted. Our team will review it.', success: true);
    } catch (_) {
      if (mounted) _snack('Failed to submit report. Please try again.', error: true);
    } finally {
      safeDispose();
    }
  }

  // ── Download (with lock to prevent double-tap race) ───────────────────────
  Future<void> _downloadFile(String url, String type) async {
    if (_alreadySaved.contains(url)) return;
    if (_downloadLock.contains(url)) return; // already in flight or queued
    _downloadLock.add(url);

    if (_activeDownloads >= _maxConcurrentDownloads) {
      // At capacity — queue it and show a pending indicator rather than
      // stacking up unlimited simultaneous Dio downloads.
      if (mounted) setState(() => _downloadProgress[url] = 0.0);
      _pendingDownloads.add(() => _runDownload(url, type));
      return;
    }

    await _runDownload(url, type);
  }

  Future<void> _runDownload(String url, String type) async {
    _activeDownloads++;

    final hasAccess = await Gal.hasAccess(toAlbum: true);
    if (!hasAccess) {
      final granted = await Gal.requestAccess(toAlbum: true);
      if (!granted) {
        _downloadLock.remove(url);
        _activeDownloads--;
        _snack('Gallery permission denied', error: true);
        _processQueue();
        return;
      }
    }

    if (mounted) setState(() => _downloadProgress[url] = 0.0);

    try {
      final dir = await getTemporaryDirectory();
      final rawExt = url.split('?').first.split('.').last.toLowerCase();
      final ext = rawExt.length <= 4 ? rawExt : (type == 'image' ? 'jpg' : 'mp4');
      final savePath = '${dir.path}/SwapNow_${DateTime.now().millisecondsSinceEpoch}.$ext';

      await Dio().download(url, savePath, onReceiveProgress: (recv, total) {
        if (total > 0 && mounted) setState(() => _downloadProgress[url] = recv / total);
      });

      if (!mounted) return;

      bool saved = false;
      try {
        if (type == 'image') {
          await Gal.putImage(savePath, album: 'SwapNow');
          saved = true;
        } else if (type == 'video') {
          await Gal.putVideo(savePath, album: 'SwapNow');
          saved = true;
        }
      } catch (_) {}

      final tmp = File(savePath);
      if (await tmp.exists()) await tmp.delete();

      if (!mounted) return;
      if (saved) {
        await _markUrlAsSaved(url);
        setState(() => _downloadProgress[url] = -1);
        _snack('${type == 'image' ? 'Photo' : 'Video'} saved to gallery', success: true);
      } else {
        setState(() => _downloadProgress[url] = null);
        _snack('Could not save to gallery', error: true);
      }
    } catch (_) {
      if (mounted) {
        setState(() => _downloadProgress[url] = null);
        _snack('Download failed — tap to retry', error: true);
      }
    } finally {
      _downloadLock.remove(url);
      _activeDownloads--;
      _processQueue();
    }
  }

  void _processQueue() {
    while (_activeDownloads < _maxConcurrentDownloads && _pendingDownloads.isNotEmpty) {
      final next = _pendingDownloads.removeAt(0);
      next();
    }
  }


  Future<String> _reverseGeocode(double lat, double lng) async {
    final key = '${lat.toStringAsFixed(5)},${lng.toStringAsFixed(5)}';
    final cached = _geocodeCache[key];
    if (cached != null) return cached;

    try {
      final ps = await placemarkFromCoordinates(lat, lng);
      if (ps.isEmpty) return 'Tap to open map';
      final p = ps.first;
      final parts = [
        if ((p.name ?? '').isNotEmpty && p.name != p.street) p.name,
        if ((p.subLocality ?? '').isNotEmpty) p.subLocality,
        if ((p.locality ?? '').isNotEmpty) p.locality,
      ].whereType<String>().toList();
      final result = parts.isNotEmpty ? parts.join(', ') : 'Tap to open map';
      _geocodeCache[key] = result; // only cache successful lookups, so failures can retry
      return result;
    } catch (_) {
      return 'Tap to open map';
    }
  }

  // ── BUILD ─────────────────────────────────────────────────────────────────
  @override
  Widget build(BuildContext context) {
    final selectedMode = _selectedMessageIds.isNotEmpty;
    return Scaffold(
      backgroundColor: Colors.transparent,
      extendBodyBehindAppBar: false,
      appBar: _buildAppBar(selectedMode),
      body: Container(
        decoration: const BoxDecoration(
          // Beautiful purple-to-lavender gradient background
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFFF3E5F5), Color(0xFFE8EAF6), Color(0xFFFCE4EC)],
            stops: [0.0, 0.55, 1.0],
          ),
        ),
        child: Stack(
          children: [
            // Subtle decorative pattern overlay
            Positioned.fill(child: _buildBgPattern()),
            SafeArea(
              top: false,
              child: Column(
                children: [
                  if (_intent != null) _buildIntentBanner(),
                  // FIX (thin progress line): the shared bottom
                  // LinearProgressIndicator is gone — each in-flight
                  // image/video/voice note now carries its own progress
                  // ring directly on its bubble (see _pendingUploads /
                  // _buildPendingBubble), so sends feel instant instead of
                  // gated behind one bar at the bottom of the screen.
                  Expanded(child: _buildMessageList()),
                  _isRecording ? _buildRecordingBar() : _buildInputBar(),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ── Background decorative pattern ─────────────────────────────────────────
  Widget _buildBgPattern() {
    return CustomPaint(painter: _BubblePatternPainter());
  }

  // ── Intent banner ─────────────────────────────────────────────────────────
  // "Sell to Company" removed entirely — an intent is now either a swap or
  // a buy request. Anything else stored in old data just falls back to swap.
  Widget _buildIntentBanner() {
    final intentType = _intent!['type'] as String? ?? 'swap';

    // FIX(live-swap-status-in-chat): once the swapRequests doc behind this
    // swap intent has moved past pending/accepted, show a resolved-state
    // banner instead of the normal "Wants to Swap" / "Offering: ..." one —
    // covers a manual completion, a manual cancel, AND the auto-cancel
    // case from onSwapCompleted (item swapped with someone else first).
    // `_liveSwapStatus` starts null until the subscription's first
    // snapshot arrives, so this only kicks in once we actually know.
    if ((intentType == 'swap' || intentType == 'buy') &&
        _liveSwapStatus != null &&
        _liveSwapStatus != 'pending' &&
        _liveSwapStatus != 'accepted') {
      return _buildResolvedSwapBanner();
    }

    final isBuy = intentType == 'buy';
    final color = isBuy ? _purple : _teal;
    final icon = isBuy ? Icons.shopping_bag_outlined : Icons.swap_horiz_rounded;
    final label = isBuy ? 'Wants to Buy' : 'Wants to Swap';

    final rawListedProduct = _intent!['listedProduct'] as Map<String, dynamic>?;
    final rawSwapProductsList = _intent!['swapProducts'] as List?;
    final rawSwapProducts = rawSwapProductsList
        ?.map((e) => Map<String, dynamic>.from(e as Map))
        .toList() ??
        [];

    // Stored data is direction-fixed: `listedProduct` is always the item the
    // request was made FOR (belongs to whoever received the request), and
    // `swapProducts` is always what was offered in return (belongs to
    // whoever sent the request). But the banner should always show YOUR OWN
    // listed item under "Wants in exchange for" and the OTHER person's item
    // under "Offering" — so for the recipient the raw data already lines up,
    // while for the requester the two need to be swapped before display.
    final myUid = FirebaseAuth.instance.currentUser?.uid;
    final fromUserId = _intent!['fromUserId'] as String?;
    final iAmRequester = fromUserId != null && myUid == fromUserId;

    // FIX: this used to be a single product — `rawSwapProducts.first` for the
    // requester — which silently hid any further offered product from them.
    // Now a request can offer two (when "I Can Add Another Product" is used),
    // so show ALL of the viewer's own items here.
    final listedProducts = (!isBuy && iAmRequester)
        ? rawSwapProducts
        : (rawListedProduct != null
        ? [rawListedProduct]
        : <Map<String, dynamic>>[]);
    final swapProducts = (!isBuy && iAmRequester)
        ? (rawListedProduct != null ? [rawListedProduct] : <Map<String, dynamic>>[])
        : rawSwapProducts;

    return AnimatedSize(
      duration: const Duration(milliseconds: 280),
      curve: Curves.easeInOut,
      child: Container(
        color: color.withOpacity(0.06),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: EdgeInsets.symmetric(
                  horizontal: _isSmall ? 10 : 14, vertical: 8),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(6),
                    decoration: BoxDecoration(
                        color: color.withOpacity(0.12), shape: BoxShape.circle),
                    child: Icon(icon, color: color, size: 18),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: _isSmall ? 12 : 13,
                            fontWeight: FontWeight.w700,
                            color: color)),
                  ),
                  GestureDetector(
                    onTap: () => setState(() => _bannerCollapsed = !_bannerCollapsed),
                    child: AnimatedRotation(
                      turns: _bannerCollapsed ? 0.5 : 0.0,
                      duration: const Duration(milliseconds: 250),
                      child: Icon(Icons.keyboard_arrow_up, size: 20, color: Colors.grey[500]),
                    ),
                  ),
                ],
              ),
            ),
            if (!_bannerCollapsed) ...[
              for (final lp in listedProducts)
                _buildProductChip(lp, color,
                    prefix: isBuy ? 'Interested in' : 'Wants in exchange for'),
              if (!isBuy && swapProducts.isNotEmpty) ...[
                Padding(
                  padding: EdgeInsets.only(
                      left: _isSmall ? 10 : 14,
                      right: _isSmall ? 10 : 14,
                      top: 2,
                      bottom: 4),
                  child: Row(
                    children: [
                      Icon(Icons.arrow_forward, size: 13, color: Colors.grey[500]),
                      const SizedBox(width: 6),
                      Text('Offering:',
                          style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: Colors.grey[600])),
                    ],
                  ),
                ),
                SizedBox(
                  height: _isSmall ? 68 : 76,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    padding: EdgeInsets.fromLTRB(
                        _isSmall ? 10 : 14, 0, _isSmall ? 10 : 14, 10),
                    itemCount: swapProducts.length,
                    separatorBuilder: (_, __) => const SizedBox(width: 8),
                    itemBuilder: (_, i) => _buildSwapProductTile(swapProducts[i], _teal),
                  ),
                ),
              ],
              // NEW: the requester's optional extra offer (additional product /
              // additional amount + note), visible to both sides of the chat.
              if (readExtraOffer(_intent!['extraOffer']) != null)
                Padding(
                  padding: EdgeInsets.fromLTRB(
                      _isSmall ? 10 : 14, 0, _isSmall ? 10 : 14, 10),
                  child: ExtraOfferBox(
                      extra: readExtraOffer(_intent!['extraOffer'])!,
                      compact: true),
                ),
            ],
            Divider(height: 1, color: color.withOpacity(0.15)),
          ],
        ),
      ),
    );
  }

  // FIX(live-swap-status-in-chat): shown instead of the normal intent
  // banner once `_liveSwapStatus` reflects a resolved swapRequests doc.
  Widget _buildResolvedSwapBanner() {
    final isCompleted = _liveSwapStatus == 'completed';
    final isAutoCancelled = _liveCancelReason == 'item_unavailable';

    final Color color = isCompleted
        ? const Color(0xFF1B8A4C)
        : isAutoCancelled
        ? const Color(0xFFB00020)
        : Colors.grey.shade600;

    final IconData icon = isCompleted
        ? Icons.check_circle_rounded
        : isAutoCancelled
        ? Icons.block_rounded
        : Icons.cancel_outlined;

    // NEW: wording follows the request type (buy vs swap).
    final bool isBuyIntent = _intent?['type'] == 'buy';
    final String message = isCompleted
        ? (isBuyIntent ? 'This purchase was completed 🎉' : 'This swap was completed 🎉')
        : isAutoCancelled
        ? (isBuyIntent
        ? 'This item was sold or swapped with someone else — this request is no longer active.'
        : 'This item was swapped with someone else — this request is no longer active.')
        : (isBuyIntent ? 'This purchase was cancelled.' : 'This swap was cancelled.');

    return Container(
      color: color.withOpacity(0.08),
      child: Padding(
        padding: EdgeInsets.symmetric(
            horizontal: _isSmall ? 10 : 14, vertical: 10),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(6),
              decoration:
              BoxDecoration(color: color.withOpacity(0.12), shape: BoxShape.circle),
              child: Icon(icon, color: color, size: 18),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                message,
                style: TextStyle(
                    fontSize: _isSmall ? 12 : 13,
                    fontWeight: FontWeight.w600,
                    color: color),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildProductChip(Map<String, dynamic> product, Color color, {String prefix = ''}) {
    final images = (product['images'] as List?) ?? [];
    final imageUrl = images.isNotEmpty ? images[0] as String : null;
    final hPad = _isSmall ? 10.0 : 14.0;
    return Padding(
      padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 8),
      child: Row(
        children: [
          if (prefix.isNotEmpty)
            Flexible(
              child: Text('$prefix  ',
                  style: TextStyle(fontSize: 11, color: Colors.grey[500]),
                  overflow: TextOverflow.ellipsis),
            ),
          Flexible(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
              decoration: BoxDecoration(
                color: color.withOpacity(0.08),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: color.withOpacity(0.2)),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (imageUrl != null)
                    ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: CachedNetworkImage(
                        imageUrl: imageUrl,
                        width: 26,
                        height: 26,
                        fit: BoxFit.cover,
                        // PERF: cap the decoded bitmap to roughly the display
                        // size instead of decoding the full-resolution source
                        // image just to shrink it down to 26x26 on screen.
                        memCacheWidth: 60,
                        memCacheHeight: 60,
                        errorWidget: (ctx, url, error) => Container(
                          width: 26,
                          height: 26,
                          color: Colors.grey[300],
                          child: const Icon(Icons.image_not_supported_outlined, size: 14, color: Colors.grey),
                        ),
                      ),
                    ),
                  if (imageUrl != null) const SizedBox(width: 6),
                  Flexible(
                    child: Text(product['title'] ?? 'Product',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 12, fontWeight: FontWeight.w600, color: color)),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSwapProductTile(Map<String, dynamic> p, Color color) {
    final images = (p['images'] as List?) ?? [];
    final imageUrl = images.isNotEmpty ? images[0] as String : null;
    return GestureDetector(
      onTap: () => _showSwapProductDetail(p),
      child: Container(
        width: _isSmall ? 110.0 : 130.0,
        padding: const EdgeInsets.all(7),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: color.withOpacity(0.2)),
          boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.04), blurRadius: 4, offset: const Offset(0, 2))],
        ),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: Container(
                width: 34,
                height: 34,
                color: Colors.grey[200],
                child: imageUrl != null
                    ? CachedNetworkImage(
                  imageUrl: imageUrl,
                  fit: BoxFit.cover,
                  memCacheWidth: 80,
                  memCacheHeight: 80,
                  errorWidget: (ctx, url, error) =>
                  const Icon(Icons.image_not_supported_outlined, size: 16, color: Colors.grey),
                )
                    : const Icon(Icons.image_not_supported, size: 16, color: Colors.grey),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(p['title'] ?? 'Product',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 3),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.swap_horiz_rounded, size: 11, color: color),
                      const SizedBox(width: 3),
                      Text('Swap',
                          style: TextStyle(fontSize: 10, color: color, fontWeight: FontWeight.w600)),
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

  void _showSwapProductDetail(Map<String, dynamic> p) {
    final images = (p['images'] as List?)?.map((e) => e as String).toList() ?? [];
    final pageCtrl = PageController();
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => DraggableScrollableSheet(
        initialChildSize: _isSmall ? 0.92 : 0.85,
        minChildSize: 0.5,
        maxChildSize: 0.95,
        builder: (ctx, scrollCtrl) {
          int currentImg = 0;
          return StatefulBuilder(builder: (ctx2, setSheet) {
            return Container(
              decoration: const BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
                boxShadow: [
                  BoxShadow(color: Color(0x1A000000), blurRadius: 24, offset: Offset(0, -6)),
                ],
              ),
              child: Column(
                children: [
                  const SizedBox(height: 10),
                  Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: Colors.grey[300],
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Expanded(
                    child: SingleChildScrollView(
                      controller: scrollCtrl,
                      physics: const ClampingScrollPhysics(),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          // ---- Image carousel ----
                          Stack(
                            children: [
                              ClipRRect(
                                borderRadius: BorderRadius.circular(20),
                                child: SizedBox(
                                  height: _isSmall ? 220 : (_isTablet ? 340 : 260),
                                  width: double.infinity,
                                  child: images.isEmpty
                                      ? Container(
                                    decoration: BoxDecoration(
                                      gradient: LinearGradient(
                                        begin: Alignment.topLeft,
                                        end: Alignment.bottomRight,
                                        colors: [Colors.grey[200]!, Colors.grey[100]!],
                                      ),
                                    ),
                                    child: const Center(
                                      child: Icon(Icons.image_not_supported_rounded,
                                          size: 48, color: Colors.grey),
                                    ),
                                  )
                                      : PageView.builder(
                                    controller: pageCtrl,
                                    itemCount: images.length,
                                    onPageChanged: (i) => setSheet(() => currentImg = i),
                                    itemBuilder: (_, i) => Stack(
                                      fit: StackFit.expand,
                                      children: [
                                        CachedNetworkImage(
                                          imageUrl: images[i],
                                          fit: BoxFit.cover,
                                          memCacheWidth: 900,
                                          placeholder: (ctx, url) => Container(
                                            color: Colors.grey[100],
                                            child: const Center(
                                              child: CircularProgressIndicator(
                                                  strokeWidth: 2, color: Color(0xFF00796B)),
                                            ),
                                          ),
                                          errorWidget: (ctx, url, error) => Container(
                                            color: Colors.grey[200],
                                            child: const Center(
                                              child: Icon(Icons.image_not_supported_outlined,
                                                  size: 40, color: Colors.grey),
                                            ),
                                          ),
                                        ),
                                        // subtle bottom gradient so dots stay legible
                                        if (images.length > 1)
                                          const DecoratedBox(
                                            decoration: BoxDecoration(
                                              gradient: LinearGradient(
                                                begin: Alignment.topCenter,
                                                end: Alignment.bottomCenter,
                                                colors: [Colors.transparent, Color(0x66000000)],
                                                stops: [0.7, 1.0],
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                              if (images.length > 1)
                                Positioned(
                                  bottom: 12,
                                  left: 0,
                                  right: 0,
                                  child: Row(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: List.generate(images.length, (i) {
                                      final active = i == currentImg;
                                      return AnimatedContainer(
                                        duration: const Duration(milliseconds: 200),
                                        curve: Curves.easeOut,
                                        margin: const EdgeInsets.symmetric(horizontal: 3),
                                        width: active ? 20 : 6,
                                        height: 6,
                                        decoration: BoxDecoration(
                                          color: active ? Colors.white : Colors.white54,
                                          borderRadius: BorderRadius.circular(4),
                                        ),
                                      );
                                    }),
                                  ),
                                ),
                            ],
                          ),

                          // ---- Content ----
                          Padding(
                            padding: EdgeInsets.fromLTRB(
                              _isSmall ? 16 : 22,
                              18,
                              _isSmall ? 16 : 22,
                              MediaQuery.of(context).padding.bottom + 20,
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFF00796B).withOpacity(0.1),
                                    borderRadius: BorderRadius.circular(20),
                                  ),
                                  child: const Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(Icons.swap_horiz_rounded, size: 15, color: Color(0xFF00796B)),
                                      SizedBox(width: 5),
                                      Text(
                                        'Offered for Swap',
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: Color(0xFF00796B),
                                          fontWeight: FontWeight.w700,
                                          letterSpacing: 0.2,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(height: 14),
                                Text(
                                  p['title'] ?? 'Product',
                                  style: TextStyle(
                                    fontSize: _isSmall ? 19 : 22,
                                    fontWeight: FontWeight.w800,
                                    color: const Color(0xFF1A1A1A),
                                    height: 1.25,
                                  ),
                                ),
                                const SizedBox(height: 16),

                                // ---- Info chips ----
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 8,
                                  children: [
                                    if ((p['condition'] ?? '').toString().isNotEmpty)
                                      _infoChip(Icons.verified_outlined, p['condition'].toString()),
                                    if ((p['category'] ?? '').toString().isNotEmpty)
                                      _infoChip(Icons.category_outlined, p['category'].toString()),
                                    if ((p['location'] ?? '').toString().isNotEmpty)
                                      _infoChip(Icons.location_on_outlined, p['location'].toString()),
                                  ],
                                ),

                                if ((p['description'] ?? '').toString().isNotEmpty) ...[
                                  const SizedBox(height: 22),
                                  const Text(
                                    'Description',
                                    style: TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w700,
                                      color: Color(0xFF1A1A1A),
                                    ),
                                  ),
                                  const SizedBox(height: 8),
                                  Text(
                                    p['description'].toString(),
                                    style: const TextStyle(
                                      fontSize: 14,
                                      color: Colors.black54,
                                      height: 1.6,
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
                ],
              ),
            );
          });
        },
      ),
    ).whenComplete(() => pageCtrl.dispose());
  }

  Widget _infoChip(IconData icon, String label) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0xFFF5F5F5),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFEDEDED)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 15, color: Colors.black54),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Colors.black87),
            ),
          ),
        ],
      ),
    );
  }

  // ── App bar ───────────────────────────────────────────────────────────────
  AppBar _buildAppBar(bool selectedMode) {
    return AppBar(
      backgroundColor: _purple,
      automaticallyImplyLeading: false,
      titleSpacing: 0,
      elevation: 2,
      title: Padding(
        padding: const EdgeInsets.only(left: 4),
        child: Row(
          children: [
            IconButton(
              icon: const Icon(Icons.arrow_back, color: Colors.white),
              onPressed: () => Navigator.pop(context),
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
            CircleAvatar(
              radius: _isSmall ? 17 : 20,
              backgroundImage: NetworkImage(widget.receiverImage),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(widget.receiverName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: _isSmall ? 14 : 16,
                          fontWeight: FontWeight.w600,
                          color: Colors.white)),
                  _buildPresenceText(),
                ],
              ),
            ),
          ],
        ),
      ),
      actions: selectedMode
          ? [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 14),
          child: Text('${_selectedMessageIds.length}',
              style: const TextStyle(color: Colors.white, fontSize: 14)),
        ),
        IconButton(icon: const Icon(Icons.delete, color: Colors.white), onPressed: _deleteSelected),
        IconButton(
            icon: const Icon(Icons.close, color: Colors.white),
            onPressed: () => setState(() => _selectedMessageIds.clear())),
      ]
          : [
        // NEW: "Customer Products" icon — opens the other participant's
        // still-unexchanged listings in a new page. Uses `widget.receiverId`/
        // `widget.receiverName`, which already resolve to "the other person"
        // from whichever side opens this same ChatScreen, so this works
        // symmetrically: user1 sees user2's unexchanged items and vice versa.
        IconButton(
          icon: const Icon(Icons.storefront_outlined, color: Colors.white),
          tooltip: 'Customer Products',
          onPressed: () => Navigator.push(
            context,
            MaterialPageRoute(
              builder: (_) => CustomerProductsPage(
                userId: widget.receiverId,
                userName: widget.receiverName,
              ),
            ),
          ),
        ),
        PopupMenuButton<String>(
          icon: const Icon(Icons.more_vert, color: Colors.white),
          offset: const Offset(0, 45),
          elevation: 6,
          shadowColor: Colors.black26,
          color: Colors.white,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
          padding: EdgeInsets.zero,
          onSelected: (v) {
            if (v == 'delete_chat') _deleteChat();
            if (v == 'report') _showReportDialog();
          },
          itemBuilder: (_) => [
            PopupMenuItem(
              value: 'report',
              height: 46,
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(6),
                    decoration: BoxDecoration(
                      color: Colors.red.withOpacity(0.1),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(Icons.flag_outlined, color: Colors.red, size: 16),
                  ),
                  const SizedBox(width: 12),
                  const Text(
                    'Report User',
                    style: TextStyle(
                      color: Colors.red,
                      fontWeight: FontWeight.w600,
                      fontSize: 13.5,
                    ),
                  ),
                ],
              ),
            ),
            const PopupMenuDivider(height: 1),
            PopupMenuItem(
              value: 'delete_chat',
              height: 46,
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(6),
                    decoration: BoxDecoration(
                      color: const Color(0xFF26004D).withOpacity(0.08),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(Icons.delete_outline_rounded, color: Color(0xFF26004D), size: 16),
                  ),
                  const SizedBox(width: 12),
                  const Text(
                    'Delete Chat',
                    style: TextStyle(
                      color: Color(0xFF26004D),
                      fontWeight: FontWeight.w600,
                      fontSize: 13.5,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildPresenceText() {
    return StreamBuilder<DocumentSnapshot>(
      stream: _receiverDocStream,
      builder: (context, userSnap) {
        final online = userSnap.hasData && userSnap.data!.exists
            ? ((userSnap.data!.data() as Map<String, dynamic>)['online'] ?? false) as bool
            : false;
        final Timestamp? lastSeenTs = userSnap.hasData && userSnap.data!.exists
            ? (userSnap.data!.data() as Map<String, dynamic>)['lastSeen'] as Timestamp?
            : null;

        return StreamBuilder<DocumentSnapshot>(
          stream: _chatDocStream,
          builder: (ctx, chatSnap) {
            if (chatSnap.hasError) return const SizedBox.shrink();
            bool isTyping = false;
            if (chatSnap.hasData && chatSnap.data!.exists) {
              final typing =
                  ((chatSnap.data!.data() as Map<String, dynamic>)['typing'] as Map<String, dynamic>?) ?? {};
              isTyping = typing[widget.receiverId] == true;
            }

            String label;
            bool highlight = false;

            if (isTyping) {
              label = 'typing...';
              highlight = true;
            } else if (online) {
              label = 'online';
              highlight = true;
            } else if (lastSeenTs != null) {
              final ls = lastSeenTs.toDate();
              final now = DateTime.now();
              final diff = now.difference(ls);
              final today = DateTime(now.year, now.month, now.day);
              final lsDay = DateTime(ls.year, ls.month, ls.day);

              if (diff.inSeconds < 60) {
                label = 'last seen just now';
              } else if (diff.inMinutes < 60) {
                label = 'last seen ${diff.inMinutes}m ago';
              } else if (lsDay == today) {
                label = 'last seen today at ${DateFormat('h:mm a').format(ls)}';
              } else if (lsDay == today.subtract(const Duration(days: 1))) {
                label = 'last seen yesterday at ${DateFormat('h:mm a').format(ls)}';
              } else {
                label = 'last seen ${DateFormat('d/M/yy').format(ls)}';
              }
            } else {
              label = 'last seen recently';
            }

            return AnimatedSwitcher(
              duration: const Duration(milliseconds: 300),
              child: Text(label,
                  key: ValueKey(label),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 11,
                      color: highlight ? Colors.white : Colors.white70,
                      fontStyle: isTyping ? FontStyle.italic : FontStyle.normal)),
            );
          },
        );
      },
    );
  }

  // ── Message list ──────────────────────────────────────────────────────────
  Widget _buildMessageList() {
    return StreamBuilder<QuerySnapshot>(
      stream: _messagesStream,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && Navigator.canPop(context)) {
              _snack('This chat is no longer available', error: true);
              Navigator.pop(context);
            }
          });
          return const SizedBox.shrink();
        }

        // FIX ("Decrypting…" flash): don't paint ANY bubbles until the chat key
        // is ready. Previously encrypted messages rendered right away as a
        // "🔒 Decrypting…" placeholder while the key loaded (or forever, if
        // it never did). Now the area stays blank for that brief moment — the
        // stream keeps loading underneath, so the real messages appear
        // together the instant the key is ready — or shows a Retry if it
        // couldn't be loaded. Gated BEFORE the "mark as seen" step below so
        // messages aren't marked seen while the user can't see them yet.
        if (!_encReady) {
          return _encFailed ? _buildEncryptionRetry() : const SizedBox.shrink();
        }

        if (snapshot.hasData) {
          final len = snapshot.data!.docs.length;
          if (len != _lastSeenSnapshotLength) {
            _lastSeenSnapshotLength = len;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) _chatService.markMessagesAsSeen(widget.chatId);
            });
          }
        }

        // FIX (bug 2): previously this returned a CircularProgressIndicator
        // while waiting for the first snapshot. Firestore's on-device cache
        // resolves almost instantly on repeat opens (this stream isn't a
        // one-time `get()`, it's a listener, and cached data is delivered
        // synchronously before the fresh server data arrives), so the
        // spinner was mostly just a flash of loading UI before the real
        // content popped in. Rendering nothing during that (very short) gap
        // makes the chat feel like it "just appears" instead of visibly
        // loading, matching what you asked for.
        if (!snapshot.hasData) {
          return const SizedBox.shrink();
        }
        final docs = snapshot.data!.docs;
        if (docs.isEmpty && _pendingUploads.isEmpty) {
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  padding: const EdgeInsets.all(18),
                  decoration: BoxDecoration(
                    color: const Color(0xFF00796B).withOpacity(0.08),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(Icons.lock_rounded, size: 32, color: const Color(0xFF00796B).withOpacity(0.8)),
                ),
                const SizedBox(height: 16),
                Text(
                  'Messages are end-to-end encrypted',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: Colors.grey[700],
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 32),
                  child: Text(
                    'No one outside this chat can read them, not even us',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: Colors.grey[500],
                      fontSize: 12,
                      height: 1.4,
                    ),
                  ),
                ),
              ],
            ),
          );
        }

        // Locally-queued image/video/voice sends render first (index 0..n),
        // ahead of anything that's actually landed in Firestore yet — this
        // is what makes a picked photo appear instantly instead of only
        // after the upload + write round-trip completes. Most-recently-
        // queued pending item goes at index 0 (bottom of screen, list is
        // reverse:true) same as a newly-arrived real message would.
        final pendingCount = _pendingUploads.length;

        return ListView.builder(
          controller: _scrollController,
          reverse: true,
          padding: EdgeInsets.symmetric(
              horizontal: _isTablet ? _sw * 0.08 : 10, vertical: 8),
          itemCount: docs.length + pendingCount,
          itemBuilder: (context, i) {
            if (i < pendingCount) {
              final pending = _pendingUploads[pendingCount - 1 - i];
              return _buildPendingBubble(pending);
            }

            final docIndex = i - pendingCount;
            final doc = docs[docIndex];
            // FIX (bug 4): use the pending-writes-aware resolver so a
            // message that hasn't been acked by the server yet still gets
            // a usable timestamp (the device clock) instead of null, which
            // previously caused rapid multi-sends to flicker/misorder.
            final ts = _resolveTimestamp(doc);

            bool showDateChip = false;
            if (ts != null) {
              if (docIndex == docs.length - 1) {
                showDateChip = true;
              } else {
                final prevTs = _resolveTimestamp(docs[docIndex + 1]);
                if (prevTs != null && _dateLabel(ts) != _dateLabel(prevTs)) {
                  showDateChip = true;
                }
              }
            }

            // WHATSAPP-STYLE GROUPING: only show the time/tick row on the
            // LAST message of a consecutive run from the same sender sent
            // close together in time — not on every single message. Since
            // the query is ordered descending (newest first) and the list
            // is reverse:true, `docs[docIndex - 1]` is the NEXT message
            // chronologically (i.e. the one sent right after this one).
            // If that next message is from the same sender and landed
            // within a short window, this bubble is "mid-burst" and hides
            // its time/tick row; only the last bubble in the burst shows it.
            bool showMeta = true;
            if (docIndex > 0) {
              final nextDoc = docs[docIndex - 1];
              final currentData = doc.data() as Map<String, dynamic>;
              final nextData = nextDoc.data() as Map<String, dynamic>;
              final sameSender = nextData['senderId'] == currentData['senderId'];
              final nextTs = _resolveTimestamp(nextDoc);
              final closeInTime = ts != null &&
                  nextTs != null &&
                  nextTs.difference(ts).inSeconds.abs() < 60;
              showMeta = !(sameSender && closeInTime);
            }

            return Column(
              children: [
                if (showDateChip && ts != null) _buildDateChip(_dateLabel(ts)),
                _buildMessage(doc, showMeta: showMeta),
              ],
            );
          },
        );
      },
    );
  }

  // FIX (bug 4) — corrected approach: `.data(serverTimestampBehavior: ...)`
  // isn't available in this project's cloud_firestore version, so instead
  // we fall back to the device clock only for messages that are still
  // "pending" (not yet acknowledged by the server). `doc.metadata
  // .hasPendingWrites` is true exactly for messages you just sent that
  // haven't round-tripped yet — that's when `timestamp` reads as null
  // because the `FieldValue.serverTimestamp()` sentinel hasn't resolved.
  // Once the server confirms, this naturally switches to the real value.
  DateTime? _resolveTimestamp(DocumentSnapshot doc) {
    final data = doc.data() as Map<String, dynamic>?;
    final ts = data?['timestamp'] as Timestamp?;
    if (ts != null) return ts.toDate();
    if (doc.metadata.hasPendingWrites) return DateTime.now();
    return null;
  }

  String _dateLabel(DateTime dt) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final d = DateTime(dt.year, dt.month, dt.day);
    if (d == today) return 'Today';
    if (d == today.subtract(const Duration(days: 1))) return 'Yesterday';
    return DateFormat('MMM d, yyyy').format(dt);
  }

  Widget _buildDateChip(String label) {
    return Center(
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 10),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        decoration: BoxDecoration(
          color: Colors.white.withOpacity(0.85),
          borderRadius: BorderRadius.circular(12),
          boxShadow: [BoxShadow(color: Colors.black12, blurRadius: 4, offset: const Offset(0, 1))],
        ),
        child: Text(label,
            style: TextStyle(fontSize: 12, color: Colors.grey[600], fontWeight: FontWeight.w500)),
      ),
    );
  }

  // ── Pending (optimistic) media bubble ─────────────────────────────────────
  // Renders a locally-picked image/video/voice note immediately, using the
  // on-device file, with a progress ring laid directly over the thumbnail
  // (WhatsApp-style) instead of a separate app-wide progress bar. Tap the
  // ring after a failure to retry that single upload.
  Widget _buildPendingBubble(_PendingUpload pending) {
    Widget content;
    switch (pending.type) {
      case 'image':
        content = SizedBox(
          width: _mediaW,
          height: _mediaH,
          child: Stack(
            fit: StackFit.expand,
            children: [
              Image.file(pending.file, fit: BoxFit.cover),
              _buildUploadOverlay(pending),
            ],
          ),
        );
        break;
      case 'video':
        content = SizedBox(
          width: _mediaW,
          height: _mediaH * 0.72,
          child: Stack(
            fit: StackFit.expand,
            children: [
              Container(color: Colors.black87, child: const Icon(Icons.movie, size: 60, color: Colors.white24)),
              _buildUploadOverlay(pending),
            ],
          ),
        );
        break;
      case 'audio':
      default:
        content = Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 22,
                height: 22,
                child: pending.failed
                    ? const Icon(Icons.error_outline, color: Colors.white, size: 20)
                    : CircularProgressIndicator(
                    strokeWidth: 2, color: Colors.white,
                    value: pending.progress > 0 ? pending.progress : null),
              ),
              const SizedBox(width: 10),
              Icon(Icons.mic, size: 14, color: Colors.white70),
              const SizedBox(width: 6),
              Text(
                pending.failed ? 'Failed — tap to retry' : 'Sending voice message…',
                style: const TextStyle(color: Colors.white70, fontSize: 12.5),
              ),
            ],
          ),
        );
        break;
    }

    return GestureDetector(
      onTap: pending.failed ? () => _retryPendingUpload(pending) : null,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Align(
          alignment: Alignment.centerRight,
          child: Container(
            constraints: BoxConstraints(maxWidth: _bubbleMax),
            decoration: BoxDecoration(
              color: _purple,
              borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(18),
                topRight: Radius.circular(18),
                bottomLeft: Radius.circular(18),
                bottomRight: Radius.circular(4),
              ),
              boxShadow: [
                BoxShadow(color: Colors.black.withOpacity(0.08), blurRadius: 4, offset: const Offset(0, 2)),
              ],
            ),
            child: ClipRRect(
              borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(18),
                topRight: Radius.circular(18),
                bottomLeft: Radius.circular(18),
                bottomRight: Radius.circular(4),
              ),
              child: content,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildUploadOverlay(_PendingUpload pending) {
    return Container(
      color: Colors.black26,
      child: Center(
        child: pending.failed
            ? Container(
          padding: const EdgeInsets.all(10),
          decoration: const BoxDecoration(color: Colors.black54, shape: BoxShape.circle),
          child: const Icon(Icons.refresh_rounded, color: Colors.white, size: 26),
        )
            : SizedBox(
          width: 34,
          height: 34,
          child: CircularProgressIndicator(
            strokeWidth: 2.5,
            color: Colors.white,
            value: pending.progress > 0 ? pending.progress : null,
          ),
        ),
      ),
    );
  }

  Widget _buildMessage(DocumentSnapshot doc, {required bool showMeta}) {
    final data = doc.data() as Map<String, dynamic>;
    final isMe = data['senderId'] == FirebaseAuth.instance.currentUser!.uid;
    final type = (data['type'] ?? 'text') as String;
    String text = (data['text'] ?? '') as String;
    final fileUrl = (data['fileUrl'] ?? '') as String;
    final extra = (data['extra'] is Map)
        ? Map<String, dynamic>.from(data['extra'] as Map)
        : <String, dynamic>{};
    // FIX (bug 4): resolve via the pending-writes-aware helper so each
    // bubble's own time label populates immediately for messages still in
    // flight, instead of rendering blank and then popping in once the
    // server confirms — that pop-in is what made rapid multi-sends look
    // like a bug.
    final timestamp = _resolveTimestamp(doc);
    final status = (data['status'] ?? 'sent') as String;
    final encrypted = data['encrypted'] == true;
    final time = timestamp != null ? DateFormat('h:mm a').format(timestamp) : '';
    final selected = _selectedMessageIds.contains(doc.id);

    // The message list is only built once `_encReady` is true (see the gate
    // in _buildMessageList), so decrypting here is always safe — and no
    // "🔒 Decrypting…" placeholder is ever shown any more.
    if (type == 'text' && encrypted) {
      text = _enc.decrypt(text);
    }

    // WHATSAPP-STYLE MULTI-SELECT: once selection mode is active (any
    // message already selected), a plain TAP on any other message toggles
    // it in/out of the selection too — no need to long-press each one.
    // Long-press still works to both start selection mode and toggle.
    final selectionMode = _selectedMessageIds.isNotEmpty;
    void toggleSelected() => setState(() {
      _selectedMessageIds.contains(doc.id)
          ? _selectedMessageIds.remove(doc.id)
          : _selectedMessageIds.add(doc.id);
    });

    return GestureDetector(
      onLongPress: toggleSelected,
      onTap: selectionMode ? toggleSelected : null,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        color: selected ? _purple.withOpacity(0.12) : Colors.transparent,
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Align(
          alignment: isMe ? Alignment.centerRight : Alignment.centerLeft,
          child: Column(
            crossAxisAlignment:
            isMe ? CrossAxisAlignment.end : CrossAxisAlignment.start,
            children: [
              Container(
                constraints: BoxConstraints(maxWidth: _bubbleMax),
                decoration: BoxDecoration(
                  color: isMe ? _purple : Colors.white,
                  borderRadius: BorderRadius.only(
                    topLeft: const Radius.circular(18),
                    topRight: const Radius.circular(18),
                    bottomLeft: Radius.circular(isMe ? 18 : 4),
                    bottomRight: Radius.circular(isMe ? 4 : 18),
                  ),
                  boxShadow: [
                    BoxShadow(color: Colors.black.withOpacity(0.08), blurRadius: 4, offset: const Offset(0, 2))
                  ],
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.only(
                    topLeft: const Radius.circular(18),
                    topRight: const Radius.circular(18),
                    bottomLeft: Radius.circular(isMe ? 18 : 4),
                    bottomRight: Radius.circular(isMe ? 4 : 18),
                  ),
                  // While selecting, absorb taps on the media/text content
                  // itself (image open, video open, audio play, location
                  // launch) so a tap here toggles selection instead of
                  // triggering that content's own action.
                  child: AbsorbPointer(
                    absorbing: selectionMode,
                    child: _messageWidget(type, text, fileUrl, extra, isMe),
                  ),
                ),
              ),
              // WHATSAPP-STYLE GROUPING: only render the time/tick row when
              // this is the last bubble in a same-sender burst (showMeta).
              // Mid-burst bubbles get a small spacer instead, so consecutive
              // messages sit tighter together, like WhatsApp.
              if (showMeta) ...[
                const SizedBox(height: 3),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // FIX (bug 3): removed the small lock icon that used to
                    // render next to the timestamp for encrypted text
                    // messages. `encrypted` is still used above to decide
                    // whether to decrypt the text — it's just no longer
                    // shown as an icon here.
                    Text(time, style: TextStyle(fontSize: 11, color: Colors.grey[500])),
                    if (isMe) ...[const SizedBox(width: 4), _buildTick(status)],
                  ],
                ),
              ] else
                const SizedBox(height: 2),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTick(String status) {
    switch (status) {
      case 'seen':
        return const Icon(Icons.done_all, size: 16, color: Color(0xFF53BDEB));
      case 'delivered':
        return Icon(Icons.done_all, size: 16, color: Colors.grey[400]);
      default:
        return Icon(Icons.done, size: 16, color: Colors.grey[400]);
    }
  }

  Widget _messageWidget(
      String type, String text, String fileUrl, Map<String, dynamic> extra, bool isMe) {
    final textColor = isMe ? Colors.white : Colors.black87;

    switch (type) {
      case 'image':
        return GestureDetector(
          onTap: () => Navigator.push(context,
              MaterialPageRoute(builder: (_) => ImageViewer(imageUrl: fileUrl))),
          child: Stack(
            alignment: Alignment.bottomRight,
            children: [
              Hero(
                tag: fileUrl,
                child: CachedNetworkImage(
                  imageUrl: fileUrl,
                  width: _mediaW,
                  height: _mediaH,
                  fit: BoxFit.cover,
                  // PERF: chat bubbles never render larger than _mediaW —
                  // capping the decode target here is the biggest single
                  // win for scroll smoothness in image-heavy chats.
                  memCacheWidth: 600,
                  placeholder: (ctx, url) => SizedBox(
                    width: _mediaW,
                    height: _mediaH,
                    child: Center(
                      child: CircularProgressIndicator(color: _purple, strokeWidth: 2),
                    ),
                  ),
                  errorWidget: (ctx, url, error) => Container(
                    width: _mediaW,
                    height: _mediaH,
                    color: Colors.grey[200],
                    child: const Center(
                      child: Icon(Icons.broken_image_outlined, size: 40, color: Colors.grey),
                    ),
                  ),
                ),
              ),
              _buildDownloadBadge(fileUrl, 'image'),
            ],
          ),
        );

      case 'video':
        return GestureDetector(
          onTap: () => Navigator.push(context,
              MaterialPageRoute(builder: (_) => VideoPlayerScreen(videoUrl: fileUrl))),
          child: Stack(
            alignment: Alignment.center,
            children: [
              Container(
                width: _mediaW,
                height: _mediaH * 0.72,
                decoration: BoxDecoration(color: Colors.black87, borderRadius: BorderRadius.circular(4)),
                child: const Icon(Icons.movie, size: 60, color: Colors.white24),
              ),
              Container(
                decoration: const BoxDecoration(color: Colors.black45, shape: BoxShape.circle),
                padding: const EdgeInsets.all(12),
                child: const Icon(Icons.play_arrow, color: Colors.white, size: 36),
              ),
              Positioned(
                  bottom: 8,
                  right: 8,
                  child: _buildDownloadBadge(fileUrl, 'video')),
            ],
          ),
        );

      case 'audio':
        final isThisTrack = _currentlyPlayingUrl == fileUrl;
        final isThisPlaying = isThisTrack && _isPlaying;
        final isConnecting = _connectingAudioUrl == fileUrl;
        final waveWidth = _isSmall ? 90.0 : 120.0;

        final storedMs = extra['durationMs'] as int?;
        final knownDuration = storedMs != null ? Duration(milliseconds: storedMs) : null;
        final total = (isThisTrack && _audioDuration > Duration.zero) ? _audioDuration : knownDuration;
        final pos = isThisTrack ? _audioPosition : Duration.zero;
        final progressRatio = (total != null && total.inMilliseconds > 0)
            ? (pos.inMilliseconds / total.inMilliseconds).clamp(0.0, 1.0)
            : 0.0;

        String fmt(Duration d) {
          final m = d.inMinutes.remainder(60);
          final s = d.inSeconds.remainder(60);
          return '$m:${s.toString().padLeft(2, '0')}';
        }

        final timeLabel = isThisTrack && (isThisPlaying || pos > Duration.zero)
            ? (total != null ? '${fmt(pos)} / ${fmt(total)}' : fmt(pos))
            : (total != null ? fmt(total) : '');

        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              GestureDetector(
                // FIX (voice messages): disable the tap target while we're
                // still connecting to the stream, instead of letting a
                // second tap re-enter _toggleAudio and race the first call.
                onTap: isConnecting ? null : () => _toggleAudio(fileUrl),
                child: Container(
                  width: 40, height: 40,
                  decoration: BoxDecoration(
                      color: isMe ? Colors.white24 : _lightPurple, shape: BoxShape.circle),
                  child: isConnecting
                      ? Padding(
                    padding: const EdgeInsets.all(11),
                    child: CircularProgressIndicator(
                        strokeWidth: 2, color: isMe ? Colors.white : _purple),
                  )
                      : Icon(isThisPlaying ? Icons.pause : Icons.play_arrow,
                      color: isMe ? Colors.white : _purple, size: 24),
                ),
              ),
              const SizedBox(width: 10),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Stack(
                    alignment: Alignment.centerLeft,
                    children: [
                      Container(
                        width: waveWidth, height: 2,
                        decoration: BoxDecoration(
                            color: isMe ? Colors.white54 : Colors.grey[300],
                            borderRadius: BorderRadius.circular(1)),
                      ),
                      if (progressRatio > 0)
                        Container(
                          width: waveWidth * progressRatio, height: 2,
                          decoration: BoxDecoration(
                              color: isMe ? Colors.white : _purple,
                              borderRadius: BorderRadius.circular(1)),
                        ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Row(
                    children: [
                      Icon(Icons.mic, size: 12, color: isMe ? Colors.white70 : Colors.grey[500]),
                      if (timeLabel.isNotEmpty) ...[
                        const SizedBox(width: 4),
                        Text(timeLabel,
                            style: TextStyle(
                                fontSize: 11,
                                color: isMe ? Colors.white70 : Colors.grey[500])),
                      ],
                    ],
                  ),
                ],
              ),
            ],
          ),
        );

      case 'location':
        final lat = extra['lat'];
        final lng = extra['lng'];
        final savedAddress = (extra['address'] ?? '') as String;
        return GestureDetector(
          onTap: () async {
            final url = Uri.parse(
                'https://www.google.com/maps/search/?api=1&query=$lat,$lng');
            if (await canLaunchUrl(url)) await launchUrl(url, mode: LaunchMode.externalApplication);
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 36, height: 36,
                  decoration: BoxDecoration(
                      color: isMe ? Colors.white24 : _lightPurple, shape: BoxShape.circle),
                  child: Icon(Icons.location_on, color: isMe ? Colors.white : _purple, size: 20),
                ),
                const SizedBox(width: 10),
                Flexible(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Shared Location',
                          style: TextStyle(
                              color: textColor,
                              fontWeight: FontWeight.w600,
                              fontSize: _isSmall ? 13 : 14)),
                      const SizedBox(height: 2),
                      if (savedAddress.isNotEmpty)
                        Text(savedAddress,
                            style: TextStyle(
                                color: isMe ? Colors.white70 : Colors.grey[500], fontSize: 12),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis)
                      else
                        FutureBuilder<String>(
                          future: _reverseGeocode(
                              lat?.toDouble() ?? 0, lng?.toDouble() ?? 0),
                          builder: (ctx, snap) => Text(snap.data ?? 'Tap to open map',
                              style: TextStyle(
                                  color: isMe ? Colors.white70 : Colors.grey[500], fontSize: 12),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Icon(Icons.open_in_new,
                    color: isMe ? Colors.white60 : Colors.grey[400], size: 14),
              ],
            ),
          ),
        );

      default:
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Text(text,
              style: TextStyle(color: textColor, fontSize: _isSmall ? 14 : 15)),
        );
    }
  }

  Widget _buildDownloadBadge(String url, String type) {
    final progress = _downloadProgress[url];
    if (progress == null) {
      return GestureDetector(
        onTap: () => _downloadFile(url, type),
        child: Container(
          margin: const EdgeInsets.all(6),
          padding: const EdgeInsets.all(5),
          decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(20)),
          child: const Icon(Icons.download_rounded, color: Colors.white, size: 18),
        ),
      );
    } else if (progress >= 0 && progress < 1) {
      return Container(
        margin: const EdgeInsets.all(6),
        padding: const EdgeInsets.all(5),
        decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(20)),
        child: SizedBox(
          width: 18, height: 18,
          child: CircularProgressIndicator(value: progress, strokeWidth: 2, color: Colors.white),
        ),
      );
    } else {
      return Container(
        margin: const EdgeInsets.all(6),
        padding: const EdgeInsets.all(5),
        decoration: BoxDecoration(
            color: Colors.green.withOpacity(0.8), borderRadius: BorderRadius.circular(20)),
        child: const Icon(Icons.check, color: Colors.white, size: 18),
      );
    }
  }

  // ── Input bar ─────────────────────────────────────────────────────────────
  // CHANGED (WhatsApp-style layout): the "+" attach button and the camera
  // shortcut now both live INSIDE the rounded message field itself (left
  // and right respectively), instead of the "+" sitting outside the field.
  // The outer circular button on the far right stays mic/send only.
  Widget _buildInputBar() {
    return Container(
      padding: EdgeInsets.only(
        left: 8, right: 8, top: 6,
        bottom: MediaQuery.of(context).padding.bottom > 0
            ? MediaQuery.of(context).padding.bottom
            : 6,
      ),
      decoration: BoxDecoration(
        color: Colors.white,
        boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.06), blurRadius: 8, offset: const Offset(0, -2))],
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                color: const Color(0xFFF5F5F5),
                borderRadius: BorderRadius.circular(26),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  // "+" attach button — now inside the field, on the left.
                  IconButton(
                    icon: const Icon(Icons.add_circle_outline, color: _purple),
                    onPressed: _showAttachOptions,
                    padding: const EdgeInsets.all(8),
                    constraints: const BoxConstraints(),
                  ),
                  Expanded(
                    child: TextField(
                      controller: _messageController,
                      decoration: const InputDecoration(
                        hintText: 'Message',
                        border: InputBorder.none,
                        contentPadding: EdgeInsets.symmetric(vertical: 12),
                      ),
                      minLines: 1,
                      maxLines: 5,
                      textCapitalization: TextCapitalization.sentences,
                    ),
                  ),
                  // Camera shortcut — inside the field, on the right, opens
                  // the camera directly (same path as the attach-sheet's
                  // Camera option) without needing to open the sheet first.
                  IconButton(
                    icon: const Icon(Icons.camera_alt_outlined, color: _purple),
                    onPressed: () => _pickMedia(fromCamera: true),
                    padding: const EdgeInsets.all(8),
                    constraints: const BoxConstraints(),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 6),
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: _messageController,
            builder: (_, value, __) {
              final hasText = value.text.trim().isNotEmpty;
              // CHANGED: voice recording now starts on a normal TAP
              // (previously onLongPress) — see _startRecording().
              return GestureDetector(
                onTap: hasText ? _sendText : _startRecording,
                child: Container(
                  width: 44, height: 44,
                  decoration: const BoxDecoration(color: _purple, shape: BoxShape.circle),
                  child: Icon(hasText ? Icons.send_rounded : Icons.mic,
                      color: Colors.white, size: 22),
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _buildRecordingBar() {
    final minutes = _recordDuration.inMinutes.remainder(60);
    final seconds = _recordDuration.inSeconds.remainder(60);
    return Container(
      padding: EdgeInsets.only(
        left: 12, right: 12, top: 10,
        bottom: MediaQuery.of(context).padding.bottom > 0
            ? MediaQuery.of(context).padding.bottom
            : 10,
      ),
      color: Colors.white,
      child: Row(
        children: [
          GestureDetector(
            onTap: _cancelRecording,
            child: Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(color: Colors.grey[100], shape: BoxShape.circle),
              child: const Icon(Icons.delete_outline, color: Colors.red, size: 22),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Row(
              children: [
                _AnimatedWaveform(color: _purple),
                const SizedBox(width: 10),
                Text(
                    '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}',
                    style: const TextStyle(color: _purple, fontWeight: FontWeight.w600, fontSize: 14)),
              ],
            ),
          ),
          GestureDetector(
            onTap: _stopAndSendRecording,
            child: Container(
              width: 44, height: 44,
              decoration: const BoxDecoration(color: _purple, shape: BoxShape.circle),
              child: const Icon(Icons.send_rounded, color: Colors.white, size: 22),
            ),
          ),
        ],
      ),
    );
  }

  // ── Attach options ────────────────────────────────────────────────────────
  void _showAttachOptions() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (_) {
        final bottomPad = MediaQuery.of(context).padding.bottom;
        return Padding(
          padding: EdgeInsets.only(bottom: bottomPad > 0 ? bottomPad : 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 40, height: 4,
                margin: const EdgeInsets.symmetric(vertical: 12),
                decoration: BoxDecoration(
                    color: Colors.grey[300], borderRadius: BorderRadius.circular(2)),
              ),
              Padding(
                padding: EdgeInsets.fromLTRB(_isTablet ? 48 : 16, 8, _isTablet ? 48 : 16, 16),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceAround,
                  children: [
                    _attachOption(Icons.photo, 'Gallery', Colors.purple, () {
                      Navigator.pop(context);
                      _pickMedia(fromCamera: false);
                    }),
                    _attachOption(Icons.videocam, 'Video', Colors.deepOrange, () {
                      Navigator.pop(context);
                      _pickVideo(fromCamera: false);
                    }),
                    _attachOption(Icons.video_camera_back_outlined, 'Rec Video', Colors.red, () {
                      Navigator.pop(context);
                      _pickVideo(fromCamera: true);
                    }),
                    _attachOption(Icons.location_on, 'Location', Colors.green, () {
                      Navigator.pop(context);
                      _sendLocation();
                    }),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _attachOption(IconData icon, String label, Color color, VoidCallback onTap) {
    return GestureDetector(
      onTap: onTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: _isSmall ? 48 : 54,
            height: _isSmall ? 48 : 54,
            decoration: BoxDecoration(color: color.withOpacity(0.12), shape: BoxShape.circle),
            child: Icon(icon, color: color, size: _isSmall ? 22 : 26),
          ),
          const SizedBox(height: 6),
          Text(label, style: TextStyle(fontSize: _isSmall ? 11 : 12, fontWeight: FontWeight.w500)),
        ],
      ),
    );
  }
}

// ── Optimistic upload tracking ────────────────────────────────────────────────
class _PendingUpload {
  final String id;
  final File file;
  final String type; // image | video | audio
  final Map<String, dynamic>? extra;
  double progress;
  bool failed;

  _PendingUpload({
    required this.id,
    required this.file,
    required this.type,
    this.extra,
    this.progress = 0.0,
    this.failed = false,
  });
}

// ── Background pattern painter ────────────────────────────────────────────────
class _BubblePatternPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..style = PaintingStyle.fill;
    final bubbles = [
      // [x_fraction, y_fraction, radius, opacity]
      [0.05, 0.08, 60.0, 0.04],
      [0.9, 0.05, 80.0, 0.03],
      [0.15, 0.35, 40.0, 0.035],
      [0.85, 0.28, 55.0, 0.04],
      [0.5, 0.15, 70.0, 0.025],
      [0.03, 0.6, 90.0, 0.03],
      [0.92, 0.55, 65.0, 0.035],
      [0.4, 0.72, 50.0, 0.04],
      [0.75, 0.78, 75.0, 0.03],
      [0.2, 0.88, 45.0, 0.035],
      [0.6, 0.92, 55.0, 0.03],
    ];

    for (final b in bubbles) {
      paint.color = const Color(0xFF7B1FA2).withOpacity(b[3] as double);
      canvas.drawCircle(
        Offset(size.width * (b[0] as double), size.height * (b[1] as double)),
        b[2] as double,
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

// ── Animated waveform ─────────────────────────────────────────────────────────
class _AnimatedWaveform extends StatefulWidget {
  final Color color;
  const _AnimatedWaveform({required this.color});

  @override
  State<_AnimatedWaveform> createState() => _AnimatedWaveformState();
}

class _AnimatedWaveformState extends State<_AnimatedWaveform>
    with SingleTickerProviderStateMixin {
  late AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 800))
      ..repeat(reverse: true);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final waveWidth = MediaQuery.of(context).size.width < 360 ? 60.0 : 80.0;
    return SizedBox(
      height: 28,
      width: waveWidth,
      child: AnimatedBuilder(
        animation: _ctrl,
        builder: (_, __) => Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: List.generate(10, (i) {
            final wave = ((_ctrl.value + i * 0.1) % 1.0);
            final height = 4 + (wave * 18).abs();
            return Container(
              width: 3, height: height,
              decoration: BoxDecoration(color: widget.color, borderRadius: BorderRadius.circular(2)),
            );
          }),
        ),
      ),
    );
  }
}