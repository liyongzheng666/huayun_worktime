import '../models/attendance_anomaly.dart';
import '../models/monthly_report_balance.dart';
import '../utils/date_helper.dart';
import '../utils/work_log_csv_parser.dart';
import '../utils/work_log_submit_script.dart';
import 'monthly_report_balance_service.dart';
import 'storage_service.dart';
import 'work_log_repository.dart';

class WeeklyReportRow {
  const WeeklyReportRow({
    required this.entry,
    required this.actual,
    required this.suggested,
  });

  final WorkLogEntry entry;

  /// 百分之一小时，与月度均衡计划的整数口径一致。
  final int actual;
  final int suggested;
}

class WeeklyReportPlan {
  const WeeklyReportPlan({
    required this.start,
    required this.end,
    this.scope,
    this.rows = const [],
    this.blockedReason,
    this.snapshotsByMonth = const {},
    this.blockingAnomalies = const [],
    this.gapWarnings = const [],
    this.carryoverSummaries = const [],
    this.excludedTodayReason,
  });

  final DateTime start;
  final DateTime end;
  final String? scope;
  final List<WeeklyReportRow> rows;
  final String? blockedReason;
  final Map<String, MonthlyReportSnapshot> snapshotsByMonth;

  /// 拦截本次周报的未处理问题日期清单，供弹窗直接纠偏或确认。
  final List<AttendanceAnomaly> blockingAnomalies;

  /// 均衡后存在超 0.20 小时结转差距时的警报文案（不阻塞提交，由用户确认）。
  final List<String> gapWarnings;

  /// 本次涉及月份在均衡后的盈余 / 亏欠 / 已平衡明确摘要（无论是否超限均生成）。
  final List<MonthlyCarryoverSummary> carryoverSummaries;

  /// 当前周包含今天且今天打卡未完成被自动跳过时的提示说明。
  final String? excludedTodayReason;
}

/// 按页面当前选中的自然周（周一至周日），取该周内的逐日月度均衡建议。
class WeeklyReportPlanService {
  WeeklyReportPlanService({
    StorageService? storage,
    WorkLogRepository? repository,
    MonthlyReportBalanceService? balanceService,
  }) : _storage = storage ?? StorageService(),
       _repository = repository ?? WorkLogRepository(storage: storage),
       _balance =
           balanceService ?? MonthlyReportBalanceService(storage: storage);

  final StorageService _storage;
  final WorkLogRepository _repository;
  final MonthlyReportBalanceService _balance;

