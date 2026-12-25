import '../core/constants/constants.dart';
import '../models/attendance_anomaly.dart';
import 'calendar_mark_merge.dart';
import 'date_helper.dart';
import 'decimal_hours.dart';
import 'smart_day_type_helper.dart';
import 'work_time_calculator.dart';

/// 考勤异常检测与日常上班时间基准统计纯算法工具。
///
/// 无 IO、无 UI，供今日工作台、月度日历、工作日志、月度均衡、周报计划与晚间通知共用。
class AttendanceAnomalyDetector {
  AttendanceAnomalyDetector._();

  /// 标准单日工时门槛（百分之一小时整数，避免浮点精度漂移）。
  static const int standardWorkHundredths = 800;

  /// 生成原始海康打卡签名，用于判断「确认如实记录」消标后后台打卡是否发生实质变化。
  static String punchSignature({
    String? checkIn,
    String? checkOut,
    num? apiHours,
  }) {
    final normIn = CalendarMarkMerge.normalizePunch(checkIn) ?? '';
    final normOut = CalendarMarkMerge.normalizePunch(checkOut) ?? '';
    final cents = DecimalHours.tryHundredths(apiHours ?? 0) ?? 0;
    return '$normIn|$normOut|$cents';
  }

  /// 从合并行数据提取原始打卡签名。
  static String punchSignatureFromRow(
    Map<String, dynamic> row, {
    Map<String, dynamic>? attendanceData,
  }) {
    final rawIn =
        CalendarMarkMerge.normalizePunch(attendanceData?['checkInTime']) ??
        CalendarMarkMerge.normalizePunch(row['checkIn']);
    final rawOut =
        CalendarMarkMerge.normalizePunch(attendanceData?['checkOutTime']) ??
        CalendarMarkMerge.normalizePunch(row['checkOut']);
    final rawHours =
        (attendanceData?['hours'] as num?) ??
        (row['apiHours'] as num?) ??
        (CalendarMarkMerge.hasManualCorrection(row) ? 0 : row['hours'] as num?);
    return punchSignature(
      checkIn: rawIn,
      checkOut: rawOut,
      apiHours: rawHours,
    );
  }

  /// 从近期正常工作日原始上班打卡中计算中位数日常上班基准。
  ///
  /// 规则：
  /// - 回溯 [lookbackDays] 天内且不晚于 [today] 的 `工作日` 原始打卡；
  /// - 排除休息日、加班日、请假、出差、手工修改/纠正日及跨天凌晨窗口打卡；
  /// - 有效样本不少于 [minSamples] 天时输出中位数，否则仅保留手动覆盖基准（若有）。
  static DailyCheckInBaseline computeBaseline({
    required Map<String, Map<String, dynamic>> historyRows,
    required DateTime today,
    int? manualStartMinutes,
    int? crossDayCutoffMinutes,
    int lookbackDays = AppConstants.baselineLookbackDays,
    int minSamples = AppConstants.minBaselineSampleDays,
  }) {
    final todayDay = DateTime(today.year, today.month, today.day);
    final cutoff = crossDayCutoffMinutes ?? DateHelper.crossDayMinutes;
    final samples = <int>[];

    for (final entry in historyRows.entries) {
      final date = DateTime.tryParse(entry.key);
      if (date == null) continue;
      final normalizedDate = DateTime(date.year, date.month, date.day);
      final ageDays = todayDay.difference(normalizedDate).inDays;
      if (ageDays < 0 || ageDays > lookbackDays) continue;

      final row = entry.value;
      if (row['type'] != AppConstants.typeWorkday) continue;
      if (row['isManual'] == true ||
          CalendarMarkMerge.hasManualCorrection(row)) {
        continue;
      }

      final rawCheckIn = CalendarMarkMerge.normalizePunch(row['checkIn']);
      final minutes = WorkTimeCalculator.parseTimeToMinutes(rawCheckIn);
      if (minutes == null) continue;
      if (minutes < cutoff) continue;

      samples.add(minutes);
    }

    samples.sort();
    int? median;
    if (samples.length >= minSamples) {
      final mid = samples.length ~/ 2;
      median = samples.length.isOdd
          ? samples[mid]
          : (samples[mid - 1] + samples[mid]) ~/ 2;
    }

    return DailyCheckInBaseline(
      autoMedianMinutes: median,
      sampleCount: samples.length,
      manualStartMinutes: manualStartMinutes,
    );
  }

