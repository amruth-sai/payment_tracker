import '../models/sms_processing_record.dart';
import '../models/transaction.dart';
import '../models/transaction_review.dart';
import 'local_storage_service.dart';
import 'sms_fingerprint.dart';
import 'sms_processing_service.dart';
import 'sms_reader.dart';

/// One message as read from the device, independent of the SMS plugin.
class RecheckSms {
  const RecheckSms({
    required this.sender,
    required this.body,
    required this.date,
    required this.isSent,
  });

  final String sender;
  final String body;
  final DateTime date;
  final bool isSent;
}

typedef RecheckSmsLoader = Future<List<RecheckSms>> Function();

enum ParserChangeKind {
  /// Previously skipped; the current rules read a transaction.
  newTransaction,

  /// Previously skipped; the current rules find an amount but no direction.
  newReview,

  /// Previously waiting in the review inbox; the current rules read a direction.
  reviewNowTransaction,

  /// Previously a transaction; the current rules read a different amount or
  /// direction.
  detailsChanged,

  /// Previously a transaction; the current rules no longer read a payment.
  noLongerTransaction,
}

/// A difference between a saved outcome and what the current rules produce.
/// Nothing is written until the user accepts or keeps it.
class ParserChange {
  const ParserChange({
    required this.kind,
    required this.previous,
    required this.current,
    required this.body,
    this.savedTransaction,
  });

  final ParserChangeKind kind;
  final SmsProcessingRecord previous;
  final SmsProcessingResult current;
  final String body;
  final Transaction? savedTransaction;

  String get smsId => previous.smsId;
}

class ParserRecheckResult {
  const ParserRecheckResult({
    required this.checked,
    required this.unchanged,
    required this.notOnDevice,
    required this.changes,
  });

  final int checked;
  final int unchanged;
  final int notOnDevice;
  final List<ParserChange> changes;
}

/// Re-runs the current SMS rules on messages scanned by older rules and
/// reports only the outcomes that would change.
class ParserRecheckService {
  ParserRecheckService({RecheckSmsLoader? loadMessages})
    : _loadMessages = loadMessages ?? _readDevice;

  final RecheckSmsLoader _loadMessages;

  static Future<List<RecheckSms>> _readDevice() async {
    final messages = await SmsReader().read();
    return [
      for (final item in messages)
        if (item.message.address != null &&
            item.message.body != null &&
            item.message.date != null)
          RecheckSms(
            sender: item.message.address!,
            body: item.message.body!,
            date: DateTime.fromMillisecondsSinceEpoch(item.message.date!),
            isSent: item.isSent,
          ),
    ];
  }

  static Future<bool> hasOutdatedOutcomes() async =>
      await LocalStorageService.countOutdatedScanRecords() > 0;

  /// Compares outdated outcomes with the current rules. Outcomes that do not
  /// change, and outcomes whose SMS is no longer on the device, are marked as
  /// checked so they are not offered again. Changes are left for the user.
  Future<ParserRecheckResult> compare() async {
    final outdated = {
      for (final record in await LocalStorageService.getOutdatedScanRecords())
        record.smsId: record,
    };
    if (outdated.isEmpty) {
      return const ParserRecheckResult(
        checked: 0,
        unchanged: 0,
        notOnDevice: 0,
        changes: [],
      );
    }

    final processor = SmsProcessingService(
      merchantRules: await LocalStorageService.getMerchantRules(
        enabledOnly: true,
      ),
    );
    final savedTransactions = await LocalStorageService.getTransactionsByIds(
      outdated.values
          .where((r) => r.outcome == SmsProcessingOutcome.transaction)
          .map((r) => r.smsId),
    );

    final changes = <ParserChange>[];
    final unchangedIds = <String>[];
    final seen = <String>{};

    for (final sms in await _loadMessages()) {
      final id = SmsFingerprint.of(
        sender: sms.sender,
        body: sms.body,
        date: sms.date,
        isSent: sms.isSent,
      );
      final previous = outdated[id];
      if (previous == null || !seen.add(id)) continue;

      final current = await processor.process(
        id: id,
        sender: sms.sender,
        body: sms.body,
        date: sms.date,
        isSent: sms.isSent,
      );
      final kind = _classify(previous, current, savedTransactions[id]);
      if (kind == null) {
        unchangedIds.add(id);
      } else {
        changes.add(
          ParserChange(
            kind: kind,
            previous: previous,
            current: current,
            body: sms.body,
            savedTransaction: savedTransactions[id],
          ),
        );
      }
    }

    final missing = outdated.keys.where((id) => !seen.contains(id)).toList();
    await LocalStorageService.markScanRecordsCurrent([
      ...unchangedIds,
      ...missing,
    ]);

    changes.sort((a, b) => b.previous.date.compareTo(a.previous.date));
    return ParserRecheckResult(
      checked: seen.length,
      unchanged: unchangedIds.length,
      notOnDevice: missing.length,
      changes: changes,
    );
  }

