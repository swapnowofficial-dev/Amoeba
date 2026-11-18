import 'package:flutter/material.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Extra offer — an OPTIONAL sweetener the requester can attach to a swap
// request, shown to the other user on the Swap Requests screen and in the chat
// banner so they understand the full offer before accepting.
//
// Stored on the swapRequests doc (and copied into the chat's `intent` on
// accept) as a small map. The key is OMITTED entirely when there is no extra
// offer — never written as null (the Firestore rules treat "key present" as
// "must be a valid extra offer"):
//
//   { 'type': 'product', 'message': '<=200 chars' }
//       → the requester is also adding a SECOND product. That product is the
//         second entry in `offeredProducts`, so it is listed with the rest of
//         the offer; this map only labels it as the "extra" one.
//
//   { 'type': 'cash', 'amount': 500, 'message': '<=200 chars' }
//       → the requester will pay this many rupees on top of their product.
//         This is a declared offer between the two users: the app does NOT
//         collect or move this money (same as buy requests).
//
// The caps below must match the Firestore rules (swapRequests create rule).
// ─────────────────────────────────────────────────────────────────────────────

const int kExtraOfferMaxAmount = 9999999; // ₹ — rules: amount <= 9999999
const int kExtraOfferMaxMessage = 200;    // chars — rules: size() <= 200

/// ₹ with Indian digit grouping: 500 → ₹500, 12345 → ₹12,345,
/// 1500000 → ₹15,00,000.
String formatInr(int n) {
  final s = n.abs().toString();
  final sign = n < 0 ? '-' : '';
  if (s.length <= 3) return '$sign₹$s';
  final last3 = s.substring(s.length - 3);
  var rest = s.substring(0, s.length - 3);
  final groups = <String>[];
  while (rest.length > 2) {
    groups.insert(0, rest.substring(rest.length - 2));
    rest = rest.substring(0, rest.length - 2);
  }
  if (rest.isNotEmpty) groups.insert(0, rest);
  return '$sign₹${groups.join(',')},$last3';
}

/// Safely reads an `extraOffer` from Firestore data. Returns null when there
/// is none OR it's malformed, so callers can just `if (extra != null)`.
Map<String, dynamic>? readExtraOffer(dynamic raw) {
  if (raw is! Map) return null;
  final m = Map<String, dynamic>.from(raw);
  final type = m['type'];
  if (type == 'cash') {
    final a = m['amount'];
    if (a is! num || a <= 0) return null;
    return m;
  }
  if (type == 'product') return m;
  return null;
}

/// The tinted "extra offer" box. [extra] must come from [readExtraOffer].
class ExtraOfferBox extends StatelessWidget {
  final Map<String, dynamic> extra;
  final Color color;

  /// Smaller paddings/fonts for the chat banner.
  final bool compact;

  const ExtraOfferBox({
    super.key,
    required this.extra,
    this.color = const Color(0xFFE65100), // warm orange: stands out from the purple/teal
    this.compact = false,
  });

  @override
  Widget build(BuildContext context) {
    final isCash = extra['type'] == 'cash';
    final amount = (extra['amount'] as num?)?.toInt() ?? 0;
    final message = ((extra['message'] as String?) ?? '').trim();

    final title = isCash
        ? 'Also offering ${formatInr(amount)} extra'
        : 'Also adding another product';
    final subtitle = isCash
        ? 'Paid on top of their product — agree how in chat'
        : 'The second product is listed in the offer above';

    return Container(
      width: double.infinity,
      padding: EdgeInsets.all(compact ? 8 : 12),
      decoration: BoxDecoration(
        color: color.withOpacity(0.07),
        borderRadius: BorderRadius.circular(compact ? 10 : 14),
        border: Border.all(color: color.withOpacity(0.25)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: EdgeInsets.all(compact ? 5 : 7),
                decoration: BoxDecoration(
                  color: color.withOpacity(0.14),
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  isCash ? Icons.currency_rupee_rounded : Icons.add_box_outlined,
                  size: compact ? 14 : 16,
                  color: color,
                ),
              ),
              SizedBox(width: compact ? 8 : 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title,
                        style: TextStyle(
                            fontSize: compact ? 12 : 13.5,
                            fontWeight: FontWeight.w700,
                            color: color)),
                    if (!compact)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(subtitle,
                            style: const TextStyle(
                                fontSize: 11.5, color: Color(0xFF777788))),
                      ),
                  ],
                ),
              ),
            ],
          ),
          if (message.isNotEmpty) ...[
            SizedBox(height: compact ? 6 : 8),
            Text(
              '“$message”',
              maxLines: compact ? 3 : null,
              overflow: compact ? TextOverflow.ellipsis : null,
              style: TextStyle(
                fontSize: compact ? 12 : 13,
                height: 1.35,
                fontStyle: FontStyle.italic,
                color: const Color(0xFF1A1A2E),
              ),
            ),
          ],
        ],
      ),
    );
  }
}