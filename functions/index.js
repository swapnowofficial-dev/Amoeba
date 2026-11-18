const { onDocumentCreated, onDocumentUpdated } = require("firebase-functions/v2/firestore");
const { onCall, onRequest, HttpsError } = require("firebase-functions/v2/https");
const { defineSecret } = require("firebase-functions/params");
const { initializeApp } = require("firebase-admin/app");
const { getFirestore, FieldValue } = require("firebase-admin/firestore");
const { getMessaging } = require("firebase-admin/messaging");
const crypto = require("crypto");

initializeApp();
const db = getFirestore();

// ── Secrets ──────────────────────────────────────────────────────────────
//   firebase functions:secrets:set <NAME>
const razorpayKeyId = defineSecret("RAZORPAY_KEY_ID");
const razorpayKeySecret = defineSecret("RAZORPAY_KEY_SECRET");
const chatAesKeySecret = defineSecret("CHAT_AES_KEY"); // base64, 32 bytes
// Separate random value typed into Razorpay Dashboard → Webhooks (NOT the API secret).
const razorpayWebhookSecret = defineSecret("RAZORPAY_WEBHOOK_SECRET");

// ══════════════════════════════════════════════════════════════════════
// Small shared helpers
// ══════════════════════════════════════════════════════════════════════
const RZP_ID_RE = /^[A-Za-z0-9_]{6,64}$/;

function _hmacHex(secret, data) {
  return crypto.createHmac("sha256", secret).update(data).digest("hex");
}

// Constant-time string comparison (safe for differing lengths / non-strings).
function _safeEqual(a, b) {
  if (typeof a !== "string" || typeof b !== "string") return false;
  const x = Buffer.from(a);
  const y = Buffer.from(b);
  return x.length === y.length && crypto.timingSafeEqual(x, y);
}

function _clip(s, n) {
  const str = String(s ?? "");
  return str.length > n ? `${str.slice(0, n - 1)}…` : str;
}

// FCM data payloads AND Firestore docs choke on undefined / non-string values.
function _stringMap(obj) {
  return Object.fromEntries(
    Object.entries(obj || {}).map(([k, v]) => [k, v == null ? "" : String(v)])
  );
}

function _isStaleTokenError(err) {
  return (
    err?.code === "messaging/registration-token-not-registered" ||
    err?.code === "messaging/invalid-registration-token"
  );
}

// ══════════════════════════════════════════════════════════════════════
// 1. Chat push notifications
// ══════════════════════════════════════════════════════════════════════
exports.sendChatNotification = onDocumentCreated(
  "chats/{chatId}/messages/{messageId}",
  async (event) => {
    const message = event.data?.data();
    if (!message) return null;
    const { chatId } = event.params;

    const senderId   = message.senderId;
    const receiverId = message.receiverId;
    const type       = String(message.type || "text");
    const encrypted  = message.encrypted || false;

    if (!senderId || !receiverId) return null;

    let sender;
    try {
      const senderDoc = await db.collection("users").doc(senderId).get();
      if (!senderDoc.exists) return null;
      sender = senderDoc.data();
    } catch (err) {
      console.error("Failed to fetch sender:", err.message);
      return null;
    }
    const senderName  = sender.name || "Someone";
    const senderPhoto = _safeImageUrl(sender.profileImage) || ""; // "" never undefined

    // Clipped: FCM payloads are capped at 4 KB, an oversized one is dropped whole.
    const body = _clip(
      encrypted ? _previewForType(type) : (message.text || _previewForType(type)),
      200
    );

    let adminUid = null;
    try {
      const adminSnap = await db.collection("users")
        .where("role", "==", "admin")
        .limit(1)
        .get();
      adminUid = adminSnap.empty ? null : adminSnap.docs[0].id;
    } catch (err) {
      console.error("Failed to fetch admin uid:", err.message);
    }

    const recipients = new Set();
    if (receiverId !== senderId) recipients.add(receiverId);
    if (adminUid && adminUid !== senderId) recipients.add(adminUid);

    const sendPromises = [...recipients].map(async (uid) => {
      let userDoc;
      try {
        userDoc = await db.collection("users").doc(uid).get();
      } catch (err) {
        console.error(`Failed to fetch user ${uid}:`, err.message);
        return;
      }
      if (!userDoc.exists) return;

      const userData = userDoc.data();
      if (userData.banned === true) {
        console.log(`Skipping notification — ${uid} is banned`);
        return;
      }

      const dataMap = _stringMap({
        chatId, senderId, receiverId: uid, senderName, senderPhoto, type,
      });

      await _writeNotificationDoc(uid, { title: senderName, body, data: dataMap });

      const fcmToken = userData.fcmToken;
      if (!fcmToken) return;

      const fcmPayload = {
        token: fcmToken,
        data: { ...dataMap, body, click_action: "FLUTTER_NOTIFICATION_CLICK" },
        android: {
          priority: "high",
          notification: {
            channelId: "chat_messages",
            title: senderName,
            body,
            ...(senderPhoto ? { imageUrl: senderPhoto } : {}),
            icon: "ic_notification",
            color: "#7B1FA2",
            tag: chatId,
            defaultVibrateTimings: true,
            defaultSound: true,
          },
        },
        apns: {
          payload: {
            aps: {
              alert: { title: senderName, body },
              sound: "default",
              badge: 1,
              "thread-id": chatId,
            },
          },
          headers: { "apns-priority": "10" },
        },
        notification: {
          title: senderName,
          body,
          ...(senderPhoto ? { imageUrl: senderPhoto } : {}),
        },
      };

      try {
        await getMessaging().send(fcmPayload);
        console.log(`Notification sent to ${uid} for chat ${chatId}`);
      } catch (err) {
        if (_isStaleTokenError(err)) {
          console.log(`Stale token for ${uid} — removing`);
          await db.collection("users").doc(uid)
            .update({ fcmToken: FieldValue.delete() })
            .catch(() => {});
        } else {
          console.error(`FCM error for ${uid}:`, err.message);
        }
      }
    });

    await Promise.all(sendPromises);
    return null;
  }
);

