import 'dart:convert';

import '../core/constants/constants.dart';
import '../models/attendance_anomaly.dart';
import '../models/monthly_report_balance.dart';
import '../utils/attendance_anomaly_detector.dart';
import '../utils/calendar_mark_merge.dart';
import '../utils/date_helper.dart';
import '../utils/smart_day_type_helper.dart';
import '../utils/work_time_calculator.dart';
import '../utils/decimal_hours.dart';
import '../utils/perf_frame_probe.dart';
import 'attendance_baseline_service.dart';
import 'storage_service.dart';

/// 一次完整的月度核对结果；不可用与已核对无差额是不同状态。
class MonthlyReportSnapshot {
  const MonthlyReportSnapshot({
    required this.month,
    required this.asOf,
    required this.lastWorkday,
    required this.bossRevision,
    required this.fingerprint,
    this.plan,
    this.unavailableReason,
    this.reviewScope,
    this.completedThrough,
    this.balancedThrough,
    this.excludedToday = false,
    this.excludedTodayReason,
    this.reportedByDate = const {},
    this.unhandledAnomalies = const [],
  });

  final DateTime month;
  final DateTime asOf;
  final DateTime lastWorkday;
  final MonthlyReportPlan? plan;
  final String? unavailableReason;
  final int bossRevision;
  final String? reviewScope;
  final DateTime? completedThrough;

  /// 实际参与本次均衡的最后日期；若本月 1 号且今日未完成而被跳过，则为 null。
  final DateTime? balancedThrough;

  /// 今日是否因考勤尚未完成且华天未填报而被排除在本次均衡之外。
  final bool excludedToday;

  /// 今日被排除的原因说明（仅 [excludedToday] 为 true 时有值）。
  final String? excludedTodayReason;
  final Map<String, int> reportedByDate;

  /// 拦截本次均衡的未处理问题日期清单（用于弹窗直接提供纠正/确认入口）。
  final List<AttendanceAnomaly> unhandledAnomalies;

  /// 仅包含日期、工时和核对状态，不含账号凭据。
  final String fingerprint;

  bool get isReady => plan != null && unavailableReason == null;

  bool get hasConfirmedDifference => isReady && plan!.remainingTotal != 0;

  bool get isMonthEnd =>
      !DateTime(asOf.year, asOf.month, asOf.day).isBefore(lastWorkday);

  /// 已到月底且今日未因打卡未完成被跳过，可作为最终月底尾差核对口径。
  bool get isFinalMonthEnd => isMonthEnd && !excludedToday;

  /// 核对收据对应用户看到的摘要，排除易变的缓存版本/刷新时间。
  String get reviewSignature => jsonEncode([
    reviewScope,
    DateHelper.formatMonth(month),
    DateHelper.formatDate(lastWorkday),
    excludedToday,
    balancedThrough == null ? null : DateHelper.formatDate(balancedThrough!),
    isReady,
    unavailableReason,
    plan?.actualTotal,
    plan?.reportedTotal,
    plan?.problem?.name,
    plan?.exceedsGapLimit,
    plan?.pendingActual.length,
  ]);

  bool get showMonthEndReminder {
    if (!isMonthEnd) return false;
    if (!isReady) return true;
    if (excludedToday) {
      // 最后工作日白天今天尚未下班：前序已有问题或超 0.20H 警报仍提醒，
      // 正常小尾差不提前催促舍弃，等今晚下班卡补齐后再核对。
      return plan!.problem != null || plan!.exceedsGapLimit;
    }
    return plan!.problem != null ||
        plan!.exceedsGapLimit ||
        plan!.carryover != 0 ||
        plan!.suggestions.values.any((hours) => hours == 0);
  }
}

