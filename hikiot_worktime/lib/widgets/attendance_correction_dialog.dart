import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/theme/legacy_theme_colors.dart';
import '../core/theme/theme.dart';
import '../models/attendance_anomaly.dart';
import '../services/storage_service.dart';
import '../utils/calendar_mark_merge.dart';
import '../utils/date_helper.dart';
import '../utils/haptic_utils.dart';
import '../utils/work_time_calculator.dart';

/// 工时纠正弹层的返回结果。
class AttendanceCorrectionResult {
  const AttendanceCorrectionResult._({
    this.restoreOriginal = false,
    this.checkIn,
    this.checkOut,
    this.directHours,
  });

  const AttendanceCorrectionResult.time({String? checkIn, String? checkOut})
    : this._(checkIn: checkIn, checkOut: checkOut);

  const AttendanceCorrectionResult.hours(double hours)
    : this._(directHours: hours);

  const AttendanceCorrectionResult.restore() : this._(restoreOriginal: true);

  final bool restoreOriginal;
  final String? checkIn;
  final String? checkOut;
  final double? directHours;

  bool get isDirectHours => directHours != null;
}

/// 本地纠正工时与华天已填不一致时的用户选择。
enum BossAlignmentAction { editExistingLog, openBossWeb, later }

/// 三页共用的「修改上班时长」双模式纠正弹层及华天对齐检查工具。
class AttendanceCorrectionDialog {
  AttendanceCorrectionDialog._();

  static Future<AttendanceCorrectionResult?> show({
    required BuildContext context,
    required DateTime date,
    required Map<String, dynamic>? dayData,
    Map<String, dynamic>? attendanceData,
    AttendanceAnomaly? anomaly,
    DailyCheckInBaseline? baseline,
    DateTime? now,
  }) {
    return showDialog<AttendanceCorrectionResult>(
      context: context,
      builder: (_) => _AttendanceCorrectionDialogBody(
        date: date,
        dayData: dayData,
        attendanceData: attendanceData,
        anomaly: anomaly,
        baseline: baseline,
        now: now,
      ),
    );
  }

  /// 检查当天在华天 BOSS 的已填工时是否与刚保存的纠正工时相差超过 0.1h。
  static Future<({double bossHours, bool canEditRecord})?> checkBossMismatch({
    required String dateStr,
    required double correctedHours,
    StorageService? storage,
  }) async {
    if (!correctedHours.isFinite || correctedHours <= 0) return null;
    final resolvedStorage = storage ?? StorageService();
    final monthKey = dateStr.substring(0, 7);
    final display = await resolvedStorage.loadBossMonthDisplay(monthKey);
    if (!display.consistent || !display.valid) return null;
    final bossHours = display.hours[dateStr];
    if (bossHours == null || !bossHours.isFinite || bossHours <= 0) return null;
    if (WorkTimeCalculator.isBossHoursConsistent(correctedHours, bossHours)) {
      return null;
    }
    return (
      bossHours: bossHours,
      canEditRecord: display.records.containsKey(dateStr),
    );
  }

  /// 当纠正工时与华天已填不一致时，弹出引导对齐确认框（绝不静默提交）。
  static Future<BossAlignmentAction?> promptBossAlignment({
    required BuildContext context,
    required String dateStr,
    required double correctedHours,
    required double bossHours,
    required bool canEditRecord,
  }) {
    final diff = (correctedHours - bossHours).abs();
    return showDialog<BossAlignmentAction>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('华天已填工时未对齐'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '$dateStr 本地工时已纠正为 ${WorkTimeCalculator.formatHours(correctedHours)} 小时，'
              '但华天 BOSS 已填报 ${WorkTimeCalculator.formatHours(bossHours)} 小时'
              '（相差 ${WorkTimeCalculator.formatHours(diff)} 小时）。',
            ),
            const SizedBox(height: 10),
            Text(
              canEditRecord
                  ? '可一键前往工作日志页，按新工时预填并手动确认修改原日报（不会自动提交）。'
                  : '该日日志非本 App 创建，建议前往 BOSS 网页核对并修改工时，保证汇报对齐。',
              style: TextStyle(
                fontSize: 12,
                color: LegacyThemeColors.muted(dialogContext, Colors.grey[600]!),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () =>
                Navigator.pop(dialogContext, BossAlignmentAction.later),
            child: const Text('稍后再改'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(
              dialogContext,
              canEditRecord
                  ? BossAlignmentAction.editExistingLog
                  : BossAlignmentAction.openBossWeb,
            ),
            child: Text(canEditRecord ? '去修改华天日志' : '打开 BOSS 网页'),
          ),
        ],
      ),
    );
  }
}