function _previewForType(type) {
  switch (type) {
    case "image":    return "📷 Photo";
    case "video":    return "🎥 Video";
    case "audio":    return "🎤 Voice message";
    case "location": return "📍 Location";
    default:         return "New message";
  }
}

function _safeImageUrl(url) {
  if (!url || typeof url !== "string") return undefined;
  try {
    const u = new URL(url);
    if (u.protocol === "http:" || u.protocol === "https:") return url;
  } catch (_) {
    // invalid URL
  }
  return undefined;
}

// Notification inbox — users/{uid}/notifications. Written even without an
// fcmToken; skipped only for banned users (callers check that).
async function _writeNotificationDoc(uid, { title, body, data = {} }) {
  if (!uid) return;
  try {
    await db.collection("users").doc(uid).collection("notifications").add({
      title: title || "",
      body: body || "",
      data: _stringMap(data),
      read: false,
      createdAt: FieldValue.serverTimestamp(),
    });
  } catch (err) {
    console.error(`Failed to write notification doc for ${uid}:`, err.message);
  }
}

// ══════════════════════════════════════════════════════════════════════
// Razorpay API helper
// ══════════════════════════════════════════════════════════════════════
async function _razorpayApi(path, { method = "GET", body } = {}) {
  const auth = Buffer.from(
    `${razorpayKeyId.value()}:${razorpayKeySecret.value()}`
  ).toString("base64");
  let res;
  try {
    res = await fetch(`https://api.razorpay.com/v1/${path}`, {
      method,
      headers: {
        Authorization: `Basic ${auth}`,
        ...(body ? { "Content-Type": "application/json" } : {}),
      },
      body: body ? JSON.stringify(body) : undefined,
      signal: AbortSignal.timeout(15000), // never hang until the function times out
    });
  } catch (err) {
    console.error("Razorpay API request failed:", path, err.message);
    throw new HttpsError("unavailable", "Could not reach payment gateway.");
  }
  if (!res.ok) {
    const errBody = await res.text().catch(() => "");
    console.error("Razorpay API error:", path, res.status, errBody);
    if (method === "POST" && path === "orders") {
      throw new HttpsError("internal", "Could not create order.");
    }
    if (method === "GET" && (res.status === 400 || res.status === 404)) {
      throw new HttpsError("not-found", "Payment not found.");
    }
    throw new HttpsError("unavailable", "Could not verify payment right now. Please retry.");
  }
  return res.json();
}

// Shared order creation (registration + listing fees).
async function _createOrder({ uid, purpose, amountPaise, receiptPrefix, notes }) {
  // Razorpay caps `receipt` at 40 chars.
  const receipt = `${receiptPrefix}_${uid.slice(0, 12)}_${Date.now()}`;
  const order = await _razorpayApi("orders", {
    method: "POST",
    body: { amount: amountPaise, currency: "INR", receipt, notes: { uid, ...notes } },
  });
  await _recordOrder(order, uid, purpose, receipt);
  return order;
}

// ══════════════════════════════════════════════════════════════════════
// 2a. Registration order
// ══════════════════════════════════════════════════════════════════════
const RAZORPAY_AMOUNT_PAISE = 9900; // ₹99.00 — keep in sync with _kAmountPaise in payment_page.dart

exports.createRazorpayOrder = onCall(
  { secrets: [razorpayKeyId, razorpayKeySecret] },
  async (request) => {
    if (!request.auth) {
      throw new HttpsError("unauthenticated", "Must be signed in.");
    }
    const uid = request.auth.uid;

    const userSnap = await db.collection("users").doc(uid).get();
    if (userSnap.data()?.hasPaid === true) {
      throw new HttpsError("already-exists", "Registration fee already paid.");
    }

    const order = await _createOrder({
      uid,
      purpose: "registration",
      amountPaise: RAZORPAY_AMOUNT_PAISE,
      receiptPrefix: "ord",
      notes: {}, // registration orders intentionally carry no feeType
    });
    // keyId is Razorpay's PUBLISHABLE key — returned so the app always opens
    // checkout with the same account/mode the order was created in.
    return {
      orderId: order.id,
      amount: order.amount,
      currency: order.currency,
      keyId: razorpayKeyId.value(),
    };
  }
);