  /// 检测单日是否为需要用户关注的问题日期。
  static AttendanceAnomaly? detectDay({
    required String dateStr,
    required Map<String, dynamic> dayData,
    required DailyCheckInBaseline baseline,
    required AttendanceAnomalySettings settings,
    Map<String, dynamic>? attendanceData,
    DateTime? now,
    int? lunchDurationMinutes,
  }) {
    if (!settings.enabled) return null;

    final moment = now ?? DateTime.now();
    final today = DateHelper.getWorkDate(now: moment);
    final todayStr = DateHelper.formatDate(today);
    if (dateStr.compareTo(todayStr) > 0) return null;

    final isToday = dateStr == todayStr;
    final type = dayData['type'] as String? ?? AppConstants.typeWorkday;

    // 休息日、请假、出差、旧版手动自定义不判定为问题日期。
    if (SmartDayTypeHelper.isRestDayType(type) ||
        type == AppConstants.typeLeave ||
        type == AppConstants.typeBusinessTrip) {
      return null;
    }

    // 已被用户完整纠正或旧版手工类型锁定的日期不再标为问题日期。
    if (CalendarMarkMerge.isFullyCorrected(dayData)) {
      return null;
    }

    final rawIn =
        CalendarMarkMerge.normalizePunch(attendanceData?['checkInTime']) ??
        CalendarMarkMerge.normalizePunch(dayData['checkIn']);
    final rawOut =
        CalendarMarkMerge.normalizePunch(attendanceData?['checkOutTime']) ??
        CalendarMarkMerge.normalizePunch(dayData['checkOut']);
    final effIn = CalendarMarkMerge.effectiveCheckIn(
      dayData,
      attendanceData: attendanceData,
    );
    final effOut = CalendarMarkMerge.effectiveCheckOut(
      dayData,
      attendanceData: attendanceData,
    );
    final hasAnyPunch =
        effIn != null || effOut != null || rawIn != null || rawOut != null;

    // 未经 API 确认且无任何打卡证据的占位行不误报。
    final confirmed =
        SmartDayTypeHelper.parseDataSourceStatus(
          dayData[SmartDayTypeHelper.dataSourceStatusKey],
        ) ==
        DayDataSourceStatus.apiConfirmed;
    if (!confirmed && !hasAnyPunch) return null;

    // 「确认如实记录」消标：原始打卡未变化时永久保持消标；后台补录变出新打卡时重新评估。
    if (dayData[CalendarMarkMerge.anomalyDismissedKey] == true) {
      final savedSignature =
          dayData[CalendarMarkMerge.dismissedPunchSignatureKey] as String?;
      final currentSignature = punchSignatureFromRow(
        dayData,
        attendanceData: attendanceData,
      );
      if (savedSignature == null || savedSignature == currentSignature) {
        return null;
      }
    }

    final effHours = CalendarMarkMerge.effectiveHours(
      dayData,
      attendanceData: attendanceData,
    );
    final effCents = DecimalHours.tryHundredths(effHours) ?? 0;
    final rawHours =
        (attendanceData?['hours'] as num?)?.toDouble() ??
        (dayData['apiHours'] as num?)?.toDouble() ??
        (CalendarMarkMerge.hasManualCorrection(dayData)
            ? 0.0
            : (dayData['hours'] as num?)?.toDouble() ?? 0.0);

    final kinds = <AttendanceAnomalyKind>[];
    int? lateMinutes;
    final hasIn = effIn != null;
    final hasOut = effOut != null;

    // 加班日（周末/节假日加班）：仅在已结束日期出现单边缺卡时提醒补全时长。
    if (type == AppConstants.typeOvertime) {
      if (!isToday && hasIn != hasOut) {
        kinds.add(
          hasIn
              ? AttendanceAnomalyKind.missingCheckOut
              : AttendanceAnomalyKind.missingCheckIn,
        );
      }
      if (kinds.isEmpty) return null;
      return _buildAnomaly(
        dateStr: dateStr,
        kinds: kinds,
        isToday: isToday,
        baseline: baseline,
        effIn: effIn,
        effOut: effOut,
        rawIn: rawIn,
        rawOut: rawOut,
        rawHours: rawHours,
        effHours: effHours,
        lateMinutes: lateMinutes,
        lunchMinutes:
            lunchDurationMinutes ?? WorkTimeCalculator.lunchDurationMinutes,
      );
    }

    // 仅针对工作日判定完整规则。
    if (type != AppConstants.typeWorkday) return null;

    final inMinutes = WorkTimeCalculator.parseTimeToMinutes(effIn);
    final baselineMinutes = baseline.effectiveMinutes;
    final lunchMinutes =
        lunchDurationMinutes ?? WorkTimeCalculator.lunchDurationMinutes;

    if (!isToday) {
      // 历史工作日完全无打卡（既无早卡也无晚卡）属于请假/未出勤，不按单边缺卡处理。
      if (!hasIn && !hasOut) return null;

      if (!hasIn && hasOut) {
        kinds.add(AttendanceAnomalyKind.missingCheckIn);
      } else if (hasIn && !hasOut) {
        kinds.add(AttendanceAnomalyKind.missingCheckOut);
      }

      if (inMinutes != null &&
          baselineMinutes != null &&
          inMinutes - baselineMinutes >= settings.lateThresholdMinutes) {
        lateMinutes = inMinutes - baselineMinutes;
        kinds.add(AttendanceAnomalyKind.lateCheckInSuspectedMissed);
      }

      if (hasIn && hasOut && effCents < standardWorkHundredths) {
        kinds.add(AttendanceAnomalyKind.insufficientHours);
      }
    } else {
      // 今天（进行中）
      if (!hasIn && hasOut) {
        kinds.add(AttendanceAnomalyKind.missingCheckIn);
      }
      if (inMinutes != null &&
          baselineMinutes != null &&
          inMinutes - baselineMinutes >= settings.lateThresholdMinutes) {
        lateMinutes = inMinutes - baselineMinutes;
        kinds.add(AttendanceAnomalyKind.lateCheckInSuspectedMissed);
      }
      if (hasIn && hasOut && effCents < standardWorkHundredths) {
        kinds.add(AttendanceAnomalyKind.insufficientHours);
      }
      if (hasIn && !hasOut && inMinutes != null) {
        final referenceStart = baselineMinutes ?? inMinutes;
        final expectedOffMinutes = referenceStart + 8 * 60 + lunchMinutes;
        final nowMinutes = moment.hour * 60 + moment.minute;
        if (nowMinutes >= expectedOffMinutes) {
          kinds.add(AttendanceAnomalyKind.eveningNoCheckOutYet);
        }
      }
    }

    if (kinds.isEmpty) return null;
    return _buildAnomaly(
      dateStr: dateStr,
      kinds: kinds,
      isToday: isToday,
      baseline: baseline,
      effIn: effIn,
      effOut: effOut,
      rawIn: rawIn,
      rawOut: rawOut,
      rawHours: rawHours,
      effHours: effHours,
      lateMinutes: lateMinutes,
      lunchMinutes: lunchMinutes,
    );
  }