/// 汇总现有考勤与 BOSS 缓存，不在打开 App 时发起整月网络请求。
///
/// 只有实际工时完整、BOSS 各日确认仍有效的同一快照才能生成建议；
/// 缺失、失效及读取期间更新均保留为未知，不能伪装成尚未填报。
class MonthlyReportBalanceService {
  MonthlyReportBalanceService({
    StorageService? storage,
    DateTime Function()? clock,
  }) : _storage = storage ?? StorageService(),
       _clock = clock ?? DateTime.now;

  final StorageService _storage;
  final DateTime Function() _clock;

  DateTime get now => _clock();

  static String formatHundredths(int value) =>
      MonthlyReportBalance.formatHundredths(value);

  /// 先按十进制文本截到两位，再转整数，避免 1.15 * 100 的二进制误差。
  /// 实际单日工时不超过24小时；BOSS可能含重复日志，已填合计须保留用于纠偏。
  static int? parseHundredths(Object? value, {bool enforceDailyLimit = true}) {
    if (value is! num ||
        !value.isFinite ||
        value < 0 ||
        (enforceDailyLimit && value > 24)) {
      return null;
    }
    return DecimalHours.tryHundredths(value);
  }

  Future<MonthlyReportSnapshot> load(DateTime month, {DateTime? now}) =>
      PerfFrameProbe.measure(
        'monthly_balance.load',
        () => _load(month, now: now),
      );

  /// 给历史补填生成截止日期明确的快照，仍按此刻校验华天确认证明。
  Future<MonthlyReportSnapshot> loadCompleted(
    DateTime month, {
    required DateTime through,
  }) => PerfFrameProbe.measure(
    'monthly_balance.load',
    () => _load(month, completedThrough: through),
  );