// ══════════════════════════════════════════════════════════════════════
// Server-side payment confirmation (shared by every fulfilment path)
// ══════════════════════════════════════════════════════════════════════
async function _confirmRazorpayPayment({ orderId, paymentId, uid, feeType, amountOk }) {
  const [order, firstLook] = await Promise.all([
    _razorpayApi(`orders/${encodeURIComponent(orderId)}`),
    _razorpayApi(`payments/${encodeURIComponent(paymentId)}`),
  ]);

  if (order.notes?.uid !== uid) {
    throw new HttpsError("permission-denied", "This payment belongs to a different account.");
  }
  if ((order.notes?.feeType ?? null) !== (feeType ?? null)) {
    throw new HttpsError("permission-denied", "This payment was made for something else.");
  }
  if (!amountOk(order.amount)) {
    throw new HttpsError("permission-denied", "Payment amount doesn't match.");
  }
  if (firstLook.order_id !== orderId || firstLook.amount !== order.amount) {
    throw new HttpsError("permission-denied", "Payment doesn't match this order.");
  }
  if ((firstLook.currency || "INR") !== (order.currency || "INR")) {
    throw new HttpsError("permission-denied", "Payment currency doesn't match.");
  }

  let payment = firstLook;
  if (payment.status === "authorized") {
    try {
      payment = await _razorpayApi(`payments/${encodeURIComponent(paymentId)}/capture`, {
        method: "POST",
        body: { amount: order.amount, currency: order.currency || "INR" },
      });
    } catch (err) {
      // May have been auto-captured between our read and this call.
      payment = await _razorpayApi(`payments/${encodeURIComponent(paymentId)}`);
    }
  }
  // Terminal failures are permanent — retrying can never make them succeed.
  if (payment.status === "refunded" || payment.status === "failed") {
    throw new HttpsError("permission-denied", "Payment was not successful.");
  }
  if (payment.status !== "captured") {
    // created / pending → transient, caller may retry
    throw new HttpsError("failed-precondition", "Payment has not been completed.");
  }
  return { order, payment };
}

// ══════════════════════════════════════════════════════════════════════
// PAYMENT SYSTEM CORE
//   paymentOrders/{orderId}   what we asked Razorpay to charge
//   paymentLedger/{paymentId} one record per payment (status: fulfilled |
//                             duplicate | orphaned | failed | refunded | …)
//   webhookEvents/{eventId}   webhook deliveries already handled
// Admin-SDK-only collections; lock them in firestore.rules.
// ══════════════════════════════════════════════════════════════════════
const PAYMENT_PURPOSES = ["registration", "lifetime", "perListing"];

const LISTING_LIFETIME_FEE_PAISE = 4900; // ₹49.00 — keep in sync with _kLifetimeFeeRupees in product_page.dart
const LISTING_PERLISTING_FEE_RATE = 0.10; // 10% commission on product value — keep in sync with _kPerListingFeeRate
const LISTING_PERLISTING_FEE_CAP_PAISE = 10000; // ₹100.00 — the most we ever collect per listing; keep in sync with _kPerListingFeeCapRupees
const LISTING_PERLISTING_FEE_MIN_PAISE = 100; // ₹1.00 — Razorpay's own minimum

async function _recordOrder(order, uid, purpose, receipt) {
  // Best-effort: _resolveOrderRecord can rebuild from Razorpay's copy.
  try {
    await db.collection("paymentOrders").doc(order.id).set({
      uid,
      purpose,
      amount: order.amount,
      currency: order.currency || "INR",
      receipt: receipt || null,
      status: "created",
      createdAt: FieldValue.serverTimestamp(),
    });
  } catch (err) {
    console.error("Could not record payment order:", order.id, err.message);
  }
}

async function _resolveOrderRecord(orderId) {
  const snap = await db.collection("paymentOrders").doc(orderId).get();
  if (snap.exists) return snap.data();

  // Rebuild from notes. Orders with no uid note belong to something else on
  // the same Razorpay account — not ours.
  const o = await _razorpayApi(`orders/${encodeURIComponent(orderId)}`);
  const uid = o.notes?.uid;
  if (!uid || typeof uid !== "string") return null;
  const purpose = o.notes?.feeType ?? "registration";
  if (!PAYMENT_PURPOSES.includes(purpose)) return null;
  return {
    uid,
    purpose,
    amount: o.amount,
    currency: o.currency || "INR",
    receipt: o.receipt || null,
    rebuilt: true,
  };
}

function _amountOkFor(purpose, amount, rec) {
  if (purpose === "registration") return amount === RAZORPAY_AMOUNT_PAISE;
  if (purpose === "lifetime") return amount === LISTING_LIFETIME_FEE_PAISE;
  if (purpose === "perListing") {
    return amount >= LISTING_PERLISTING_FEE_MIN_PAISE &&
      amount <= LISTING_PERLISTING_FEE_CAP_PAISE &&
      (rec.amount == null || amount === rec.amount);
  }
  return false;
}