  Future<WeeklyReportPlan> load({
    DateTime? targetDate,
    Future<void> Function(DateTime month)? refreshMonth,
  }) async {
    final today = DateHelper.getWorkDate(now: _balance.now);
    final anchor = DateHelper.getWorkDate(now: targetDate ?? today);
    final start = DateHelper.mondayOf(anchor);
    final end = DateHelper.sundayOf(anchor);
    final startKey = DateHelper.formatDate(start);
    String? scope;

    WeeklyReportPlan blocked(
      String reason, {
      List<AttendanceAnomaly> anomalies = const [],
    }) => WeeklyReportPlan(
      start: start,
      end: end,
      scope: scope,
      blockedReason: reason,
      blockingAnomalies: List.unmodifiable(anomalies),
    );

    if (start.isAfter(today)) {
      return blocked('当前所选周尚未开始，暂不能批量填报');
    }

    final effectiveEnd = end.isAfter(today) ? today : end;
    final effectiveEndKey = DateHelper.formatDate(effectiveEnd);

    try {
      final authRevision = await _storage.loadAuthRevision();
      final team = await _storage.loadTeamNo();
      scope = await _storage.loadBossCredentialScope();
      if (scope == null || team == null) {
        return blocked('请先确认当前考勤账号和团队，再核对华天日报');
      }

      Future<bool> sameContext() async =>
          DateHelper.isSameDay(today, _balance.now) &&
          scope == await _storage.loadBossCredentialScope() &&
          authRevision == await _storage.loadAuthRevision();

      final entries = await _repository.loadAll();
      final months = <DateTime>[
        DateTime(start.year, start.month),
        if (effectiveEnd.year != start.year ||
            effectiveEnd.month != start.month)
          DateTime(effectiveEnd.year, effectiveEnd.month),
      ];

      final snapshots = <String, MonthlyReportSnapshot>{};
      for (final month in months) {
        final monthKey = DateHelper.formatMonth(month);
        await refreshMonth?.call(month);
        if (!await sameContext()) {
          return blocked('核对期间日期或账号已变化，请重新生成周计划');
        }
        final snapshot = await _balance.load(month);
        if (!snapshot.isReady) {
          return blocked(
            '$monthKey：${snapshot.unavailableReason ?? '考勤和华天工时尚未核对完成'}',
            anomalies: snapshot.unhandledAnomalies,
          );
        }
        snapshots[monthKey] = snapshot;
      }

      // 后续月份同步可能改变全局版本，全部刷新完后用同一版本复读。
      final revision = StorageService.bossHoursRevision;
      for (final month in months) {
        final monthKey = DateHelper.formatMonth(month);
        if (snapshots[monthKey]!.bossRevision != revision) {
          snapshots[monthKey] = await _balance.load(month);
        }
      }
      if (!await sameContext() ||
          revision != StorageService.bossHoursRevision) {
        return blocked('核对期间数据已变化，请重新生成周计划');
      }

      final rows = <WeeklyReportRow>[];
      final missing = <String>[];
      final gapWarnings = <String>[];
      final carryoverSummaries = <MonthlyCarryoverSummary>[];
      final todayInWeek = !today.isBefore(start) && !today.isAfter(end);
      String? excludedTodayReason;
      for (final snapshot in snapshots.values) {
        final monthKey = DateHelper.formatMonth(snapshot.month);
        if (!snapshot.isReady) {
          return blocked(
            '$monthKey：${snapshot.unavailableReason ?? '考勤和华天工时尚未核对完成'}',
            anomalies: snapshot.unhandledAnomalies,
          );
        }
        if (snapshot.reviewScope != scope) {
          return blocked('核对期间账号已变化，请重新生成周计划');
        }
        if (todayInWeek &&
            snapshot.excludedToday &&
            snapshot.month.year == today.year &&
            snapshot.month.month == today.month) {
          excludedTodayReason = snapshot.excludedTodayReason;
        }
        final plan = snapshot.plan!;
        var monthHasRows = false;
        for (final pending in plan.pendingActual.entries) {
          final date = pending.key;
          if (date.compareTo(startKey) < 0 ||
              date.compareTo(effectiveEndKey) > 0) {
            continue;
          }
          final suggested = plan.suggestions[date];
          if (suggested == null || suggested <= 0) {
            return blocked('$date 无法分配正工时，请先到整月工时建议核对');
          }
          final entry = entries[date];
          if (entry == null || entry.date != date) {
            missing.add(date);
            continue;
          }
          if (WorkLogSubmitScript.resolveLogType(entry.workType) == null) {
            return blocked('$date 的工作类型无法识别，请核对 CSV 后重新导入');
          }
          rows.add(
            WeeklyReportRow(
              entry: entry,
              actual: pending.value,
              suggested: suggested,
            ),
          );
          monthHasRows = true;
        }
        if (monthHasRows) {
          carryoverSummaries.add(
            MonthlyReportBalance.describeCarryover(
              plan,
              isFinalMonthEnd: snapshot.isFinalMonthEnd,
              prefix: monthKey,
            ),
          );
          if (plan.exceedsGapLimit) {
            gapWarnings.add(
              MonthlyReportBalance.gapAlertMessage(plan, prefix: monthKey),
            );
          }
        }
      }
      if (missing.isNotEmpty) {
        return blocked('${missing.join('、')} 缺少日报素材，请先导入包含这些日期的 CSV');
      }
      return WeeklyReportPlan(
        start: start,
        end: end,
        scope: scope,
        rows: List.unmodifiable(rows),
        snapshotsByMonth: Map.unmodifiable(snapshots),
        gapWarnings: List.unmodifiable(gapWarnings),
        carryoverSummaries: List.unmodifiable(carryoverSummaries),
        excludedTodayReason: excludedTodayReason,
      );
    } catch (_) {
      return blocked('暂时无法生成周计划，请同步相关月份的考勤与华天工时后重试');
    }
  }
}
