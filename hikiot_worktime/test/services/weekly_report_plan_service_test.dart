import 'package:flutter_test/flutter_test.dart';
import 'package:hikiot_worktime/core/constants/constants.dart';
import 'package:hikiot_worktime/services/monthly_report_balance_service.dart';
import 'package:hikiot_worktime/services/storage_service.dart';
import 'package:hikiot_worktime/services/weekly_report_plan_service.dart';
import 'package:hikiot_worktime/utils/date_helper.dart';
import 'package:hikiot_worktime/utils/work_log_csv_parser.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const team = 'test-team';
  final now = DateTime(2026, 9, 4, 11);
  late StorageService storage;
  late MonthlyReportBalanceService balance;
  late WeeklyReportPlanService service;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    storage = StorageService();
    await storage.saveToken('test-token');
    await storage.saveTeamContext(teamNo: team, personNo: 'test-person');
    balance = MonthlyReportBalanceService(storage: storage, clock: () => now);
    service = WeeklyReportPlanService(
      storage: storage,
      balanceService: balance,
    );
  });

  Future<void> saveReported(
    String month,
    Map<String, double> reports, {
    DateTime? refreshedAt,
  }) async {
    await storage.saveBossHours(
      month,
      reports,
      refreshedAt: refreshedAt ?? now,
      expectedAuthRevision: await storage.loadAuthRevision(),
      expectedScope: await storage.loadBossCredentialScope(),
    );
  }

  Future<void> seedMonth(
    DateTime month, {
    Map<int, double> actual = const {},
    Map<String, double> reported = const {},
    int? checkInOnlyDay,
    DateTime? refreshedAt,
  }) async {
    final monthKey = DateHelper.formatMonth(month);
    final end = DateTime(month.year, month.month + 1, 0).day;
    await storage.saveMonthlyData(team, monthKey, {
      for (var day = 1; day <= end; day++)
        DateHelper.formatDate(DateTime(month.year, month.month, day)): {
          'hours': actual[day] ?? 0.0,
          'type': AppConstants.typeWorkday,
          'dataSourceStatus': 'apiConfirmed',
          'checkIn': actual.containsKey(day) || day == checkInOnlyDay
              ? '08:00'
              : null,
          'checkOut': actual.containsKey(day) && day != checkInOnlyDay
              ? '18:00'
              : null,
        },
    });
    await storage.saveMonthlyHoursCalculationVersion(team, monthKey);
    await saveReported(monthKey, reported, refreshedAt: refreshedAt);
  }

  Future<void> seedEntries(List<String> dates) => storage.saveWorkLogEntries({
    for (final date in dates)
      date: WorkLogEntry(
        date: date,
        projectName: '项目',
        workType: '研发',
        stage: '阶段',
        activity: '活动',
        title: '日报',
        content: '实现功能',
      ).toJson(),
  });

  test('跨月自然周各月独立均衡，自动跳过未下班的今天且不纳入上周日期', () async {
    // 2026-09-04 为周五，所在自然周为 2026-08-31（周一）至 2026-09-06（周日）。
    // 2026-08-28 属于上一周，不应被纳入本次计划也不应拦截本周。
    await seedMonth(
      DateTime(2026, 8),
      actual: {28: 10.42, 31: 10.46},
      reported: {'2026-08-28': 10.40},
    );
    await seedMonth(
      DateTime(2026, 9),
      actual: {1: 8.13, 2: 8.16},
      reported: {'2026-09-02': 8.30},
      checkInOnlyDay: 4,
    );
    await seedEntries([
      '2026-08-28',
      '2026-08-31',
      '2026-09-01',
      '2026-09-04',
    ]);
    final refreshed = <DateTime>[];
    final plan = await service.load(
      refreshMonth: (month) async {
        refreshed.add(month);
        if (month.month == 9) {
          await saveReported('2026-09', {'2026-09-02': 8.30});
        }
      },
    );

    expect(plan.blockedReason, isNull);
    expect(plan.start, DateTime(2026, 8, 31));
    expect(plan.end, DateTime(2026, 9, 6));
    expect(refreshed, [DateTime(2026, 8), DateTime(2026, 9)]);
    expect(
      {for (final row in plan.rows) row.entry.date: row.suggested},
      {'2026-08-31': 1040, '2026-09-01': 800},
    );
    expect(plan.rows.first.actual, 1046);
    expect(plan.excludedTodayReason, isNotNull);
    expect(plan.excludedTodayReason, contains('2026-09-04'));
    final september = plan.snapshotsByMonth['2026-09']!;
    expect(september.plan!.carryover, -1);
    expect(plan.gapWarnings, isEmpty);
    expect(plan.carryoverSummaries, hasLength(2));
    expect(plan.carryoverSummaries[0].title, '2026-08 均衡后盈余 +0.08 小时（少填）');
    expect(plan.carryoverSummaries[1].title, '2026-09 均衡后亏欠 -0.01 小时（多填）');
    expect(await balance.isCurrent(september), isTrue);
    await saveReported('2026-09', {'2026-09-01': 8.0, '2026-09-02': 8.3});
    expect(await balance.isCurrent(september), isFalse);
  });

  test('跨年当周含已下班的今天时，仅加载当前月并将今天纳入待填列表', () async {
    final decNow = DateTime(2026, 12, 30, 19, 22);
    final decBalance = MonthlyReportBalanceService(
      storage: storage,
      clock: () => decNow,
    );
    final decService = WeeklyReportPlanService(
      storage: storage,
      balanceService: decBalance,
    );
    await seedMonth(
      DateTime(2026, 12),
      actual: {28: 10.66, 29: 12.08, 30: 9.80},
      reported: {'2026-12-28': 10.70, '2026-12-29': 12.10},
      refreshedAt: decNow,
    );
    await seedEntries(['2026-12-28', '2026-12-29', '2026-12-30']);

    final refreshed = <DateTime>[];
    final plan = await decService.load(
      targetDate: DateTime(2026, 12, 30),
      refreshMonth: (month) async => refreshed.add(month),
    );

    expect(plan.blockedReason, isNull);
    expect(plan.start, DateTime(2026, 12, 28));
    expect(plan.end, DateTime(2027, 1, 3));
    expect(refreshed, [DateTime(2026, 12)]);
    expect(plan.excludedTodayReason, isNull);
    expect(plan.rows.map((r) => r.entry.date).toList(), ['2026-12-30']);
    expect(plan.rows.single.actual, 980);
    expect(plan.rows.single.suggested, 970);
  });

  test('翻到历史周即填该历史周，不扫描更早月份也不受同月其他周未填日期阻塞', () async {
    final sepNow = DateTime(2026, 9, 18, 19);
    final sepBalance = MonthlyReportBalanceService(
      storage: storage,
      clock: () => sepNow,
    );
    final sepService = WeeklyReportPlanService(
      storage: storage,
      balanceService: sepBalance,
    );
    // 2026-07 存在历史未填记录，2026-09-14~18 也有未填记录。
    await seedMonth(DateTime(2026, 7), actual: {4: 8.0}, refreshedAt: sepNow);
    await seedMonth(
      DateTime(2026, 9),
      actual: {7: 10.42, 8: 10.37, 14: 9.10, 15: 9.10},
      refreshedAt: sepNow,
    );
    // 仅导入目标周（2026-09-07 ~ 2026-09-13）的 CSV，不要求其他周也有 CSV。
    await seedEntries(['2026-09-07', '2026-09-08']);

    final refreshed = <DateTime>[];
    final plan = await sepService.load(
      targetDate: DateTime(2026, 9, 8),
      refreshMonth: (month) async => refreshed.add(month),
    );
    final monthly = await sepBalance.load(DateTime(2026, 9));

    expect(plan.blockedReason, isNull);
    expect(plan.start, DateTime(2026, 9, 7));
    expect(plan.end, DateTime(2026, 9, 13));
    expect(refreshed, [DateTime(2026, 9)]);
    expect(plan.rows.map((r) => r.entry.date).toList(), [
      '2026-09-07',
      '2026-09-08',
    ]);
    for (final row in plan.rows) {
      expect(row.suggested, monthly.plan!.suggestions[row.entry.date]);
    }
  });

  test('翻到未来周时直接拦截且不触发华天刷新', () async {
    final refreshed = <DateTime>[];
    final plan = await service.load(
      targetDate: DateTime(2026, 9, 8),
      refreshMonth: (month) async => refreshed.add(month),
    );

    expect(plan.start, DateTime(2026, 9, 7));
    expect(plan.end, DateTime(2026, 9, 13));
    expect(plan.blockedReason, contains('尚未开始'));
    expect(plan.rows, isEmpty);
    expect(refreshed, isEmpty);
  });

  test('周报涉及月份均衡差距超 0.20 小时时返回警报，无待填行的跨月伙伴不误报', () async {
    await seedMonth(
      DateTime(2026, 8),
      actual: {30: 10.0, 31: 10.0},
      reported: {'2026-08-30': 10.5, '2026-08-31': 10.0},
    );
    await seedMonth(
      DateTime(2026, 9),
      actual: {1: 10.0, 2: 10.0},
      reported: {'2026-09-02': 10.5},
    );
    await seedEntries(['2026-09-01']);

    final plan = await service.load();
    expect(plan.blockedReason, isNull);
    expect(plan.rows, hasLength(1));
    expect(plan.rows.single.suggested, 980);
    expect(plan.gapWarnings, hasLength(1));
    expect(plan.gapWarnings.single, contains('2026-09'));
    expect(plan.gapWarnings.single, contains('0.30 小时'));
    expect(plan.gapWarnings.single, contains('超过 0.20 小时'));
    expect(plan.carryoverSummaries, hasLength(1));
    expect(plan.carryoverSummaries.single.title, '2026-09 均衡后亏欠 -0.30 小时（多填）');
    expect(plan.carryoverSummaries.single.exceedsLimit, isTrue);
  });

  test('逐笔提交后移除已填日期，剩余逐日均衡值保持一致', () async {
    await seedMonth(
      DateTime(2026, 8),
      actual: {31: 10.46},
    );
    await seedMonth(
      DateTime(2026, 9),
      actual: {1: 8.13, 2: 8.16, 3: 8.14},
    );
    await seedEntries([
      '2026-08-31',
      '2026-09-01',
      '2026-09-02',
      '2026-09-03',
    ]);
    final before = await service.load();
    expect(before.blockedReason, isNull);
    expect(before.rows.map((row) => row.suggested), [1040, 810, 820, 810]);

    await saveReported('2026-09', {'2026-09-01': 8.10});
    final after = await service.load();

    expect(after.blockedReason, isNull);
    expect(
      after.snapshotsByMonth['2026-09']!.reportedByDate['2026-09-01'],
      810,
    );
    expect(
      {for (final row in after.rows) row.entry.date: row.suggested},
      {'2026-08-31': 1040, '2026-09-02': 820, '2026-09-03': 810},
    );
  });

  test('本周存在无法分配正工时的日期，提示核对整月', () async {
    await seedMonth(DateTime(2026, 8), actual: {31: 0.06});
    // 该用例专门验证 0.06h 无法按 0.10h 步长分配正工时，先将该日确认为如实记录以通过异常拦截。
    await storage.saveSingleCalendarMark(team, '2026-08-31', {
      'isManual': false,
      'anomalyDismissed': true,
    });
    await seedMonth(DateTime(2026, 9));
    await seedEntries(['2026-08-31']);
    final plan = await service.load();

    expect(plan.blockedReason, contains('无法分配正工时'));
    expect(plan.rows, isEmpty);
  });

  test('缺少日报素材时显示缺少的日期，不能跳过缺失日期提交', () async {
    await seedMonth(DateTime(2026, 8), actual: {31: 8});
    await seedMonth(DateTime(2026, 9), actual: {1: 8});
    await seedEntries(['2026-08-31']);
    final plan = await service.load();

    expect(plan.blockedReason, contains('2026-09-01 缺少日报素材'));
    expect(plan.rows, isEmpty);
  });

  test('刷新期间更换账号时停止生成计划', () async {
    final plan = await service.load(
      refreshMonth: (_) async => storage.saveToken('changed-token'),
    );

    expect(plan.blockedReason, contains('账号已变化'));
    expect(plan.rows, isEmpty);
  });
}
