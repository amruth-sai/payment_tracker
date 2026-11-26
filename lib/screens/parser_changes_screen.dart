import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import '../services/parser_recheck_service.dart';

/// Shows what the current SMS rules would change in saved outcomes and lets
/// the user accept or keep each change. Nothing changes without a tap.
class ParserChangesScreen extends StatefulWidget {
  const ParserChangesScreen({super.key, this.service});

  final ParserRecheckService? service;

  @override
  State<ParserChangesScreen> createState() => _ParserChangesScreenState();
}

class _ParserChangesScreenState extends State<ParserChangesScreen> {
  late final ParserRecheckService _service =
      widget.service ?? ParserRecheckService();
  ParserRecheckResult? _result;
  List<ParserChange> _pending = [];
  Object? _error;
  final _busy = <String>{};
  int _accepted = 0;
  int _kept = 0;

  @override
  void initState() {
    super.initState();
    _run();
  }

  Future<void> _run() async {
    setState(() {
      _error = null;
      _result = null;
    });
    try {
      final result = await _service.compare();
      if (!mounted) return;
      setState(() {
        _result = result;
        _pending = [...result.changes];
      });
    } catch (error) {
      if (mounted) setState(() => _error = error);
    }
  }

  Future<void> _decide(ParserChange change, {required bool accept}) async {
    setState(() => _busy.add(change.smsId));
    try {
      if (accept) {
        await ParserRecheckService.accept(change);
      } else {
        await ParserRecheckService.keep(change);
      }
      if (!mounted) return;
      setState(() {
        _pending.remove(change);
        accept ? _accepted++ : _kept++;
      });
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Could not save this change. Try again.'),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy.remove(change.smsId));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Rule update changes')),
      body: _body(context),
    );
  }

  Widget _body(BuildContext context) {
    if (_error != null) {
      return _Message(
        icon: Icons.error_outline,
        text: 'Could not re-run the rules on your messages.',
        action: FilledButton(onPressed: _run, child: const Text('Try again')),
      );
    }
    final result = _result;
    if (result == null) {
      return const _Message(
        icon: Icons.manage_search,
        text: 'Re-running the updated rules on your saved messages…',
        action: CircularProgressIndicator(),
      );
    }
    final summary = Card(
      margin: const EdgeInsets.fromLTRB(16, 16, 16, 8),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Text(
          'Checked ${result.checked} messages with the updated rules. '
          '${result.changes.length} would change'
          '${result.notOnDevice > 0 ? ', ${result.notOnDevice} are no longer on this phone' : ''}. '
          'Choose what to do with each change below.'
          '${_accepted + _kept > 0 ? '\n\nAccepted $_accepted · Kept $_kept' : ''}',
        ),
      ),
    );
    if (_pending.isEmpty) {
      return ListView(
        children: [
          summary,
          _Message(
            icon: Icons.check_circle_outline,
            text: result.changes.isEmpty
                ? 'No differences. Your saved data already matches the updated rules.'
                : 'All changes handled.',
            action: FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Done'),
            ),
          ),
        ],
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 24),
      itemCount: _pending.length + 1,
      itemBuilder: (context, index) {
        if (index == 0) return summary;
        final change = _pending[index - 1];
        return _ChangeCard(
          key: ValueKey(change.smsId),
          change: change,
          busy: _busy.contains(change.smsId),
          onAccept: () => _decide(change, accept: true),
          onKeep: () => _decide(change, accept: false),
        );
      },
    );
  }
}

class _ChangeCard extends StatelessWidget {
  const _ChangeCard({
    super.key,
    required this.change,
    required this.busy,
    required this.onAccept,
    required this.onKeep,
  });

  final ParserChange change;
  final bool busy;
  final VoidCallback onAccept;
  final VoidCallback onKeep;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final date = DateFormat('d MMM yyyy, h:mm a').format(change.previous.date);
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(change.title, style: theme.textTheme.titleSmall),
            const SizedBox(height: 2),
            Text(
              '${change.previous.sender} · $date',
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 10),
            _Row(label: 'Before', value: change.before),
            _Row(label: 'After', value: change.after, emphasize: true),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const Text('Message'),
              children: [
                Align(
                  alignment: Alignment.centerLeft,
                  child: SelectableText(change.body),
                ),
                const SizedBox(height: 8),
              ],
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: busy ? null : onKeep,
                  child: const Text('Keep as is'),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: busy ? null : onAccept,
                  child: Text(change.acceptLabel),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _Row extends StatelessWidget {
  const _Row({
    required this.label,
    required this.value,
    this.emphasize = false,
  });

  final String label;
  final String value;
  final bool emphasize;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 56,
            child: Text(label, style: theme.textTheme.labelMedium),
          ),
          Expanded(
            child: Text(
              value,
              style: emphasize
                  ? theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: theme.colorScheme.primary,
                    )
                  : theme.textTheme.bodyMedium,
            ),
          ),
        ],
      ),
    );
  }
}

class _Message extends StatelessWidget {
  const _Message({
    required this.icon,
    required this.text,
    required this.action,
  });

  final IconData icon;
  final String text;
  final Widget action;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 48),
            const SizedBox(height: 16),
            Text(text, textAlign: TextAlign.center),
            const SizedBox(height: 16),
            action,
          ],
        ),
      ),
    );
  }
}