  Future<MonthlyReportSnapshot> _load(
    DateTime month, {
    DateTime? now,
    DateTime? completedThrough,
  }) async {
    final normalizedMonth = DateTime(month.year, month.month);
    final moment = now ?? _clock();
    final today = DateHelper.getWorkDate(now: moment);
    final monthKey = DateHelper.formatMonth(normalizedMonth);
    final monthEnd = DateTime(month.year, month.month + 1, 0);
    final cutoff = completedThrough == null
        ? today
        : DateHelper.getWorkDate(now: completedThrough);
    final completed = cutoff.isBefore(today) ? cutoff : today;
    final end = completed.isBefore(monthEnd) ? completed : monthEnd;
    final revision = StorageService.bossHoursRevision;
    var lastWorkday = monthEnd;
    String? team;
    String? person;

    MonthlyReportSnapshot unavailable(
      String reason, {
      List<AttendanceAnomaly> unhandledAnomalies = const [],
    }) => MonthlyReportSnapshot(
      month: normalizedMonth,
      asOf: moment,
      lastWorkday: lastWorkday,
      bossRevision: revision,
      fingerprint: jsonEncode([
        team,
        monthKey,
        reason,
        revision,
        for (final item in unhandledAnomalies) item.dateStr,
      ]),
      unavailableReason: reason,
      reviewScope: team == null ? null : jsonEncode([team, person]),
      completedThrough: completedThrough,
      unhandledAnomalies: List.unmodifiable(unhandledAnomalies),
    );

    try {
      team = await _storage.loadTeamNo();
      person = await _storage.loadPersonNo();
      final holidayPlan = await _storage.getHolidayPlan(month.year);
      final marks = team == null
          ? <String, Map<String, dynamic>>{}
          : await _storage.loadCalendarMarks(team);
      final cached = team == null
          ? null
          : await _storage.loadMonthlyData(team, monthKey);
      final merged = <String, Map<String, dynamic>>{};
      DateTime? foundLastWorkday;
      for (var day = 1; day <= monthEnd.day; day++) {
        final date = DateTime(month.year, month.month, day);
        final key = DateHelper.formatDate(date);
        final raw = cached?[key];
        final mark = marks[key];
        final value = raw == null
            ? null
            : mark == null
            ? Map<String, dynamic>.from(raw)
            : CalendarMarkMerge.applyMark(raw, mark);
        if (value != null) merged[key] = value;

        // 调休以计划和已确认的日类型为准；仅缺少安排时才回退周一至周五。
        final trustedType =
            value != null &&
            (value['isManual'] == true ||
                SmartDayTypeHelper.parseDataSourceStatus(
                      value[SmartDayTypeHelper.dataSourceStatusKey],
                    ) ==
                    DayDataSourceStatus.apiConfirmed);
        final manualType = mark == null || mark['isManual'] == false
            ? null
            : mark['type'];
        final workedType =
            trustedType &&
                _isWorkingType(value['type']) &&
                value['hours'] is num &&
                (value['hours'] as num) > 0
            ? value['type']
            : null;
        final type =
            (value != null && value['isManual'] == true
                ? value['type']
                : null) ??
            (value == null ? manualType : null) ??
            workedType ??
            holidayPlan[key] ??
            (trustedType ? value['type'] : null) ??
            value?['type'] ??
            (date.weekday <= 5
                ? AppConstants.typeWorkday
                : AppConstants.typeRestDay);
        if (_isWorkingType(type)) foundLastWorkday = date;
      }
      // 全月没有工作日时仍在月末核对，避免已填的异常工时永远没有入口。
      lastWorkday = foundLastWorkday ?? monthEnd;

      if (normalizedMonth.isAfter(end)) {
        return unavailable('未来月份尚无完整实际工时，暂不能生成建议');
      }
      if (team == null || team.isEmpty || cached == null) {
        return unavailable('请先同步本月考勤，实际工时尚未完整');
      }
      if (await _storage.loadMonthlyHoursCalculationVersion(team, monthKey) !=
          StorageService.monthlyHoursCalculationVersion) {
        return unavailable('精度已升级，请全量同步本月考勤后再核对');
      }
      if (cached.keys.any((key) => !_isDateInMonth(key, monthKey))) {
        return unavailable('考勤缓存日期异常，请重新同步本月考勤');
      }

      // 原有读取器会滤掉无法解析的值；平衡不能把被滤掉的污染记录当成0。
      final verifiedScope = await _storage.loadBossCredentialScope();
      final bossSnapshot = await _storage.loadBossMonthSnapshot(
        monthKey,
        now: moment,
        expectedScope: verifiedScope,
      );
      if (!bossSnapshot.consistent) {
        return unavailable('读取期间华天工时已更新，请刷新建议');
      }
      if (!bossSnapshot.isValid) {
        return unavailable('华天已填工时缓存不完整或异常，请重新同步本月工时');
      }
      final boss = bossSnapshot.hours;
      if (boss.keys.any((key) => !_isDateInMonth(key, monthKey))) {
        return unavailable('华天已填报日期异常，请重新同步本月工时');
      }
      final objectIds = await _storage.loadWorkLogObjectIds();
      final anomalyContext = await AttendanceBaselineService(
        storage: _storage,
      ).loadContext(teamNo: team, referenceDate: moment, extraMonthRows: merged);
      final actual = <String, int>{};
      final reported = <String, int>{};
      final blockingAnomalies = <AttendanceAnomaly>[];
      var excludedToday = false;
      String? excludedTodayReason;
      for (var day = 1; day <= monthEnd.day; day++) {
        final date = DateTime(month.year, month.month, day);
        final key = DateHelper.formatDate(date);
        final reportedValue = parseHundredths(
          boss[key] ?? 0,
          enforceDailyLimit: false,
        );
        if (reportedValue == null) {
          return unavailable('$key 的华天已填工时异常，请重新同步');
        }
        // 0 小时的已知记录也属于已填日志，不能推荐再创建一条。
        final isReported = reportedValue > 0 || objectIds.containsKey(key);
        if (date.isAfter(end)) {
          // 批量补填只均衡已结束的日期。当天考勤和已填额度留在今日。
          if (date.isAfter(today) && isReported) {
            return unavailable('$key 已有填报，但实际工时尚未完成，暂不能平衡');
          }
          continue;
        }

        final isToday = DateHelper.isSameDay(date, today);
        final value = merged[key];
        final fullyCorrected = CalendarMarkMerge.isFullyCorrected(value);
        final isAttendanceConfirmed =
            value != null &&
            (fullyCorrected ||
                value['isManual'] == true ||
                SmartDayTypeHelper.parseDataSourceStatus(
                      value[SmartDayTypeHelper.dataSourceStatusKey],
                    ) ==
                    DayDataSourceStatus.apiConfirmed);
        final effIn = value == null
            ? null
            : CalendarMarkMerge.effectiveCheckIn(value);
        final effOut = value == null
            ? null
            : CalendarMarkMerge.effectiveCheckOut(value);
        final todayIncomplete =
            isToday &&
            (!isAttendanceConfirmed ||
                (!fullyCorrected && _hasPunch(effIn) != _hasPunch(effOut)));

        if (todayIncomplete) {
          if (!bossSnapshot.confirmedDates.contains(key)) {
            return unavailable('$key 的华天已填报状态待确认，请刷新本月华天工时');
          }
          if (verifiedScope != null && !bossSnapshot.ownedDates.contains(key)) {
            return unavailable('$key 的华天工时尚未与当前账号核对，请刷新本月华天工时');
          }
          if (isReported) {
            final missingAnomaly = value == null
                ? null
                : AttendanceAnomalyDetector.detectDay(
                    dateStr: key,
                    dayData: value,
                    baseline: anomalyContext.baseline,
                    settings: anomalyContext.settings,
                    now: moment,
                  );
            final reason = !isAttendanceConfirmed
                ? '$key 已有填报，但考勤尚未确认，请先同步本月考勤'
                : _hasPunch(effIn) && !_hasPunch(effOut)
                ? '$key 已有填报，但尚未取得下班打卡，实际工时未完成，请完成后刷新'
                : '$key 已有填报，但打卡不完整，实际工时无法确认，请核对后刷新';
            return unavailable(
              reason,
              unhandledAnomalies: missingAnomaly == null
                  ? const []
                  : [missingAnomaly],
            );
          }
          // 今日尚未完成打卡且华天未填报：自动跳过今天，按今天之前的已完成日期均衡。
          excludedToday = true;
          excludedTodayReason = !isAttendanceConfirmed
              ? '今日（$key）考勤尚未确认且未填报，暂未计入本次均衡，后续再补填'
              : _hasPunch(effIn) && !_hasPunch(effOut)
              ? '今日（$key）尚未取得下班打卡且未填报，暂未计入本次均衡，后续再补填'
              : '今日（$key）打卡尚不完整且未填报，暂未计入本次均衡，后续再补填';
          continue;
        }

        if (!isAttendanceConfirmed) {
          return unavailable('$key 的考勤尚未确认，请先同步本月考勤');
        }
        final type = value['type'];
        if (!_isKnownType(type)) {
          return unavailable('$key 的工作日类型无法确认，请核对考勤');
        }
        if (!fullyCorrected && _hasPunch(effIn) != _hasPunch(effOut)) {
          final missingAnomaly = AttendanceAnomalyDetector.detectDay(
            dateStr: key,
            dayData: value,
            baseline: anomalyContext.baseline,
            settings: anomalyContext.settings,
            now: moment,
          );
          return unavailable(
            '$key 的打卡不完整，实际工时无法确认，请核对后刷新',
            unhandledAnomalies: missingAnomaly == null
                ? const []
                : [missingAnomaly],
          );
        }
        final effectiveHours = CalendarMarkMerge.effectiveHours(value);
        final hours = parseHundredths(effectiveHours);
        if (hours == null) {
          return unavailable('$key 的实际工时异常，请核对考勤');
        }
        actual[key] = _isWorkingType(type) ? hours : 0;
        if (!bossSnapshot.confirmedDates.contains(key)) {
          return unavailable('$key 的华天已填报状态待确认，请刷新本月华天工时');
        }
        if (verifiedScope != null && !bossSnapshot.ownedDates.contains(key)) {
          return unavailable('$key 的华天工时尚未与当前账号核对，请刷新本月华天工时');
        }
        if (isReported) {
          reported[key] = reportedValue;
        } else {
          // 仅拦截尚未提交华天的未处理问题日期，已提交的历史日期不阻塞后续新周报与月度均衡。
          final anomaly = AttendanceAnomalyDetector.detectDay(
            dateStr: key,
            dayData: value,
            baseline: anomalyContext.baseline,
            settings: anomalyContext.settings,
            now: moment,
          );
          if (anomaly != null) {
            blockingAnomalies.add(anomaly);
          }
        }
      }
      if (blockingAnomalies.isNotEmpty) {
        final preview = blockingAnomalies
            .take(3)
            .map((a) => '${a.dateStr}（${a.shortReason}）')
            .join('、');
        final suffix = blockingAnomalies.length > 3
            ? ' 等 ${blockingAnomalies.length} 天'
            : '';
        return unavailable(
          '发现未处理的考勤问题日期：$preview$suffix，请先纠正上班时长或确认如实记录后再生成建议',
          unhandledAnomalies: blockingAnomalies,
        );
      }
      if (team != await _storage.loadTeamNo() ||
          person != await _storage.loadPersonNo()) {
        return unavailable('读取期间团队已切换，请刷新建议');
      }
      if (revision != StorageService.bossHoursRevision) {
        return unavailable('读取期间华天工时已更新，请刷新建议');
      }
      final DateTime? balancedThrough = excludedToday
          ? (today.day > 1
                ? DateTime(month.year, month.month, today.day - 1)
                : null)
          : end;
      final plan = MonthlyReportBalance.calculate(
        actualByDate: actual,
        reportedByDate: reported,
      );
      return MonthlyReportSnapshot(
        month: normalizedMonth,
        asOf: moment,
        lastWorkday: lastWorkday,
        plan: plan,
        reviewScope: jsonEncode([team, person]),
        completedThrough: completedThrough,
        balancedThrough: balancedThrough,
        excludedToday: excludedToday,
        excludedTodayReason: excludedTodayReason,
        reportedByDate: Map.unmodifiable(reported),
        bossRevision: revision,
        fingerprint: jsonEncode([
          team,
          person,
          monthKey,
          balancedThrough == null
              ? null
              : DateHelper.formatDate(balancedThrough),
          excludedToday,
          DateHelper.formatDate(lastWorkday),
          actual,
          reported,
          revision,
        ]),
      );
    } catch (_) {
      return unavailable('月度数据读取失败，请刷新考勤与华天工时后重试');
    }
  }

