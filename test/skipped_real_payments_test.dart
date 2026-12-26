import 'package:flutter_test/flutter_test.dart';
import 'package:payment_tracker/models/sms_processing_record.dart';
import 'package:payment_tracker/models/transaction.dart';
import 'package:payment_tracker/services/sms_processing_service.dart';

// Every message here is made up. None is copied from a real bank SMS.
void main() {
  Future<SmsProcessingResult> process(String body) =>
      SmsProcessingService().process(
        id: 'sms-${body.hashCode}',
        sender: 'VM-HDFCBK',
        body: body,
        date: DateTime(2026, 12, 1, 10),
      );

  // Each completed payment is paired with an extra sentence that contains a
  // word the parser treats as "not completed".
  const completed = [
    (
      word: 'due',
      type: TransactionType.debit,
      payment: 'Rs.500 debited from a/c XX1234 for card bill.',
      extra: ' Next payment due on 05-Jan-27.',
    ),
    (
      word: 'pending',
      type: TransactionType.credit,
      payment: 'Rs.500 credited to a/c XX1234 by NEFT.',
      extra: ' KYC update pending, visit your branch.',
    ),
    (
      word: 'will be',
      type: TransactionType.debit,
      payment: 'Rs.500 spent on card XX1234 at SHOP.',
      extra: ' Reward points will be added in 2 days.',
    ),
  ];

  group('Completed payments', () {
    for (final c in completed) {
      test('control: recorded without "${c.word}"', () async {
        final result = await process(c.payment);
        expect(result.transaction?.amount, 500);
        expect(result.transaction?.type, c.type);
      });

      test('recorded when a side note says "${c.word}"', () async {
        final result = await process('${c.payment}${c.extra}');
        expect(
          result.transaction?.amount,
          500,
          reason:
              'outcome=${result.record.outcome.name}, '
              'reason=${result.record.reason}, '
              'review=${result.review != null}, '
              'body kept=${result.record.rawMessage != null}',
        );
        expect(result.transaction?.type, c.type);
      });
    }
  });

  test('a later amount is not mixed into this payment', () async {
    final result = await process(
      'Rs.500 debited from a/c XX1234 at SHOP. Rs.700 will be debited on '
      '05-Jan-27.',
    );
    expect(result.transaction?.amount, 500);
    expect(result.transaction?.type, TransactionType.debit);
    expect(result.transaction?.accountLast4, '1234');
  });

  test('multi-line alerts are split by line', () async {
    final result = await process(
      'Sent Rs.500.00\nFrom HDFC Bank A/C *1234\nTo SHOP\nOn 01/12/26\n'
      'Your KYC is due',
    );
    expect(result.transaction?.amount, 500);
    expect(result.transaction?.merchant, 'SHOP');
  });

  test('an unclear direction still goes to review', () async {
    final result = await process(
      'Rs.500 debited from a/c XX1234 and credited to a/c XX5678. '
      'Next payment due on 05-Jan-27.',
    );
    expect(result.transaction, isNull);
    expect(result.review?.amount, 500);
  });

  group('Payments that have not happened stay skipped', () {
    for (final body in [
      'Rs.500 is due on your card XX1234 on 05-Jan-27.',
      'Your payment of Rs.500 from a/c XX1234 is pending.',
      'Rs.500 will be debited from a/c XX1234 on 05-Jan-27.',
      'Rs. 500 will be debited from a/c no. XX1234 on 05-Jan-27.',
      'Payment of Rs.500 is scheduled from a/c XX1234.',
      // The later sentence is about the same payment.
      'Rs.500 debited from a/c XX1234. Your transaction is pending.',
      'Rs.500 debited from a/c XX1234. Status: pending.',
      'Rs.500 debited from a/c XX1234. It will be reversed in 3 days.',
      'Rs.500 debited from a/c XX1234. Transaction failed. '
          'Amount will be refunded.',
      // Bills, offers and reminders use payment words too.
      'You have received a bill of Rs.500 on a/c XX1234. Due on 05-Jan-27.',
      'Card XX1234 statement: Rs.500 spent. Payment due on 05-Jan-27.',
      'Last payment of Rs.500 received on card XX1234. Next due 05-Jan-27.',
      'Rs.500 not paid on card XX1234. Due date 05-Jan-27.',
      'Minimum Rs.500 to be paid on card XX1234. Due date 05-Jan-27.',
      'Spend on card XX1234 and get Rs.500 credited. Offer will be live soon.',
    ]) {
      test(body, () async {
        final result = await process(body);
        expect(result.transaction, isNull);
        expect(result.review, isNull);
        expect(result.record.outcome, SmsProcessingOutcome.skipped);
      });
    }
  });
}
