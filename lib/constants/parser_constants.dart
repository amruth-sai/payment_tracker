/// Version of the local SMS rules. Each scan outcome stores the version that
/// produced it, so the app can offer to compare older outcomes after a change.
///
/// Bump this whenever a change to the SMS parser or processing rules can give
/// a different outcome for a message that was already scanned.
///
/// 2: amounts after "Avl limit" / "Avl Lmt" are no longer read as payments.
/// 3: a completed payment is kept when a separate sentence says "due",
/// "pending" or "will be".
const int kSmsParserVersion = 3;