  /// 采用前重新读取，跨日、工时变化、确认过期都要求重新核对。
  Future<bool> isCurrent(MonthlyReportSnapshot snapshot) async {
    if (!snapshot.isReady) return false;
    final cutoff = snapshot.completedThrough;
    final current = cutoff == null
        ? await load(snapshot.month)
        : await loadCompleted(snapshot.month, through: cutoff);
    return current.isReady && current.fingerprint == snapshot.fingerprint;
  }

  static bool _isDateInMonth(String key, String monthKey) {
    if (!key.startsWith('$monthKey-') || key.length != 10) return false;
    final parsed = DateTime.tryParse(key);
    return parsed != null && DateHelper.formatDate(parsed) == key;
  }

  static bool _hasPunch(Object? value) =>
      value is String && WorkTimeCalculator.parseTimeToMinutes(value) != null;

  static bool _isWorkingType(Object? type) =>
      type == AppConstants.typeWorkday ||
      type == AppConstants.typeOvertime ||
      type == AppConstants.typeBusinessTrip ||
      type == AppConstants.typeCustom;

  static bool _isKnownType(Object? type) =>
      _isWorkingType(type) ||
      type == AppConstants.typeLeave ||
      (type is String && SmartDayTypeHelper.isRestDayType(type));
}
