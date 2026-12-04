import 'package:flutter/material.dart';

import '../theme/tokens.dart';

/// The "Export report" sheet: PDF or CSV. Shared by Reports and History so
/// the two cannot drift apart.
///
/// Each choice closes the sheet first, then runs.
void showExportSheet(
  BuildContext context, {
  required VoidCallback onPdf,
  required VoidCallback onCsv,
}) {
  showModalBottomSheet<void>(
    context: context,
    backgroundColor: AppColors.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    builder: (sheetContext) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 18, 20, 8),
            child: Text('Export report', style: AppText.screenTitle),
          ),
          ListTile(
            leading: const Icon(
              Icons.picture_as_pdf_rounded,
              color: AppColors.negative,
            ),
            title: Text(
              'PDF report',
              style: AppText.style(FontWeight.w700, 14, AppColors.textPrimary),
            ),
            onTap: () {
              Navigator.of(sheetContext).pop();
              onPdf();
            },
          ),
          ListTile(
            leading: const Icon(
              Icons.table_chart_rounded,
              color: AppColors.positive,
            ),
            title: Text(
              'CSV spreadsheet',
              style: AppText.style(FontWeight.w700, 14, AppColors.textPrimary),
            ),
            onTap: () {
              Navigator.of(sheetContext).pop();
              onCsv();
            },
          ),
          const SizedBox(height: AppShape.gapSm),
        ],
      ),
    ),
  );
}