// Confirms with Razorpay (capturing if needed), then grants exactly once.
// Returns {ok:false} only for an order that isn't ours; other problems throw.
async function _fulfillPayment({ orderId, paymentId, source, expectUid = null, expectPurpose = null }) {
  if (!RZP_ID_RE.test(String(orderId)) || !RZP_ID_RE.test(String(paymentId))) {
    throw new HttpsError("invalid-argument", "Malformed payment identifiers.");
  }

  const rec = await _resolveOrderRecord(orderId);
  if (!rec) return { ok: false, reason: "unknown-order" };

  if (expectUid && rec.uid !== expectUid) {
    throw new HttpsError("permission-denied", "This payment belongs to a different account.");
  }
  if (expectPurpose && rec.purpose !== expectPurpose) {
    throw new HttpsError("permission-denied", "This payment was made for something else.");
  }

  const ledgerRef = db.collection("paymentLedger").doc(paymentId);
  const existing = await ledgerRef.get();
  if (existing.exists && existing.data().fulfilledAt) {
    if (existing.data().orderId !== orderId) {
      throw new HttpsError("permission-denied", "Payment doesn't match this order.");
    }
    if (source === "client" && existing.data().claimedByClient !== true) {
      await ledgerRef.set({ claimedByClient: true }, { merge: true });
    }
    return { ok: true, alreadyFulfilled: true, rec };
  }

  const { order, payment } = await _confirmRazorpayPayment({
    orderId,
    paymentId,
    uid: rec.uid,
    feeType: rec.purpose === "registration" ? null : rec.purpose,
    amountOk: (amt) => _amountOkFor(rec.purpose, amt, rec),
  });

  await db.runTransaction(async (tx) => {
    const userRef = db.collection("users").doc(rec.uid);
    // All reads first (Firestore transaction rule).
    const [led, userSnap] = await Promise.all([tx.get(ledgerRef), tx.get(userRef)]);
    if (led.exists && led.data().fulfilledAt) return; // lost the race

    let status = "fulfilled";
    if (rec.purpose === "registration" || rec.purpose === "lifetime") {
      const u = userSnap.exists ? userSnap.data() : null;
      if (!u) {
        // User doc gone (deleted account). Record the payment, grant nothing,
        // and DON'T throw — throwing would make Razorpay retry for 24h.
        status = "orphaned";
      } else if (rec.purpose === "registration") {
        if (u.hasPaid === true && u.paymentId && u.paymentId !== paymentId) {
          status = "duplicate"; // paid twice via two open orders → refund manually
        } else {
          tx.update(userRef, {
            hasPaid: true,
            paymentId,
            paidAt: FieldValue.serverTimestamp(),
            onboardingStep: "starting_page",
          });
        }
      } else {
        if (u.hasLifetimeListingAccess === true &&
            u.lifetimeListingPaymentId && u.lifetimeListingPaymentId !== paymentId) {
          status = "duplicate";
        } else {
          tx.update(userRef, {
            hasLifetimeListingAccess: true,
            lifetimeListingPaymentId: paymentId,
            lifetimeListingPaidAt: FieldValue.serverTimestamp(),
          });
        }
      }
    }
    // 'perListing' grants nothing here — spent when the listing is published.

    tx.set(ledgerRef, {
      uid: rec.uid,
      paymentId,
      orderId,
      purpose: rec.purpose,
      amount: order.amount,
      currency: order.currency || "INR",
      method: payment.method || null,
      status,
      source,
      // perListing paid via webhook only: query
      //   purpose == 'perListing' && claimedByClient == false
      // to find fees taken for a listing that was never published.
      claimedByClient: source === "client",
      fulfilledAt: FieldValue.serverTimestamp(),
    }, { merge: true });

    tx.set(db.collection("paymentOrders").doc(orderId), {
      status: "paid",
      paymentId,
      paidAt: FieldValue.serverTimestamp(),
    }, { merge: true });

    if (rec.purpose !== "registration" && status !== "orphaned") {
      tx.set(db.collection("listingPayments").doc(paymentId), {
        userId: rec.uid,
        paymentId,
        orderId,
        feeType: rec.purpose,
        amount: order.amount,
        status: "verified",
        timestamp: FieldValue.serverTimestamp(),
      }, { merge: true });
    }
  });

  return { ok: true, alreadyFulfilled: false, rec };
}

// Refund → reflect in ledger; a full refund of the payment currently granting
// lifetime access revokes it. Registration (hasPaid) is NOT auto-revoked.
async function _applyRefund(paymentEntity) {
  const paymentId = paymentEntity?.id;
  if (!paymentId || !RZP_ID_RE.test(String(paymentId))) return;
  const ledgerRef = db.collection("paymentLedger").doc(paymentId);

  await db.runTransaction(async (tx) => {
    const snap = await tx.get(ledgerRef);
    if (!snap.exists) return; // not a payment we track
    const led = snap.data();

    const refunded = Number(paymentEntity.amount_refunded) || 0;
    const full = paymentEntity.status === "refunded" || refunded >= led.amount;

    let userRef = null;
    let userSnap = null;
    if (full && led.purpose === "lifetime") {
      userRef = db.collection("users").doc(led.uid);
      userSnap = await tx.get(userRef);
    }

    tx.set(ledgerRef, {
      status: full ? "refunded" : "partially_refunded",
      refundedAmount: refunded,
      refundedAt: FieldValue.serverTimestamp(),
    }, { merge: true });

    if (userSnap && userSnap.exists && userSnap.data().lifetimeListingPaymentId === paymentId) {
      tx.update(userRef, {
        hasLifetimeListingAccess: false,
        lifetimeListingRevokedAt: FieldValue.serverTimestamp(),
      });
    }
  });
}

// Errors that retrying can never fix → acknowledge with 200 instead of 500.
const PERMANENT_ERROR_CODES = new Set([
  "permission-denied", "not-found", "invalid-argument", "already-exists",
]);
function _isPermanentError(err) {
  return err instanceof HttpsError && PERMANENT_ERROR_CODES.has(err.code);
}

