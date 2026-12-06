import 'package:flutter/material.dart';

import '../../data/models.dart';
import '../../theme/tokens.dart';
import '../../utils/dates.dart';

/// "Today", "This week", "1 Nov – 30 Nov" … the name of a History range.
String historyRangeLabel(HistoryRange range, {DateTime? now}) =>
    switch (range) {
      PresetRange(preset: HistoryPreset.today) => 'Today',
      PresetRange(preset: HistoryPreset.yesterday) => 'Yesterday',
      PresetRange(preset: HistoryPreset.thisWeek) => 'This week',
      PresetRange(preset: HistoryPreset.thisMonth) => 'This month',
      PresetRange(preset: HistoryPreset.allTime) => 'All time',
      CustomRange(:final first, :final last) =>
        first == last
            ? formatShortDate(first, now: now)
            : '${formatShortDate(first, now: now)} – '
                  '${formatShortDate(last, now: now)}',
    };

/// Asks which dates History should show. Null when dismissed.
Future<HistoryRange?> showHistoryDatesSheet(
  BuildContext context,
  HistoryRange current,
) {
  return showModalBottomSheet<HistoryRange>(
    context: context,
    isScrollControlled: true,
    backgroundColor: AppColors.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    builder: (_) => _DatesSheet(current: current),
  );
}

class _DatesSheet extends StatelessWidget {
  const _DatesSheet({required this.current});

  final HistoryRange current;

  static const _presets = [
    (HistoryPreset.today, null),
    (HistoryPreset.yesterday, null),
    // Said plainly: these are Reports' periods, counted back from now,
    // so their first day is only partly included.
    (HistoryPreset.thisWeek, 'Last 7 days, as on Reports'),
    (HistoryPreset.thisMonth, 'Last 30 days, as on Reports'),
    (HistoryPreset.allTime, null),
  ];

  Future<void> _pickCustom(BuildContext context) async {
    final now = DateTime.now();
    final current = this.current;
    final picked = await showDateRangePicker(
      context: context,
      firstDate: DateTime(2000),
      lastDate: now,
      currentDate: now,
      initialDateRange: current is CustomRange
          ? DateTimeRange(start: current.first, end: current.last)
          : null,
      helpText: 'Choose dates',
      // Calendar mode uses saveText, typing mode confirmText: set both, or
      // typing mode says "OK".
      saveText: 'Show',
      confirmText: 'Show',
    );
    if (picked == null || !context.mounted) return;
    Navigator.of(context).pop(CustomRange(picked.start, picked.end));
  }

  @override
  Widget build(BuildContext context) {
    final current = this.current;
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.only(bottom: AppShape.gapSm),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SizedBox(height: AppShape.gapMd),
            Center(
              child: Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: AppColors.divider,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppShape.screenPadding,
                AppShape.gapLg,
                AppShape.screenPadding,
                AppShape.gapSm,
              ),
              child: Semantics(
                header: true,
                child: Text('Show dates', style: AppText.screenTitle),
              ),
            ),
            for (final (preset, note) in _presets)
              _Choice(
                label: historyRangeLabel(PresetRange(preset)),
                note: note,
                selected: current == PresetRange(preset),
                onTap: () => Navigator.of(context).pop(PresetRange(preset)),
              ),
            _Choice(
              label: 'Custom range…',
              note: current is CustomRange
                  ? historyRangeLabel(current)
                  : 'Pick a first and last day',
              selected: current is CustomRange,
              onTap: () => _pickCustom(context),
            ),
          ],
        ),
      ),
    );
  }
}

class _Choice extends StatelessWidget {
  const _Choice({
    required this.label,
    required this.selected,
    required this.onTap,
    this.note,
  });

  final String label;
  final String? note;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      selected: selected,
      child: ListTile(
        onTap: onTap,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: AppShape.screenPadding,
        ),
        minVerticalPadding: AppShape.gapSm,
        title: Text(
          label,
          style: AppText.style(
            selected ? FontWeight.w800 : FontWeight.w600,
            15,
            AppColors.textPrimary,
          ),
        ),
        subtitle: note == null ? null : Text(note!, style: AppText.cardMeta),
        trailing: selected
            ? const Icon(
                Icons.check_rounded,
                size: 20,
                color: AppColors.textPrimary,
              )
            : null,
      ),
    );
  }
}
