import 'dart:async';

import 'package:flutter/material.dart';

import '../models/attendance_anomaly.dart';
import '../models/today_wrap_up.dart';
import '../services/xiao_cai_controller.dart';
import '../utils/date_helper.dart';
import '../utils/haptic_utils.dart';
import '../utils/work_log_csv_parser.dart';
import '../utils/work_time_calculator.dart';
import '../utils/xiao_cai_mood.dart';
import 'attendance_anomaly_banner.dart';
import 'xiao_cai_mascot.dart';

/// 工作台只展示页面已确认的数据，操作仍交由原页面处理。
class IosWorkbench extends StatelessWidget {
  const IosWorkbench({
    super.key,
    required this.selectedDate,
    required this.hours,
    required this.onRefresh,
    required this.onSelectDate,
    required this.onAction,
    required this.onEditAttendance,
    this.onCorrectDuration,
    this.onDismissAnomaly,
    this.monthHours,
    this.attendanceData,
    this.effectiveCheckIn,
    this.effectiveCheckOut,
    this.hasManualCorrection = false,
    this.anomaly,
    this.summary,
    this.entry,
    this.updatedAt,
    this.clock,
    this.isRefreshing = false,
    this.loadFailed = false,
    this.attendanceFailed = false,
    this.dayType,
    this.xiaoCaiController,
  });

  final DateTime selectedDate;
  final double hours;
  final double? monthHours;
  final Map<String, dynamic>? attendanceData;
  final String? effectiveCheckIn;
  final String? effectiveCheckOut;
  final bool hasManualCorrection;
  final AttendanceAnomaly? anomaly;
  final TodayWrapUpSummary? summary;
  final WorkLogEntry? entry;
  final DateTime? updatedAt;
  final DateTime Function()? clock;
  final bool isRefreshing;
  final bool loadFailed;
  final bool attendanceFailed;
  final String? dayType;
  final XiaoCaiController? xiaoCaiController;
  final VoidCallback onRefresh;
  final ValueChanged<DateTime> onSelectDate;
  final ValueChanged<TodayWrapUpAction> onAction;
  final VoidCallback onEditAttendance;
  final VoidCallback? onCorrectDuration;
  final VoidCallback? onDismissAnomaly;

  String _time(Object? value) =>
      value is String && value.trim().isNotEmpty ? value.trim() : '待确认';

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final status = summary;
    final log = entry;
    final now = clock?.call() ?? DateTime.now();
    final items = status == null
        ? const [
            TodayWrapUpItem(
              label: '打卡记录待确认',
              detail: '刷新后查看今天的记录',
              status: TodayWrapUpItemStatus.unknown,
            ),
            TodayWrapUpItem(
              label: '日志素材待确认',
              detail: '正在确认今天的内容',
              status: TodayWrapUpItemStatus.unknown,
            ),
            TodayWrapUpItem(
              label: '日志提交状态待确认',
              detail: '查清楚后再决定下一步',
              status: TodayWrapUpItemStatus.unknown,
            ),
          ]
        : [status.attendance, status.csv, status.submission];
    final completed = items
        .where((item) => item.status == TodayWrapUpItemStatus.complete)
        .length;
    final updated = updatedAt;
    final updateText = isRefreshing
        ? '正在更新…'
        : loadFailed
        ? '更新未完成'
        : updated == null
        ? '尚未同步'
        : '更新于 ${updated.hour.toString().padLeft(2, '0')}:${updated.minute.toString().padLeft(2, '0')}';

