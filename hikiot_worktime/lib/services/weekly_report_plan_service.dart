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
    this.earlierDate,
    this.snapshotsByMonth = const {},
    this.blockingAnomalies = const [],
    this.gapWarnings = const [],
  });

  final DateTime start;
  final DateTime end;
  final String? scope;
  final List<WeeklyReportRow> rows;
  final String? blockedReason;
  final DateTime? earlierDate;
  final Map<String, MonthlyReportSnapshot> snapshotsByMonth;

  /// 拦截本次周报的未处理问题日期清单，供弹窗直接纠偏或确认。
  final List<AttendanceAnomaly> blockingAnomalies;

  /// 均衡后存在超 0.20 小时结转差距时的警报文案（不阻塞提交，由用户确认）。
  final List<String> gapWarnings;
}

/// 检查较早漏报后，取前七个自然日内的逐日月度均衡建议。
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
    Future<void> Function(DateTime month)? refreshMonth,
  }) async {
    final today = DateHelper.getWorkDate(now: _balance.now);
    final start = DateTime(today.year, today.month, today.day - 7);
    final end = DateTime(today.year, today.month, today.day - 1);
    final startKey = DateHelper.formatDate(start);
    final endKey = DateHelper.formatDate(end);
    String? scope;

    WeeklyReportPlan blocked(
      String reason, {
      DateTime? earlier,
      List<AttendanceAnomaly> anomalies = const [],
    }) => WeeklyReportPlan(
      start: start,
      end: end,
      scope: scope,
      blockedReason: reason,
      earlierDate: earlier,
      blockingAnomalies: List.unmodifiable(anomalies),
    );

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
      final cachedMonths = await _storage.loadCachedAttendanceMonths(team);
      final candidates = {
        DateHelper.formatMonth(start),
        DateHelper.formatMonth(end),
        ...cachedMonths,
        for (final date in entries.keys)
          if (date.length == 10 && date.compareTo(endKey) <= 0)
            date.substring(0, 7),
      };
      final months = <DateTime>[];
      for (final key in candidates) {
        final month = DateTime.tryParse('$key-01');
        if (month != null &&
            DateHelper.formatMonth(month) == key &&
            !month.isAfter(end)) {
          months.add(month);
        }
      }
      months.sort();

      final snapshots = <String, MonthlyReportSnapshot>{};
      for (final month in months) {
        final monthKey = DateHelper.formatMonth(month);
        await refreshMonth?.call(month);
        if (!await sameContext()) {
          return blocked('核对期间日期或账号已变化，请重新生成周计划');
        }
        final snapshot = await _balance.loadCompleted(month, through: end);
        if (!snapshot.isReady) {
          return blocked(
            '$monthKey：${snapshot.unavailableReason ?? '考勤和华天工时尚未核对完成'}',
            anomalies: snapshot.unhandledAnomalies,
          );
        }
        final earlier = snapshot.plan!.pendingActual.keys.firstWhere(
          (date) => date.compareTo(startKey) < 0,
          orElse: () => '',
        );
        if (earlier.isNotEmpty) {
          if (!await sameContext() ||
              snapshot.bossRevision != StorageService.bossHoursRevision) {
            return blocked('核对期间数据已变化，请重新生成周计划');
          }
          return blocked(
            '请先补填 $earlier 所在的一周',
            earlier: DateTime.parse(earlier),
          );
        }
        snapshots[monthKey] = snapshot;
      }

      // 后续月份同步可能改变全局版本，全部刷新完后用同一版本复读。
      final revision = StorageService.bossHoursRevision;
      for (final month in months) {
        final monthKey = DateHelper.formatMonth(month);
        if (snapshots[monthKey]!.bossRevision != revision) {
          snapshots[monthKey] = await _balance.loadCompleted(
            month,
            through: end,
          );
        }
      }
      if (!await sameContext() ||
          revision != StorageService.bossHoursRevision) {
        return blocked('核对期间数据已变化，请重新生成周计划');
      }

      final rows = <WeeklyReportRow>[];
      final missing = <String>[];
      final gapWarnings = <String>[];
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
        final plan = snapshot.plan!;
        if (plan.exceedsGapLimit) {
          gapWarnings.add(
            MonthlyReportBalance.gapAlertMessage(plan, prefix: monthKey),
          );
        }
        for (final pending in plan.pendingActual.entries) {
          final date = pending.key;
          if (date.compareTo(startKey) < 0) {
            return blocked('请先补填 $date 所在的一周', earlier: DateTime.parse(date));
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
      );
    } catch (_) {
      return blocked('暂时无法生成周计划，请同步相关月份的考勤与华天工时后重试');
    }
  }
}
