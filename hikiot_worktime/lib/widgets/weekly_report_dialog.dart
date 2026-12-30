import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../models/attendance_anomaly.dart';
import '../models/monthly_report_balance.dart';
import '../services/weekly_report_plan_service.dart';
import '../services/weekly_report_submit_service.dart';
import '../services/work_log_submit_service.dart';
import '../utils/date_helper.dart';
import 'monthly_carryover_banner.dart';

/// 汇总确认列出本次将写入的日期、内容及均衡工时。
class WeeklyReportDialog {
  WeeklyReportDialog._();

  static Future<void> notice(BuildContext context, String message) =>
      showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('本周日报'),
          content: Text(message),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('知道了'),
            ),
          ],
        ),
      );

  /// 批量填本周被未处理问题日期拦截时，列出明细并支持原地纠正或确认。
  static Future<void> showBlockedAnomalies({
    required BuildContext context,
    required String message,
    required List<AttendanceAnomaly> anomalies,
    required Future<void> Function(AttendanceAnomaly anomaly) onCorrect,
    required Future<void> Function(AttendanceAnomaly anomaly) onDismiss,
  }) => showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('请先核对考勤问题日期'),
      scrollable: true,
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(message),
            const SizedBox(height: 12),
            for (final anomaly in anomalies)
              Container(
                key: ValueKey('weekly-anomaly-${anomaly.dateStr}'),
                width: double.infinity,
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  border: Border.all(
                    color: Theme.of(dialogContext).colorScheme.outlineVariant,
                  ),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${anomaly.dateStr} · ${anomaly.headline}',
                      style: Theme.of(dialogContext).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      anomaly.detail,
                      style: Theme.of(dialogContext).textTheme.bodySmall,
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        FilledButton.tonal(
                          onPressed: () async {
                            Navigator.pop(dialogContext);
                            await onCorrect(anomaly);
                          },
                          child: const Text('去纠正工时'),
                        ),
                        TextButton(
                          onPressed: () async {
                            Navigator.pop(dialogContext);
                            await onDismiss(anomaly);
                          },
                          child: const Text('确认如实记录'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext),
          child: const Text('稍后处理'),
        ),
      ],
    ),
  );

  static Future<T> runWithProgress<T>(
    BuildContext context,
    Future<T> Function() run, {
    ValueListenable<String>? status,
  }) async {
    final navigator = Navigator.of(context, rootNavigator: true);
    final route = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: const Text('正在填报周日报'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (status != null) ...[
                ValueListenableBuilder<String>(
                  valueListenable: status,
                  builder: (_, text, _) => Text(text),
                ),
                const SizedBox(height: 12),
              ],
              const LinearProgressIndicator(),
            ],
          ),
        ),
      ),
    );
    // 核对结果写入期间保持模态，避免切页或被月底提醒打断。
    navigator.push(route);
    try {
      return await run();
    } finally {
      if (route.isActive) navigator.removeRoute(route);
    }
  }

  static Future<void> showResult(
    BuildContext context,
    WeeklyReportSubmitOutcome outcome,
  ) => showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(outcome.isComplete ? '周日报填报完成' : '周日报填报已暂停'),
      scrollable: true,
      content: SizedBox(
        width: 420,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (outcome.message case final message?) ...[
              Text(message),
              const SizedBox(height: 12),
            ],
            for (final MapEntry(key: date, value: result)
                in outcome.attempted.entries)
              Text('$date · ${_status(result.status)}'),
            for (final date in outcome.unattemptedDates) Text('$date · 未开始'),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext),
          child: const Text('关闭'),
        ),
      ],
    ),
  );

  static String _status(WorkLogSubmitStatus status) => switch (status) {
    WorkLogSubmitStatus.submitted => '已填报',
    WorkLogSubmitStatus.alreadySubmitted => '华天已有日报',
    WorkLogSubmitStatus.deferred => '结果待核对',
    WorkLogSubmitStatus.failed => '保存失败',
  };

  static Future<bool> confirm({
    required BuildContext context,
    required WeeklyReportPlan plan,
    required Map<String, Map<String, String>> constantsByProject,
  }) async {
    final total = plan.rows.fold(0, (sum, row) => sum + row.suggested);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('核对本周日报'),
        scrollable: true,
        content: SizedBox(
          width: 420,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${DateHelper.formatDate(plan.start)} 至 '
                '${DateHelper.formatDate(plan.end)}',
              ),
              const SizedBox(height: 4),
              Text(
                '${plan.rows.length} 份待填 · 均衡后共 '
                '${MonthlyReportBalance.formatHundredths(total)} 小时',
                style: Theme.of(dialogContext).textTheme.titleSmall,
              ),
              if (plan.excludedTodayReason case final excludedReason?) ...[
                const SizedBox(height: 6),
                Text(
                  excludedReason,
                  style: Theme.of(dialogContext).textTheme.bodySmall?.copyWith(
                    color: Theme.of(dialogContext).colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
              if (plan.carryoverSummaries.isNotEmpty) ...[
                const SizedBox(height: 10),
                if (plan.carryoverSummaries.any((s) => s.exceedsLimit))
                  KeyedSubtree(
                    key: const ValueKey('weekly-report-gap-alert'),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (var i = 0; i < plan.carryoverSummaries.length; i++)
                          Padding(
                            padding: EdgeInsets.only(top: i == 0 ? 0 : 8),
                            child: MonthlyCarryoverBanner(
                              key: ValueKey('weekly-report-carryover-$i'),
                              summary: plan.carryoverSummaries[i],
                              compact: true,
                            ),
                          ),
                      ],
                    ),
                  )
                else
                  for (var i = 0; i < plan.carryoverSummaries.length; i++)
                    Padding(
                      padding: EdgeInsets.only(top: i == 0 ? 0 : 8),
                      child: MonthlyCarryoverBanner(
                        key: ValueKey('weekly-report-carryover-$i'),
                        summary: plan.carryoverSummaries[i],
                        compact: true,
                      ),
                    ),
              ] else if (plan.gapWarnings.isNotEmpty) ...[
                const SizedBox(height: 10),
                Container(
                  key: const ValueKey('weekly-report-gap-alert'),
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: Theme.of(dialogContext).colorScheme.errorContainer,
                    border: Border.all(
                      color: Theme.of(dialogContext).colorScheme.error,
                    ),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final warning in plan.gapWarnings)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 2),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(
                                Icons.warning_amber_rounded,
                                size: 16,
                                color: Theme.of(
                                  dialogContext,
                                ).colorScheme.error,
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  warning,
                                  style: TextStyle(
                                    color: Theme.of(
                                      dialogContext,
                                    ).colorScheme.onErrorContainer,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ],
              for (final row in plan.rows) ...[
                const Divider(height: 24),
                _WeeklyReportPreviewRow(
                  row: row,
                  constants: constantsByProject[row.entry.projectName]!,
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text('确认填报 ${plan.rows.length} 份'),
          ),
        ],
      ),
    );
    return confirmed == true;
  }
}

class _WeeklyReportPreviewRow extends StatelessWidget {
  const _WeeklyReportPreviewRow({required this.row, required this.constants});

  final WeeklyReportRow row;
  final Map<String, String> constants;

  @override
  Widget build(BuildContext context) {
    final entry = row.entry;
    final project = constants['projectName'];
    final auditor = constants['auditorName'];
    final actual = MonthlyReportBalance.formatHundredths(row.actual);
    final suggested = MonthlyReportBalance.formatHundredths(row.suggested);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${entry.date} · ${entry.title}',
          style: Theme.of(context).textTheme.titleSmall,
        ),
        Text('考勤 $actual 小时 → 填报 $suggested 小时'),
        Text(
          '项目 ${project?.isNotEmpty == true ? project : constants['projectId']}',
        ),
        Text(
          '审核人 ${auditor?.isNotEmpty == true ? auditor : constants['auditor']}',
        ),
        Text('${entry.workType} · ${entry.content}'),
      ],
    );
  }
}