    return SafeArea(
      bottom: false,
      child: Column(
        children: [
          Expanded(
            child: SingleChildScrollView(
              key: const ValueKey('ios-workbench-scroll'),
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      DecoratedBox(
                        decoration: BoxDecoration(
                          color: colors.primary,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.all(5),
                          child: Icon(
                            Icons.view_week_outlined,
                            size: 17,
                            color: colors.onPrimary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text('华云工时', style: theme.textTheme.titleSmall),
                      ),
                      Flexible(
                        child: Text(
                          updateText,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: '刷新今日状态',
                        onPressed: isRefreshing
                            ? null
                            : () {
                                unawaited(HapticUtils.lightImpact());
                                onRefresh();
                              },
                        icon: isRefreshing
                            ? const SizedBox.square(
                                dimension: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.refresh_rounded, size: 19),
                      ),
                    ],
                  ),
                  Divider(color: colors.outlineVariant, height: 1),
                  const SizedBox(height: 14),
                  Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 12,
                    runSpacing: 4,
                    children: [
                      Text(
                        '今日工作台',
                        style: theme.textTheme.headlineSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        '${selectedDate.year} 年 ${selectedDate.month} 月',
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  _WeekStrip(
                    selectedDate: selectedDate,
                    today: now,
                    onSelectDate: onSelectDate,
                  ),
                  const SizedBox(height: 14),
                  if (DateHelper.isSameDay(selectedDate, now))
                    _CheckoutEstimate(
                      selectedDate: selectedDate,
                      checkIn: WorkTimeCalculator.parseTimeToMinutes(
                        _time(
                          effectiveCheckIn ?? attendanceData?['checkInTime'],
                        ),
                      ),
                      attendanceFailed: attendanceFailed,
                      clock: clock ?? DateTime.now,
                      dayType: dayType,
                      effectiveHours: hours,
                      summary: status,
                      xiaoCaiController: xiaoCaiController,
                    ),
                  if (anomaly != null && onCorrectDuration != null) ...[
                    AttendanceAnomalyBanner(
                      anomaly: anomaly!,
                      onCorrectDuration: onCorrectDuration!,
                      onDismissAnomaly: onDismissAnomaly,
                    ),
                    const SizedBox(height: 12),
                  ],
                  Container(
                    decoration: BoxDecoration(
                      color: colors.surfaceContainerLow,
                      border: Border.all(color: colors.outlineVariant),
                      borderRadius: BorderRadius.circular(16),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Column(
                      children: [
                        IntrinsicHeight(
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Expanded(
                                child: _Metric(
                                  label: hasManualCorrection
                                      ? '今日工时 · 已纠正'
                                      : '今日工时',
                                  value:
                                      !hasManualCorrection &&
                                          (attendanceFailed ||
                                              attendanceData == null)
                                      ? null
                                      : hours,
                                ),
                              ),
                              VerticalDivider(
                                width: 1,
                                color: colors.outlineVariant,
                              ),
                              Expanded(
                                child: _Metric(
                                  label: '本月累计 · 缓存',
                                  value: monthHours,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Divider(height: 1, color: colors.outlineVariant),
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 10,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Expanded(
                                    child: Text(
                                      '上班  ${_time(effectiveCheckIn ?? attendanceData?['checkInTime'])}',
                                      style: theme.textTheme.bodySmall,
                                    ),
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Text(
                                      '下班  ${_time(effectiveCheckOut ?? attendanceData?['checkOutTime'])}',
                                      style: theme.textTheme.bodySmall,
                                    ),
                                  ),
                                ],
                              ),
                              if (hasManualCorrection) ...[
                                const SizedBox(height: 4),
                                Text(
                                  '原始打卡：上班 ${_time(attendanceData?['checkInTime'])} · 下班 ${_time(attendanceData?['checkOutTime'])}',
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    color: colors.onSurfaceVariant,
                                    fontSize: 10.5,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  Align(
                    alignment: Alignment.centerRight,
                    child: Wrap(
                      alignment: WrapAlignment.end,
                      spacing: 4,
                      children: [
                        if (onCorrectDuration != null)
                          TextButton.icon(
                            key: const ValueKey('workbench-correct-duration'),
                            onPressed: isRefreshing
                                ? null
                                : () {
                                    unawaited(HapticUtils.lightImpact());
                                    onCorrectDuration!();
                                  },
                            icon: const Icon(
                              Icons.edit_calendar_outlined,
                              size: 14,
                            ),
                            label: const Text(
                              '修改上班时长',
                              style: TextStyle(fontSize: 12),
                            ),
                          ),
                        TextButton(
                          onPressed: isRefreshing
                              ? null
                              : () {
                                  unawaited(HapticUtils.lightImpact());
                                  onEditAttendance();
                                },
                          child: const Text(
                            '核对工时与类型',
                            style: TextStyle(fontSize: 12),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (loadFailed)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Text(
                        '暂时没查清楚，点右上角刷新后再确认。',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.error,
                        ),
                      ),
                    ),
                  Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 12,
                    children: [
                      Text(
                        '收尾清单',
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        '$completed / 3 已确认完成',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: colors.surfaceContainerLow,
                      border: Border.all(color: colors.outlineVariant),
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: Column(
                      children: [
                        for (var i = 0; i < items.length; i++)
                          _ChecklistRow(
                            item: items[i],
                            showDivider: i < items.length - 1,
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: colors.surfaceContainerLow,
                      border: Border.all(color: colors.outlineVariant),
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Icon(
                              Icons.work_outline_rounded,
                              size: 15,
                              color: colors.onSurfaceVariant,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                log == null || log.projectName.isEmpty
                                    ? '今日日志素材'
                                    : log.projectName,
                                style: theme.textTheme.labelMedium?.copyWith(
                                  color: colors.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          log == null ? '留一点记录，让今天有迹可循' : log.title,
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          log == null ? '导入今天的日志素材后，在这里预览内容。' : log.content,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colors.onSurfaceVariant,
                            height: 1.6,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          Container(
            key: const ValueKey('ios-workbench-footer'),
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
            decoration: BoxDecoration(
              color: colors.surface,
              border: Border(top: BorderSide(color: colors.outlineVariant)),
            ),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final largeText =
                    MediaQuery.textScalerOf(context).scale(12) > 18;
                final button = FilledButton(
                  key: const ValueKey('ios-workbench-action'),
                  onPressed: isRefreshing
                      ? null
                      : () {
                          unawaited(HapticUtils.lightImpact());
                          if (status == null) {
                            onRefresh();
                          } else {
                            onAction(status.primaryAction);
                          }
                        },
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 18,
                      vertical: 12,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  child: Text(
                    isRefreshing ? '正在更新…' : status?.actionLabel ?? '刷新确认',
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 12.5),
                  ),
                );
                final hint = Text(
                  status?.title ?? '先确认一下今天的状态',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                );
                if (largeText || constraints.maxWidth < 280) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [hint, const SizedBox(height: 8), button],
                  );
                }
                return Row(
                  children: [
                    Expanded(child: hint),
                    const SizedBox(width: 12),
                    Flexible(child: button),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _CheckoutEstimate extends StatefulWidget {
  const _CheckoutEstimate({
    required this.selectedDate,
    required this.checkIn,
    required this.attendanceFailed,
    required this.clock,
    required this.effectiveHours,
    this.dayType,
    this.summary,
    this.xiaoCaiController,
  });

  final DateTime selectedDate;
  final int? checkIn;
  final bool attendanceFailed;
  final DateTime Function() clock;
  final double effectiveHours;
  final String? dayType;
  final TodayWrapUpSummary? summary;
  final XiaoCaiController? xiaoCaiController;

  @override
  State<_CheckoutEstimate> createState() => _CheckoutEstimateState();
}

class _CheckoutEstimateState extends State<_CheckoutEstimate> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _scheduleMinute();
  }

  void _scheduleMinute() {
    final now = widget.clock();
    if (!DateHelper.isSameDay(widget.selectedDate, now)) return;
    _timer = Timer(
      Duration(minutes: 1) -
          Duration(seconds: now.second, milliseconds: now.millisecond),
      () {
        if (!mounted) return;
        setState(() {});
        _scheduleMinute();
      },
    );
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final now = widget.clock();
    if (!DateHelper.isSameDay(widget.selectedDate, now)) {
      return const SizedBox.shrink();
    }
    final minutes = now.hour * 60 + now.minute;
    final checkIn = widget.checkIn;
    final unavailableText = switch (checkIn) {
      _ when widget.attendanceFailed => '未能确认考勤，刷新后再试',
      null => '查到上班打卡后可预估',
      int start when minutes < start => '到上班打卡时间后可预估',
      _ => null,
    };
    final estimatedHours = unavailableText == null && checkIn != null
        ? WorkTimeCalculator.calculateWorkHours(checkIn, minutes)
        : null;
    final xiaoCai = widget.xiaoCaiController ?? XiaoCaiController.shared;

    return AnimatedBuilder(
      animation: xiaoCai,
      builder: (context, _) {
        Widget buildCard([Widget? bubble]) {
          return Container(
            margin: const EdgeInsets.only(bottom: 12),
            decoration: BoxDecoration(
              color: Color.alphaBlend(
                colors.primary.withValues(alpha: dark ? 0.14 : 0.08),
                colors.surfaceContainerLow,
              ),
              border: Border.all(color: colors.outlineVariant),
              borderRadius: BorderRadius.circular(16),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _Metric(
                  label: '如果现在下班 · 预计工时',
                  value: estimatedHours,
                  unavailableText: unavailableText,
                ),
                if (bubble != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                    child: bubble,
                  ),
              ],
            ),
          );
        }

        if (!xiaoCai.enabled) {
          return buildCard();
        }
        final state = XiaoCaiMoodResolver.resolve(
          now: now,
          checkInMinutes: checkIn,
          estimatedHours: estimatedHours,
          effectiveHours: widget.effectiveHours,
          dayType: widget.dayType,
          summary: widget.summary,
          attendanceFailed: widget.attendanceFailed,
        );
        return XiaoCaiPerchedCard(state: state, cardBuilder: buildCard);
      },
    );
  }
}

class _Metric extends StatelessWidget {
  const _Metric({required this.label, this.value, this.unavailableText});
  final String label;
  final double? value;
  final String? unavailableText;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final hours = value;
    final message = unavailableText;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: theme.textTheme.labelMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 4),
          if (message != null)
            Text(message, style: theme.textTheme.bodySmall)
          else
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  Text(
                    hours == null || !hours.isFinite
                        ? '—'
                        : WorkTimeCalculator.formatHours(hours),
                    style: theme.textTheme.headlineSmall?.copyWith(
                      fontSize: 28,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Text(
                    '小时',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _WeekStrip extends StatelessWidget {
  const _WeekStrip({
    required this.selectedDate,
    required this.today,
    required this.onSelectDate,
  });
  final DateTime selectedDate;
  final DateTime today;
  final ValueChanged<DateTime> onSelectDate;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final monday = DateTime(
      selectedDate.year,
      selectedDate.month,
      selectedDate.day - selectedDate.weekday + 1,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
        final width = (constraints.maxWidth / 7).clamp(
          40.0 * scale,
          double.infinity,
        );
        return SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: List.generate(7, (index) {
              final date = DateTime(
                monday.year,
                monday.month,
                monday.day + index,
              );
              final selected =
                  DateHelper.formatDate(date) ==
                  DateHelper.formatDate(selectedDate);
              final future = date.isAfter(
                DateTime(today.year, today.month, today.day),
              );
              return SizedBox(
                width: width,
                child: Semantics(
                  selected: selected,
                  label: '${date.month}月${date.day}日',
                  child: TextButton(
                    key: ValueKey(
                      'workbench-date-${DateHelper.formatDate(date)}',
                    ),
                    onPressed: future
                        ? null
                        : () {
                            if (selected) return;
                            unawaited(HapticUtils.selectionClick());
                            onSelectDate(date);
                          },
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      minimumSize: const Size(40, 48),
                      foregroundColor: selected
                          ? colors.onPrimary
                          : colors.onSurfaceVariant,
                      disabledForegroundColor: colors.onSurfaceVariant
                          .withValues(alpha: 0.4),
                      backgroundColor: selected ? colors.primary : null,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                        side: !selected &&
                                DateHelper.formatDate(date) ==
                                    DateHelper.formatDate(today)
                            ? BorderSide(
                                color: colors.primary.withValues(alpha: 0.6),
                                width: 1.2,
                              )
                            : BorderSide.none,
                      ),
                    ),
                    child: Column(
                      children: [
                        Text(
                          const ['一', '二', '三', '四', '五', '六', '日'][index],
                          style: const TextStyle(fontSize: 11),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '${date.day}',
                          style: const TextStyle(
                            fontWeight: FontWeight.w600,
                            fontSize: 15,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            }),
          ),
        );
      },
    );
  }
}

class _ChecklistRow extends StatelessWidget {
  const _ChecklistRow({required this.item, this.showDivider = true});
  final TodayWrapUpItem item;
  final bool showDivider;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final icon = switch (item.status) {
      TodayWrapUpItemStatus.complete => Icons.check_circle_outline_rounded,
      TodayWrapUpItemStatus.pending => Icons.radio_button_unchecked_rounded,
      TodayWrapUpItemStatus.unknown => Icons.help_outline_rounded,
      TodayWrapUpItemStatus.neutral => Icons.remove_circle_outline_rounded,
    };
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 9),
      decoration: showDivider
          ? BoxDecoration(
              border: Border(bottom: BorderSide(color: colors.outlineVariant)),
            )
          : null,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(
              icon,
              size: 18,
              color: item.status == TodayWrapUpItemStatus.complete
                  ? colors.primary
                  : colors.onSurfaceVariant,
            ),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  item.label,
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontSize: 12,
                    height: 1.3,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  item.detail,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                    height: 1.3,
                    fontSize: 11,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