// ══════════════════════════════════════════════════════════════════════
// RAZORPAY WEBHOOK
// Setup: set RAZORPAY_WEBHOOK_SECRET → deploy → Dashboard → Settings →
// Webhooks → URL + same secret + events: order.paid, payment.captured,
// payment.authorized, payment.failed, refund.processed.
//
// 200 = handled or permanently ignorable; 500 = transient, Razorpay retries.
// ══════════════════════════════════════════════════════════════════════
exports.razorpayWebhook = onRequest(
  {
    secrets: [razorpayWebhookSecret, razorpayKeyId, razorpayKeySecret],
    timeoutSeconds: 60,
  },
  async (req, res) => {
    if (req.method !== "POST") {
      res.status(405).send("Method Not Allowed");
      return;
    }

    // ── 1. Authenticate (HMAC of the RAW body) ─────────────────────────
    const signature = req.get("x-razorpay-signature");
    const raw = req.rawBody;
    if (!signature || !raw) {
      res.status(400).send("Bad request");
      return;
    }
    const expected = _hmacHex(razorpayWebhookSecret.value(), raw);
    if (!_safeEqual(expected, signature)) {
      console.warn("Razorpay webhook: invalid signature");
      res.status(400).send("Invalid signature");
      return;
    }

    let event;
    try {
      event = JSON.parse(raw.toString("utf8"));
    } catch (err) {
      res.status(400).send("Invalid JSON");
      return;
    }

    // ── 2. Skip deliveries already handled ─────────────────────────────
    const rawEventId = req.get("x-razorpay-event-id");
    const eventId = rawEventId && RZP_ID_RE.test(rawEventId) ? rawEventId : null;
    const eventRef = eventId ? db.collection("webhookEvents").doc(eventId) : null;

    const payment = event.payload?.payment?.entity;
    const orderId = payment?.order_id ?? event.payload?.order?.entity?.id;
    let outcome = "processed";
    let reason = null;

    try {
      if (eventRef && (await eventRef.get()).exists) {
        res.status(200).send("duplicate");
        return;
      }

      // ── 3. Handle ────────────────────────────────────────────────────
      switch (event.event) {
        case "order.paid":
        case "payment.captured":
        case "payment.authorized": {
          if (payment?.id && orderId) {
            const r = await _fulfillPayment({ orderId, paymentId: payment.id, source: "webhook" });
            if (!r.ok) { outcome = "ignored"; reason = r.reason; }
          }
          break;
        }

        case "payment.failed": {
          // Informational only; grants nothing.
          if (payment?.id && orderId && RZP_ID_RE.test(payment.id)) {
            const rec = await _resolveOrderRecord(orderId);
            if (rec) {
              const ref = db.collection("paymentLedger").doc(payment.id);
              const cur = await ref.get();
              if (!cur.exists || !cur.data().fulfilledAt) {
                await ref.set({
                  uid: rec.uid,
                  paymentId: payment.id,
                  orderId,
                  purpose: rec.purpose,
                  amount: payment.amount ?? rec.amount,
                  currency: payment.currency || "INR",
                  status: "failed",
                  errorCode: payment.error_code || null,
                  errorDescription: payment.error_description || null,
                  source: "webhook",
                  failedAt: FieldValue.serverTimestamp(),
                }, { merge: true });
              }
            }
          }
          break;
        }

        case "refund.processed":
        case "refund.created": {
          await _applyRefund(payment);
          break;
        }

        default:
          break;
      }
    } catch (err) {
      if (_isPermanentError(err)) {
        // Wrong user/purpose/amount, malformed ids, unknown payment: retrying
        // can't help and would eventually get the webhook disabled.
        console.error("Razorpay webhook permanently rejected:", event?.event, err.code, err.message);
        outcome = "rejected";
        reason = `${err.code}: ${err.message}`;
      } else {
        console.error("Razorpay webhook handling failed:", event?.event, err);
        res.status(500).send("Error"); // transient → Razorpay retries (idempotent)
        return;
      }
    }

    if (eventRef) {
      try {
        await eventRef.set({
          event: event.event || null,
          paymentId: payment?.id || null,
          orderId: orderId || null,
          outcome,
          reason,
          processedAt: FieldValue.serverTimestamp(),
        });
      } catch (err) {
        // Handling is idempotent, so a lost dedupe marker is harmless.
        console.error("Could not record webhook event:", eventId, err.message);
      }
    }
    res.status(200).send(outcome === "processed" ? "ok" : "ignored");
  }
);

// ══════════════════════════════════════════════════════════════════════
// 2b. verifyPayment (client path, registration fee)
// ══════════════════════════════════════════════════════════════════════
function _readPaymentFields(data) {
  const { orderId, paymentId, signature } = data || {};
  if ([orderId, paymentId, signature].some((v) => typeof v !== "string" || !v)) {
    throw new HttpsError("invalid-argument", "Missing payment fields.");
  }
  if (!RZP_ID_RE.test(orderId) || !RZP_ID_RE.test(paymentId)) {
    throw new HttpsError("invalid-argument", "Malformed payment identifiers.");
  }
  return { orderId, paymentId, signature };
}

function _assertSignature(orderId, paymentId, signature) {
  const expected = _hmacHex(razorpayKeySecret.value(), `${orderId}|${paymentId}`);
  if (!_safeEqual(expected, signature)) {
    throw new HttpsError("permission-denied", "Signature mismatch.");
  }
}