  static ParserChangeKind? _classify(
    SmsProcessingRecord previous,
    SmsProcessingResult current,
    Transaction? saved,
  ) {
    final now = current.record.outcome;
    switch (previous.outcome) {
      case SmsProcessingOutcome.skipped:
        if (now == SmsProcessingOutcome.transaction) {
          return ParserChangeKind.newTransaction;
        }
        if (now == SmsProcessingOutcome.needsReview) {
          return ParserChangeKind.newReview;
        }
        return null;
      case SmsProcessingOutcome.needsReview:
        return now == SmsProcessingOutcome.transaction
            ? ParserChangeKind.reviewNowTransaction
            : null;
      case SmsProcessingOutcome.transaction:
        // A user-confirmed or user-edited transaction is the user's decision.
        if (saved == null ||
            saved.isUserCorrected ||
            previous.reason == 'confirmed_by_user') {
          return null;
        }
        if (now != SmsProcessingOutcome.transaction) {
          return saved.isIgnored ? null : ParserChangeKind.noLongerTransaction;
        }
        final parsed = current.transaction!;
        if (parsed.amount != saved.amount || parsed.type != saved.type) {
          return ParserChangeKind.detailsChanged;
        }
        return null;
    }
  }

  /// Applies the current rules' outcome for one change.
  static Future<void> accept(ParserChange change) async {
    switch (change.kind) {
      case ParserChangeKind.newTransaction:
      case ParserChangeKind.reviewNowTransaction:
        await LocalStorageService.acceptParserTransaction(
          change.current.transaction!,
          change.current.record,
        );
      case ParserChangeKind.newReview:
        await LocalStorageService.acceptParserReview(
          change.current.review!,
          change.current.record,
        );
      case ParserChangeKind.detailsChanged:
        final parsed = change.current.transaction!;
        await LocalStorageService.applyParserTransactionDetails(
          change.smsId,
          parsed.amount,
          parsed.type,
        );
      case ParserChangeKind.noLongerTransaction:
        await LocalStorageService.ignoreParserTransaction(change.smsId);
    }
  }

  /// Keeps the saved outcome and stops offering this change.
  static Future<void> keep(ParserChange change) =>
      LocalStorageService.markScanRecordsCurrent([change.smsId]);
}

extension ParserChangeText on ParserChange {
  String get title => switch (kind) {
    ParserChangeKind.newTransaction => 'New transaction found',
    ParserChangeKind.newReview => 'Now goes to the review inbox',
    ParserChangeKind.reviewNowTransaction => 'Review item can be confirmed',
    ParserChangeKind.detailsChanged => 'Amount or direction changed',
    ParserChangeKind.noLongerTransaction => 'No longer read as a payment',
  };

  String get acceptLabel => switch (kind) {
    ParserChangeKind.newTransaction => 'Add transaction',
    ParserChangeKind.newReview => 'Send to review',
    ParserChangeKind.reviewNowTransaction => 'Add transaction',
    ParserChangeKind.detailsChanged => 'Apply new values',
    ParserChangeKind.noLongerTransaction => 'Ignore transaction',
  };

  /// "Before" description from the saved outcome.
  String get before => switch (previous.outcome) {
    SmsProcessingOutcome.skipped => 'Skipped (${previous.reason})',
    SmsProcessingOutcome.needsReview => 'In review inbox',
    SmsProcessingOutcome.transaction =>
      savedTransaction == null ? 'Transaction' : _describe(savedTransaction!),
  };

  /// "After" description from the current rules.
  String get after {
    final tx = current.transaction;
    if (tx != null) return _describe(tx);
    final TransactionReview? review = current.review;
    if (review != null) {
      return '₹${review.amount.toStringAsFixed(2)}, direction unclear';
    }
    return 'Skipped (${current.record.reason})';
  }

  static String _describe(Transaction tx) {
    final direction = tx.isDebit ? 'Debit' : 'Credit';
    final merchant = tx.merchant == null ? '' : ' · ${tx.merchant}';
    return '$direction ₹${tx.amount.toStringAsFixed(2)}$merchant';
  }
}