enum _CorrectionTab { timeRange, directHours }

class _AttendanceCorrectionDialogBody extends StatefulWidget {
  const _AttendanceCorrectionDialogBody({
    required this.date,
    required this.dayData,
    required this.attendanceData,
    required this.anomaly,
    required this.baseline,
    required this.now,
  });

  final DateTime date;
  final Map<String, dynamic>? dayData;
  final Map<String, dynamic>? attendanceData;
  final AttendanceAnomaly? anomaly;
  final DailyCheckInBaseline? baseline;
  final DateTime? now;

  @override
  State<_AttendanceCorrectionDialogBody> createState() =>
      _AttendanceCorrectionDialogBodyState();
}

class _AttendanceCorrectionDialogBodyState
    extends State<_AttendanceCorrectionDialogBody> {
  late _CorrectionTab _tab;
  late final TextEditingController _checkInController;
  late final TextEditingController _checkOutController;
  late final TextEditingController _hoursController;

  bool get _isToday {
    final today = DateHelper.getWorkDate(now: widget.now);
    return DateHelper.isSameDay(widget.date, today);
  }

  String? get _rawCheckIn =>
      CalendarMarkMerge.normalizePunch(widget.attendanceData?['checkInTime']) ??
      CalendarMarkMerge.normalizePunch(widget.dayData?['checkIn']);

  String? get _rawCheckOut =>
      CalendarMarkMerge.normalizePunch(
        widget.attendanceData?['checkOutTime'],
      ) ??
      CalendarMarkMerge.normalizePunch(widget.dayData?['checkOut']);

  double get _rawHours =>
      (widget.attendanceData?['hours'] as num?)?.toDouble() ??
      (widget.dayData?['apiHours'] as num?)?.toDouble() ??
      (CalendarMarkMerge.hasManualCorrection(widget.dayData)
          ? 0.0
          : (widget.dayData?['hours'] as num?)?.toDouble() ?? 0.0);

  @override
  void initState() {
    super.initState();
    final existingMode = widget.dayData?[CalendarMarkMerge.correctionModeKey];
    _tab = existingMode == CalendarMarkMerge.correctionModeHours
        ? _CorrectionTab.directHours
        : _CorrectionTab.timeRange;

    final effIn = CalendarMarkMerge.effectiveCheckIn(
      widget.dayData,
      attendanceData: widget.attendanceData,
    );
    final effOut = CalendarMarkMerge.effectiveCheckOut(
      widget.dayData,
      attendanceData: widget.attendanceData,
    );
    final effHours = CalendarMarkMerge.effectiveHours(
      widget.dayData,
      attendanceData: widget.attendanceData,
    );

    _checkInController = TextEditingController(text: _shortClock(effIn));
    _checkOutController = TextEditingController(text: _shortClock(effOut));
    _hoursController = TextEditingController(
      text: effHours > 0 ? WorkTimeCalculator.formatHours(effHours) : '8.00',
    );
  }

  @override
  void dispose() {
    _checkInController.dispose();
    _checkOutController.dispose();
    _hoursController.dispose();
    super.dispose();
  }

  String _shortClock(String? raw) {
    final norm = CalendarMarkMerge.normalizePunch(raw);
    if (norm == null) return '';
    final minutes = WorkTimeCalculator.parseTimeToMinutes(norm);
    return minutes == null ? '' : WorkTimeCalculator.minutesToTimeStr(minutes);
  }

  /// 智能解析时间输入（支持 0800、800、08:00、08-00 等格式），非法返回 null。
  String? _parseTimeInput(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return null;
    if (text.contains(':')) {
      final parts = text.split(':');
      if (parts.length == 2) {
        final hour = int.tryParse(parts[0]);
        final minute = int.tryParse(parts[1]);
        if (hour != null &&
            minute != null &&
            hour >= 0 &&
            hour <= 23 &&
            minute >= 0 &&
            minute <= 59) {
          return '${hour.toString().padLeft(2, '0')}:${minute.toString().padLeft(2, '0')}';
        }
      }
      return null;
    }
    final digits = text.replaceAll(RegExp(r'[^\d]'), '');
    if (digits.isEmpty || digits.length > 4) return null;
    final padded = digits.padLeft(4, '0');
    final hour = int.tryParse(padded.substring(0, 2));
    final minute = int.tryParse(padded.substring(2, 4));
    if (hour == null ||
        minute == null ||
        hour < 0 ||
        hour > 23 ||
        minute < 0 ||
        minute > 59) {
      return null;
    }
    return '${hour.toString().padLeft(2, '0')}:${minute.toString().padLeft(2, '0')}';
  }

  bool get _canSave {
    if (_tab == _CorrectionTab.directHours) {
      return WorkTimeCalculator.parseHoursInput(_hoursController.text) != null;
    }
    final parsedIn = _parseTimeInput(_checkInController.text);
    final rawOutText = _checkOutController.text.trim();
    final parsedOut = _parseTimeInput(rawOutText);
    if (rawOutText.isNotEmpty && parsedOut == null) return false;
    if (_isToday) {
      // 今天允许只锁上班时间（下班留空跟随今晚真实打卡），也允许同时填满上下班时间。
      return parsedIn != null;
    }
    // 历史日期必须上下班时间完整，避免保存出 0.00h 的无效纠正。
    return parsedIn != null && parsedOut != null;
  }

  void _save() {
    if (!_canSave) return;
    HapticUtils.mediumImpact();
    if (_tab == _CorrectionTab.directHours) {
      final parsed = WorkTimeCalculator.parseHoursInput(_hoursController.text)!;
      Navigator.pop(context, AttendanceCorrectionResult.hours(parsed));
      return;
    }
    final parsedIn = _parseTimeInput(_checkInController.text);
    final parsedOut = _parseTimeInput(_checkOutController.text);
    Navigator.pop(
      context,
      AttendanceCorrectionResult.time(checkIn: parsedIn, checkOut: parsedOut),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final dateLabel = DateHelper.formatDate(widget.date);
    final hasCorrection = CalendarMarkMerge.hasManualCorrection(widget.dayData);
    final baselineStr = widget.baseline?.effectiveTimeStr;

    final parsedIn = _parseTimeInput(_checkInController.text);
    final parsedOut = _parseTimeInput(_checkOutController.text);
    final previewHours = (parsedIn != null && parsedOut != null)
        ? WorkTimeCalculator.calculateWorkHoursStr(parsedIn, parsedOut)
        : null;
    final parsedDirectHours = WorkTimeCalculator.parseHoursInput(
      _hoursController.text,
    );

    return AlertDialog(
      title: Text('修改上班时长 · ${dateLabel.substring(5)}'),
      content: SizedBox(
        width: 380,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // 原始海康打卡参考条
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: colors.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: colors.outlineVariant),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '海康原始打卡（仅作对照，纠正后永不被同步覆盖）',
                      style: TextStyle(
                        fontSize: 11,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '上班 ${_rawCheckIn ?? '未打卡'} · '
                      '下班 ${_rawCheckOut ?? '未打卡'} · '
                      '${WorkTimeCalculator.formatHours(_rawHours)}h',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: colors.onSurface,
                      ),
                    ),
                  ],
                ),
              ),
              if (widget.anomaly != null) ...[
                const SizedBox(height: 10),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: LegacyThemeColors.panel(
                      context,
                      AppColors.warningLight,
                    ),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: AppColors.warning.withValues(alpha: 0.65),
                    ),
                  ),
                  child: Text(
                    widget.anomaly!.detail,
                    style: TextStyle(
                      fontSize: 12,
                      color: AppColors.warningDark,
                      height: 1.35,
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 14),
              // 模式切换
              SegmentedButton<_CorrectionTab>(
                segments: const [
                  ButtonSegment(
                    value: _CorrectionTab.timeRange,
                    label: Text('修正上下班时间'),
                    icon: Icon(Icons.schedule, size: 16),
                  ),
                  ButtonSegment(
                    value: _CorrectionTab.directHours,
                    label: Text('直接输入工时'),
                    icon: Icon(Icons.timer_outlined, size: 16),
                  ),
                ],
                selected: {_tab},
                onSelectionChanged: (selection) {
                  HapticUtils.selectionClick();
                  setState(() => _tab = selection.first);
                },
              ),
              const SizedBox(height: 14),
              if (_tab == _CorrectionTab.timeRange) ...[
                if (baselineStr != null) ...[
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      ActionChip(
                        key: const ValueKey('fill-baseline-checkin-chip'),
                        avatar: const Icon(Icons.auto_fix_high, size: 15),
                        label: Text('一键填入日常上班 $baselineStr'),
                        onPressed: () {
                          HapticUtils.selectionClick();
                          setState(() {
                            _checkInController.text = baselineStr;
                          });
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                ],
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        key: const ValueKey('correction-checkin-field'),
                        controller: _checkInController,
                        decoration: const InputDecoration(
                          labelText: '上班时间',
                          hintText: '08:00',
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                        keyboardType: TextInputType.datetime,
                        inputFormatters: [
                          FilteringTextInputFormatter.allow(RegExp(r'[0-9:-]')),
                          LengthLimitingTextInputFormatter(5),
                        ],
                        onChanged: (_) => setState(() {}),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: TextField(
                        key: const ValueKey('correction-checkout-field'),
                        controller: _checkOutController,
                        decoration: InputDecoration(
                          labelText: _isToday ? '下班时间（可留空）' : '下班时间',
                          hintText: _isToday ? '跟随真实打卡' : '18:00',
                          border: const OutlineInputBorder(),
                          isDense: true,
                        ),
                        keyboardType: TextInputType.datetime,
                        inputFormatters: [
                          FilteringTextInputFormatter.allow(RegExp(r'[0-9:-]')),
                          LengthLimitingTextInputFormatter(5),
                        ],
                        onChanged: (_) => setState(() {}),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                if (previewHours != null)
                  Text(
                    '按当前午休规则预计工时：${WorkTimeCalculator.formatHours(previewHours)} 小时（两位截断）',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: colors.primary,
                    ),
                  )
                else if (_isToday &&
                    parsedIn != null &&
                    _checkOutController.text.trim().isEmpty)
                  Text(
                    '仅锁定上班时间为 $parsedIn：白天预估立即按 $parsedIn 计算，晚上打完下班卡刷新后将自动衔接算出全天工时。',
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.35,
                      color: colors.primary,
                    ),
                  )
                else
                  Text(
                    _isToday
                        ? '请输入有效上班时间（支持 0800 或 08:00）'
                        : '历史日期请补全有效上下班时间，或切换「直接输入工时」',
                    style: TextStyle(fontSize: 12, color: colors.error),
                  ),
              ] else ...[
                TextField(
                  key: const ValueKey('correction-direct-hours-field'),
                  controller: _hoursController,
                  decoration: InputDecoration(
                    labelText: '当日上班时长',
                    hintText: '例如 8.00 或 8.50',
                    suffixText: '小时',
                    border: const OutlineInputBorder(),
                    isDense: true,
                    errorText: parsedDirectHours == null
                        ? '请输入 0 到 24 之间的有效数字'
                        : null,
                  ),
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  onChanged: (_) => setState(() {}),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: ['8.00', '8.50', '9.00', '9.50', '10.00'].map((v) {
                    return ActionChip(
                      label: Text('${v}h'),
                      visualDensity: VisualDensity.compact,
                      onPressed: () {
                        HapticUtils.selectionClick();
                        setState(() => _hoursController.text = v);
                      },
                    );
                  }).toList(),
                ),
                const SizedBox(height: 8),
                if (parsedDirectHours != null)
                  Text(
                    '最终生效工时：${WorkTimeCalculator.formatHours(parsedDirectHours)} 小时（严格两位截断，不四舍五入）',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: colors.primary,
                    ),
                  ),
              ],
              const SizedBox(height: 10),
              Text(
                '保存后将保留当前日期类型（如工作日/加班日），并同步对齐月度统计与华天汇报。',
                style: TextStyle(fontSize: 11.5, color: colors.onSurfaceVariant),
              ),
            ],
          ),
        ),
      ),
      actions: [
        if (hasCorrection)
          TextButton.icon(
            key: const ValueKey('correction-restore-btn'),
            icon: const Icon(Icons.restore, color: Colors.red, size: 18),
            label: const Text('恢复原始打卡', style: TextStyle(color: Colors.red)),
            onPressed: () {
              HapticUtils.mediumImpact();
              Navigator.pop(context, const AttendanceCorrectionResult.restore());
            },
          ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('correction-save-btn'),
          onPressed: _canSave ? _save : null,
          child: const Text('保存纠正'),
        ),
      ],
    );
  }
}