exports.verifyPayment = onCall(
  { secrets: [razorpayKeyId, razorpayKeySecret] },
  async (request) => {
    if (!request.auth) {
      throw new HttpsError("unauthenticated", "Must be signed in.");
    }

    const { orderId, paymentId, signature } = _readPaymentFields(request.data);
    _assertSignature(orderId, paymentId, signature);

    const result = await _fulfillPayment({
      orderId,
      paymentId,
      source: "client",
      expectUid: request.auth.uid,
      expectPurpose: "registration",
    });
    if (!result.ok) throw new HttpsError("not-found", "Unknown order.");

    return { verified: true };
  }
);

// ══════════════════════════════════════════════════════════════════════
// 2c. Listing publish fee — createListingOrder / verifyListingPayment
// ══════════════════════════════════════════════════════════════════════
function _computePerListingFeePaise(rawPrice) {
  const price = Number(rawPrice);
  if (!Number.isFinite(price) || price <= 0) {
    throw new HttpsError("invalid-argument", "A valid product price is required.");
  }
  const rawPaise = Math.round(price * 100 * LISTING_PERLISTING_FEE_RATE);
  return Math.min(Math.max(rawPaise, LISTING_PERLISTING_FEE_MIN_PAISE), LISTING_PERLISTING_FEE_CAP_PAISE);
}

exports.createListingOrder = onCall(
  { secrets: [razorpayKeyId, razorpayKeySecret] },
  async (request) => {
    if (!request.auth) {
      throw new HttpsError("unauthenticated", "Must be signed in.");
    }
    const uid = request.auth.uid;

    const feeType = request.data?.feeType;
    if (feeType !== "lifetime" && feeType !== "perListing") {
      throw new HttpsError("invalid-argument", "feeType must be 'lifetime' or 'perListing'.");
    }

    const userSnap = await db.collection("users").doc(uid).get();
    if (feeType === "lifetime" && userSnap.data()?.hasLifetimeListingAccess === true) {
      throw new HttpsError("already-exists", "Lifetime access is already unlocked.");
    }

    const amountPaise = feeType === "lifetime"
      ? LISTING_LIFETIME_FEE_PAISE
      : _computePerListingFeePaise(request.data?.price);

    const order = await _createOrder({
      uid,
      purpose: feeType,
      amountPaise,
      receiptPrefix: "lst",
      notes: { feeType },
    });
    return {
      orderId: order.id,
      amount: order.amount,
      currency: order.currency,
      feeType,
      keyId: razorpayKeyId.value(),
    };
  }
);

exports.verifyListingPayment = onCall(
  { secrets: [razorpayKeyId, razorpayKeySecret] },
  async (request) => {
    if (!request.auth) {
      throw new HttpsError("unauthenticated", "Must be signed in.");
    }

    // Client-sent `amount` (old builds) is ignored — the server-recorded
    // Razorpay order amount is what counts.
    const { orderId, paymentId, signature } = _readPaymentFields(request.data);
    const feeType = request.data?.feeType;
    if (feeType !== "lifetime" && feeType !== "perListing") {
      throw new HttpsError("invalid-argument", "feeType must be 'lifetime' or 'perListing'.");
    }

    _assertSignature(orderId, paymentId, signature);

    const result = await _fulfillPayment({
      orderId,
      paymentId,
      source: "client",
      expectUid: request.auth.uid,
      expectPurpose: feeType,
    });
    if (!result.ok) throw new HttpsError("not-found", "Unknown order.");

    return { verified: true };
  }
);

// ══════════════════════════════════════════════════════════════════════
// 3. Chat encryption key
//    NOTE: this is one key shared by every user, so chat "encryption" protects
//    data at rest only, not from other signed-in users who call this. True
//    per-chat E2E needs a client redesign.
// ══════════════════════════════════════════════════════════════════════
exports.getChatEncryptionKey = onCall(
  { secrets: [chatAesKeySecret] },
  async (request) => {
    if (!request.auth) {
      throw new HttpsError("unauthenticated", "Must be signed in.");
    }
    return { key: chatAesKeySecret.value() };
  }
);

// ══════════════════════════════════════════════════════════════════════
// 4. Swap / exchange notifications
// ══════════════════════════════════════════════════════════════════════
async function _sendPushToUser(uid, { title, body, data = {}, channelId = "chat_messages" }) {
  if (!uid) return;

  let userDoc;
  try {
    userDoc = await db.collection("users").doc(uid).get();
  } catch (err) {
    console.error(`Failed to fetch user ${uid}:`, err.message);
    return;
  }
  if (!userDoc.exists) return;

  const userData = userDoc.data();
  if (userData.banned === true) return;

  const dataMap = _stringMap(data);
  const safeTitle = _clip(title, 100);
  const safeBody = _clip(body, 200);

  await _writeNotificationDoc(uid, { title: safeTitle, body: safeBody, data: dataMap });

  const fcmToken = userData.fcmToken;
  if (!fcmToken) return;

  try {
    await getMessaging().send({
      token: fcmToken,
      notification: { title: safeTitle, body: safeBody },
      data: dataMap,
      android: { priority: "high", notification: { channelId } },
      apns: { payload: { aps: { alert: { title: safeTitle, body: safeBody }, sound: "default" } } },
    });
  } catch (err) {
    if (_isStaleTokenError(err)) {
      console.log(`Stale token for ${uid} — removing`);
      await db.collection("users").doc(uid)
        .update({ fcmToken: FieldValue.delete() })
        .catch(() => {});
    } else {
      console.error(`FCM error for ${uid}:`, err.message);
    }
  }
}