  /// 批量检测整月数据中的所有问题日期（按日期升序）。
  static Map<String, AttendanceAnomaly> detectMonth({
    required Map<String, Map<String, dynamic>> monthlyData,
    required DailyCheckInBaseline baseline,
    required AttendanceAnomalySettings settings,
    DateTime? now,
    int? lunchDurationMinutes,
  }) {
    if (!settings.enabled) return const {};
    final dates = monthlyData.keys.toList()..sort();
    final result = <String, AttendanceAnomaly>{};
    for (final dateStr in dates) {
      final row = monthlyData[dateStr];
      if (row == null) continue;
      final anomaly = detectDay(
        dateStr: dateStr,
        dayData: row,
        baseline: baseline,
        settings: settings,
        now: now,
        lunchDurationMinutes: lunchDurationMinutes,
      );
      if (anomaly != null) {
        result[dateStr] = anomaly;
      }
    }
    return result;
  }

  static AttendanceAnomaly _buildAnomaly({
    required String dateStr,
    required List<AttendanceAnomalyKind> kinds,
    required bool isToday,
    required DailyCheckInBaseline baseline,
    required String? effIn,
    required String? effOut,
    required String? rawIn,
    required String? rawOut,
    required double rawHours,
    required double effHours,
    required int? lateMinutes,
    required int lunchMinutes,
  }) {
    final reasons = <String>[];
    String headline;

    if (kinds.contains(AttendanceAnomalyKind.missingCheckIn)) {
      reasons.add('仅有下班打卡（${effOut ?? '--:--'}），缺少上班打卡');
    }
    if (kinds.contains(AttendanceAnomalyKind.missingCheckOut)) {
      reasons.add('仅有上班打卡（${effIn ?? '--:--'}），缺少下班打卡，请确认是否早退或遗忘打卡');
    }
    if (kinds.contains(AttendanceAnomalyKind.lateCheckInSuspectedMissed)) {
      final baseText = baseline.effectiveTimeStr ?? '--:--';
      final deltaText = _formatDurationZh(lateMinutes ?? 0);
      reasons.add(
        '上班打卡 ${effIn ?? '--:--'}，比日常 $baseText 晚 $deltaText，疑似早上遗忘打卡',
      );
    }
    if (kinds.contains(AttendanceAnomalyKind.insufficientHours)) {
      reasons.add(
        '当前工时 ${WorkTimeCalculator.formatHours(effHours)} 小时不足 8H，请确认是否早退或遗忘打卡',
      );
    }
    if (kinds.contains(AttendanceAnomalyKind.eveningNoCheckOutYet)) {
      final refStart =
          baseline.effectiveMinutes ??
          WorkTimeCalculator.parseTimeToMinutes(effIn) ??
          (9 * 60);
      final expectedOffText = WorkTimeCalculator.minutesToTimeStr(
        refStart + 8 * 60 + lunchMinutes,
      );
      reasons.add('已超过日常下班时间（$expectedOffText）仍未打下班卡，请确认是否早退或遗忘打卡');
    }

    headline = switch (kinds.first) {
      AttendanceAnomalyKind.missingCheckIn => '缺少上班打卡',
      AttendanceAnomalyKind.missingCheckOut => '缺少下班打卡',
      AttendanceAnomalyKind.lateCheckInSuspectedMissed => '疑似早上忘打卡',
      AttendanceAnomalyKind.insufficientHours => '工时不足 8 小时',
      AttendanceAnomalyKind.eveningNoCheckOutYet => '尚未打下班卡',
    };
    if (kinds.length > 1) {
      headline = '$headline（另有异常）';
    }

    return AttendanceAnomaly(
      dateStr: dateStr,
      kinds: List.unmodifiable(kinds),
      headline: headline,
      detail: reasons.join('；'),
      isToday: isToday,
      baselineMinutes: baseline.effectiveMinutes,
      rawCheckIn: rawIn,
      rawCheckOut: rawOut,
      rawHours: rawHours,
      effectiveHours: effHours,
      lateMinutes: lateMinutes,
    );
  }

  static String _formatDurationZh(int minutes) {
    final safe = minutes < 0 ? 0 : minutes;
    final h = safe ~/ 60;
    final m = safe % 60;
    if (h > 0 && m > 0) return '$h 小时 $m 分钟';
    if (h > 0) return '$h 小时';
    return '$m 分钟';
  }
}
