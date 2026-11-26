import 'package:flutter_test/flutter_test.dart';
import 'package:payment_tracker/constants/parser_constants.dart';
import 'package:payment_tracker/models/sms_processing_record.dart';
import 'package:payment_tracker/models/transaction.dart';
import 'package:payment_tracker/services/database_schema.dart';
import 'package:payment_tracker/services/local_storage_service.dart';
import 'package:payment_tracker/services/parser_recheck_service.dart';
import 'package:payment_tracker/services/sms_fingerprint.dart';
import 'package:payment_tracker/services/sms_parser.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' hide Transaction;

const axisBody =
    'Spent INR 2499 \nusing Axis Bank Credit Card no. XX8002 on 21-11-26 '
    '19:29:11 IST at \nNARASIMHA R. \nAvl limit: INR 307501. Not you? SMS '
    'BLOCK 8002 to +919951860002.';
const axisSender = 'AX-AXISBK-S';
final axisDate = DateTime(2026, 11, 21, 19, 29, 11);

void main() {
  group('Available limit is not a payment amount', () {
    test('Axis "Avl limit" card spend is read as one debit', () {
      final tx = SmsParser.parseSync(axisBody, axisSender, axisDate, 'id');
      expect(tx, isNotNull);
      expect(tx!.amount, 2499);
      expect(tx.type, TransactionType.debit);
      expect(tx.merchant, 'NARASIMHA R');
      expect(tx.accountLast4, '8002');
    });

    test('"Avl Lmt" and "Available Lmt" forms are excluded too', () {
      for (final limit in ['Avl Lmt: Rs 85,000.00', 'Available Lmt Rs.85000']) {
        final tx = SmsParser.parseSync(
          'INR 450.00 spent on ICICI Bank Card XX1234 at SWIGGY. $limit',
          'VM-ICICIB',
          axisDate,
          'id',
        );
        expect(tx?.amount, 450, reason: limit);
      }
    });
  });

  group('Re-running updated rules', () {
    late Database db;
    final axisId = SmsFingerprint.of(
      sender: axisSender,
      body: axisBody,
      date: axisDate,
      isSent: false,
    );
    const otpBody = 'Your OTP is 123456. Do not share it.';
    final otpDate = DateTime(2026, 11, 20, 9);
    final otpId = SmsFingerprint.of(
      sender: axisSender,
      body: otpBody,
      date: otpDate,
      isSent: false,
    );

    Future<void> saveOldOutcome(SmsProcessingRecord record) async {
      await db.insert('sms_processing', {
        ...record.toMap(),
        'parser_version': kSmsParserVersion - 1,
      });
      await db.insert('processed_sms', {
        'sms_id': record.smsId,
        'processed_at': 0,
        'is_transaction': record.outcome == SmsProcessingOutcome.transaction
            ? 1
            : 0,
      });
    }

    ParserRecheckService service() => ParserRecheckService(
      loadMessages: () async => [
        RecheckSms(
          sender: axisSender,
          body: axisBody,
          date: axisDate,
          isSent: false,
        ),
        RecheckSms(
          sender: axisSender,
          body: otpBody,
          date: otpDate,
          isSent: false,
        ),
      ],
    );

    setUpAll(sqfliteFfiInit);
    setUp(() async {
      db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: 1,
          onConfigure: (db) => db.execute('PRAGMA foreign_keys = ON'),
          onCreate: DatabaseSchema.create,
        ),
      );
      LocalStorageService.useDatabaseForTesting(db);
      await saveOldOutcome(
        SmsProcessingRecord(
          smsId: axisId,
          sender: axisSender,
          date: axisDate,
          outcome: SmsProcessingOutcome.skipped,
          reason: 'amount_not_found',
          folder: 'inbox',
          rawMessage: axisBody,
        ),
      );
      await saveOldOutcome(
        SmsProcessingRecord(
          smsId: otpId,
          sender: axisSender,
          date: otpDate,
          outcome: SmsProcessingOutcome.skipped,
          reason: 'security_message',
          folder: 'inbox',
        ),
      );
    });
    tearDown(() async {
      await LocalStorageService.close();
      SmsParser.clearSenderMappingCache();
    });

    test('shows only the outcomes that change and writes nothing', () async {
      expect(await ParserRecheckService.hasOutdatedOutcomes(), isTrue);
      final result = await service().compare();

      expect(result.checked, 2);
      expect(result.unchanged, 1);
      expect(result.changes, hasLength(1));
      final change = result.changes.single;
      expect(change.kind, ParserChangeKind.newTransaction);
      expect(change.before, 'Skipped (amount_not_found)');
      expect(change.after, contains('₹2499.00'));
      expect(await LocalStorageService.getAllTransactions(), isEmpty);
      // The unchanged OTP is settled; the Axis change still waits for the user.
      expect(await LocalStorageService.countOutdatedScanRecords(), 1);
    });

    test('accepting adds the transaction and settles the outcome', () async {
      final change = (await service().compare()).changes.single;
      await ParserRecheckService.accept(change);

      final saved = await LocalStorageService.getAllTransactions();
      expect(saved.single.id, axisId);
      expect(saved.single.amount, 2499);
      expect(await LocalStorageService.countOutdatedScanRecords(), 0);
      final row = (await db.query(
        'sms_processing',
        where: 'sms_id = ?',
        whereArgs: [axisId],
      )).single;
      expect(row['outcome'], 'transaction');
      expect(row['raw_message'], isNull);
      expect(await ParserRecheckService.hasOutdatedOutcomes(), isFalse);
    });

    test('keeping leaves the data as it was and stops asking', () async {
      final change = (await service().compare()).changes.single;
      await ParserRecheckService.keep(change);

      expect(await LocalStorageService.getAllTransactions(), isEmpty);
      expect(await ParserRecheckService.hasOutdatedOutcomes(), isFalse);
      final row = (await db.query(
        'sms_processing',
        where: 'sms_id = ?',
        whereArgs: [axisId],
      )).single;
      expect(row['outcome'], 'skipped');
    });

    test('a saved transaction with a different amount is offered', () async {
      await db.delete(
        'sms_processing',
        where: 'sms_id = ?',
        whereArgs: [axisId],
      );
      await db.delete(
        'processed_sms',
        where: 'sms_id = ?',
        whereArgs: [axisId],
      );
      await LocalStorageService.saveTransactions([
        Transaction(
          id: axisId,
          amount: 307501,
          type: TransactionType.debit,
          source: PaymentSource.card,
          sender: 'AXISBK-S',
          date: axisDate,
          rawMessage: axisBody,
          note: 'keep me',
        ),
      ]);
      await saveOldOutcome(
        SmsProcessingRecord(
          smsId: axisId,
          sender: axisSender,
          date: axisDate,
          outcome: SmsProcessingOutcome.transaction,
          reason: 'parsed',
          folder: 'inbox',
        ),
      );

      final change = (await service().compare()).changes.single;
      expect(change.kind, ParserChangeKind.detailsChanged);
      await ParserRecheckService.accept(change);

      final saved = (await LocalStorageService.getAllTransactions()).single;
      expect(saved.amount, 2499);
      expect(saved.note, 'keep me');
      expect(await ParserRecheckService.hasOutdatedOutcomes(), isFalse);
    });

    test(
      'messages missing from the phone are settled without a change',
      () async {
        final result = await ParserRecheckService(
          loadMessages: () async => [],
        ).compare();
        expect(result.notOnDevice, 2);
        expect(result.changes, isEmpty);
        expect(await ParserRecheckService.hasOutdatedOutcomes(), isFalse);
      },
    );
  });
}