// Notify every admin (shared by sections 6, 7a, 8). Never throws.
async function _notifyAllAdmins(payload, label) {
  let adminSnap;
  try {
    adminSnap = await db.collection("users").where("role", "==", "admin").get();
  } catch (err) {
    console.error(`Failed to fetch admins for ${label} notification:`, err.message);
    return;
  }
  if (adminSnap.empty) return;
  await Promise.all(adminSnap.docs.map((doc) => _sendPushToUser(doc.id, payload)));
}

// ── 4a. New swap request → receiver ────────────────────────────────────────
exports.onSwapRequestCreated = onDocumentCreated("swapRequests/{requestId}", async (event) => {
  const data = event.data?.data();
  if (!data) return null;

  const isBuy = data.requestType === "buy";

  let extraNote = "";
  const extra = data.extraOffer;
  if (!isBuy && extra && typeof extra === "object") {
    if (extra.type === "cash" && Number.isFinite(extra.amount) && extra.amount > 0) {
      extraNote = ` (+₹${Number(extra.amount).toLocaleString("en-IN")} extra)`;
    } else if (extra.type === "product") {
      extraNote = " (+ another product)";
    }
  }

  await _sendPushToUser(data.toUserId, {
    title: isBuy ? "New buy request" : "New swap request",
    body: `${data.fromUserName || "Someone"} wants to ${isBuy ? "buy" : "swap for"} "${data.listedProduct?.title || "your item"}"${extraNote}`,
    data: { type: "swap_request", requestId: event.params.requestId },
    channelId: "swap_updates",
  });
  return null;
});

// ── 4b. Accepted / declined → requester ────────────────────────────────────
exports.onSwapRequestUpdated = onDocumentUpdated("swapRequests/{requestId}", async (event) => {
  const before = event.data?.before?.data();
  const after = event.data?.after?.data();
  if (!before || !after) return null;
  if (before.status === after.status) return null;

  const reqWord = after.requestType === "buy" ? "buy" : "swap";
  if (after.status === "accepted") {
    await _sendPushToUser(after.fromUserId, {
      title: "Request accepted 🎉",
      body: `${after.toUserName || "They"} accepted your ${reqWord} request. Tap to open the chat.`,
      data: { type: "swap_accepted", chatId: after.chatId || "", requestId: event.params.requestId },
      channelId: "swap_updates",
    });
  } else if (after.status === "declined") {
    await _sendPushToUser(after.fromUserId, {
      title: "Request declined",
      body: `${after.toUserName || "They"} declined your ${reqWord} request.`,
      data: { type: "swap_declined", requestId: event.params.requestId },
      channelId: "swap_updates",
    });
  }
  return null;
});

// ── 4c. Exchange completed / cancelled → other participant(s) ──────────────
exports.onExchangeHistoryCreated = onDocumentCreated("exchangeHistory/{historyId}", async (event) => {
  const data = event.data?.data();
  if (!data) return null;

  const isCancelled = data.status === "cancelled";
  // Auto-cancelled (completedBy: "system") → notify BOTH participants.
  const isAutoCancelled = data.reason === "item_unavailable";
  const recipients = isAutoCancelled
    ? (data.participants || [])
    : (data.participants || []).filter((uid) => uid !== data.completedBy);

  if (recipients.length === 0) return null;

  const title = isAutoCancelled
    ? "Item no longer available"
    : isCancelled
      ? "Swap cancelled"
      : "Exchange completed ✅";
  const body = isAutoCancelled
    ? `"${data.listedProduct?.title || "This item"}" was swapped with someone else, so this request was cancelled.`
    : isCancelled
      ? `Your swap for "${data.listedProduct?.title || "an item"}" was cancelled.`
      : `Your swap for "${data.listedProduct?.title || "an item"}" was marked as completed.`;

  await Promise.all(
    recipients.map((uid) =>
      _sendPushToUser(uid, {
        title,
        body,
        data: {
          type: isAutoCancelled
            ? "swap_item_unavailable"
            : isCancelled
              ? "exchange_cancelled"
              : "exchange_completed",
          historyId: event.params.historyId,
        },
        channelId: "swap_updates",
      })
    )
  );
  return null;
});

// ══════════════════════════════════════════════════════════════════════
// 5. Homepage cleanup on swap completion (server-side because either
//    participant can tap "Successful" but neither owns both listings).
//    Soft-delete (status: 'exchanged') for BOTH sides; auto-cancel every
//    other live request on the same products.
// ══════════════════════════════════════════════════════════════════════
exports.onSwapCompleted = onDocumentUpdated("swapRequests/{requestId}", async (event) => {
  const before = event.data?.before?.data();
  const after = event.data?.after?.data();
  if (!before || !after) return null;
  if (before.status === after.status || after.status !== "completed") return null;

  const requestId = event.params.requestId;

  const productIds = new Set();
  const listedId = after.listedProduct?.id;
  if (listedId) productIds.add(listedId);
  for (const offered of after.offeredProducts || []) {
    if (offered?.id) productIds.add(offered.id);
  }

  if (productIds.size === 0) {
    console.warn(`swapRequests/${requestId} completed with no product ids to mark exchanged`);
    return null;
  }

  // Each listing updated independently so one already-deleted listing can't
  // block marking the others.
  await Promise.all(
    [...productIds].map((productId) =>
      db.collection("UserProductList").doc(productId).update({
        status: "exchanged",
        exchangedAt: FieldValue.serverTimestamp(),
      }).catch((e) => console.warn(`Could not mark UserProductList/${productId} exchanged:`, e.message))
    )
  );
  console.log(`onSwapCompleted ${requestId} productIds:`, [...productIds]);

  // Auto-cancel other pending/accepted requests on the same products.
  try {
    const idsForLookup = [...productIds].slice(0, 10); // array-contains-any cap
    const stale = new Map();
    // array-contains-any can't combine with `in`, so query statuses separately.
    for (const status of ["pending", "accepted"]) {
      const snap = await db
        .collection("swapRequests")
        .where("productIds", "array-contains-any", idsForLookup)
        .where("status", "==", status)
        .get();
      for (const doc of snap.docs) {
        if (doc.id !== requestId) stale.set(doc.id, doc);
      }
    }

    if (stale.size > 0) {
      console.log(`onSwapCompleted ${requestId} auto-cancelling ${stale.size} other request(s):`, [...stale.keys()]);
      const docs = [...stale.values()];
      // 2 writes per doc, batch limit 500 → 200 docs per batch.
      for (let i = 0; i < docs.length; i += 200) {
        const cancelBatch = db.batch();
        for (const doc of docs.slice(i, i + 200)) {
          const d = doc.data();
          cancelBatch.update(doc.ref, {
            status: "cancelled",
            cancelReason: "item_unavailable",
            completedAt: FieldValue.serverTimestamp(),
          });
          cancelBatch.set(db.collection("exchangeHistory").doc(), {
            participants: [d.fromUserId, d.toUserId],
            participantNames: {
              [d.fromUserId]: d.fromUserName || "User",
              [d.toUserId]: d.toUserName || "User",
            },
            requestId: doc.id,
            chatId: d.chatId || null,
            listedProduct: d.listedProduct || {},
            offeredProducts: d.offeredProducts || [],
            status: "cancelled",
            reason: "item_unavailable",
            // Not a real uid — onExchangeHistoryCreated relies on this to
            // notify BOTH participants.
            completedBy: "system",
            completedAt: FieldValue.serverTimestamp(),
          });
        }
        await cancelBatch.commit().catch((err) =>
          console.warn(`Could not auto-cancel stale requests for swapRequests/${requestId}:`, err.message)
        );
      }
    }
  } catch (err) {
    console.error(`onSwapCompleted ${requestId} stale-request cleanup failed:`, err.message);
  }

  return null;
});

// ══════════════════════════════════════════════════════════════════════
// 6. Help query notifications → all admins
// ══════════════════════════════════════════════════════════════════════
exports.onHelpQueryCreated = onDocumentCreated("help_queries/{queryId}", async (event) => {
  const data = event.data?.data();
  if (!data) return null;

  await _notifyAllAdmins({
    title: "New help query",
    body: `${data.userName || "A user"}: ${data.subject || "New support query"}`,
    data: {
      type: "help_query",
      queryId: event.params.queryId,
      category: data.category || "",
    },
    channelId: "help_queries",
  }, "help query");
  return null;
});

// ══════════════════════════════════════════════════════════════════════
// 7. Ad requests: new → all admins; approved/rejected → submitter
// ══════════════════════════════════════════════════════════════════════
exports.onAdRequestCreated = onDocumentCreated(
  "AdRequests/{uid}/ads/{adId}",
  async (event) => {
    const data = event.data?.data();
    if (!data) return null;

    const title    = data.title    || "New ad request";
    const category = data.category || "";

    await _notifyAllAdmins({
      title: "New ad request",
      body: category ? `${title} · ${category}` : title,
      data: {
        type: "ad_request_submitted",
        uid:  event.params.uid,
        adId: event.params.adId,
      },
      channelId: "ad_updates",
    }, "ad request");
    return null;
  }
);

exports.onAdRequestUpdated = onDocumentUpdated(
  "AdRequests/{uid}/ads/{adId}",
  async (event) => {
    const before = event.data?.before?.data();
    const after  = event.data?.after?.data();
    if (!before || !after) return null;

    if (before.status === after.status) return null;
    if (after.status !== "approved" && after.status !== "rejected") return null;

    const title = after.title || "your ad request";
    const approved = after.status === "approved";

    await _sendPushToUser(event.params.uid, {
      title: approved ? "Ad request approved 🎉" : "Ad request rejected",
      body: approved
        ? `Your ad "${title}" has been approved.`
        : `Your ad "${title}" was not approved this time.`,
      data: {
        type: approved ? "ad_request_approved" : "ad_request_rejected",
        adId: event.params.adId,
      },
      channelId: "ad_updates",
    });
    return null;
  }
);

// ══════════════════════════════════════════════════════════════════════
// 8. Suggestions → all admins (suggestions store no userId, so no reply push)
// ══════════════════════════════════════════════════════════════════════
exports.onSuggestionCreated = onDocumentCreated(
  "suggestions/{suggestionId}",
  async (event) => {
    const data = event.data?.data();
    if (!data) return null;

    const rawMessage = String(data.message || "").trim();
    const preview = rawMessage.length > 80
      ? `${rawMessage.slice(0, 80)}…`
      : (rawMessage || "A user submitted a suggestion");

    await _notifyAllAdmins({
      title: "New suggestion",
      body: preview,
      data: {
        type: "new_suggestion",
        suggestionId: event.params.suggestionId,
      },
      channelId: "suggestions",
    }, "suggestion");
    return null;
  }
);