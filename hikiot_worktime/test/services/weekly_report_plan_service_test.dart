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

  Future<void> saveReported(String month, Map<String, double> reports) async {
    await storage.saveBossHours(
      month,
      reports,
      refreshedAt: now,
      expectedAuthRevision: await storage.loadAuthRevision(),
      expectedScope: await storage.loadBossCredentialScope(),
    );
  }

  Future<void> seedMonth(
    DateTime month, {
    Map<int, double> actual = const {},
    Map<String, double> reported = const {},
    int? checkInOnlyDay,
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
    await saveReported(monthKey, reported);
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

  test('前七天跨月，各月独立均衡并跳过已填报和今天', () async {
    await seedMonth(
      DateTime(2026, 8),
      actual: {28: 10.42, 30: 10.37, 31: 10.46},
    );
    await seedMonth(
      DateTime(2026, 9),
      actual: {1: 8.13, 2: 8.16},
      reported: {'2026-09-02': 8.30, '2026-09-04': 3.50},
      checkInOnlyDay: 4,
    );
    await seedEntries([
      '2026-08-28',
      '2026-08-30',
      '2026-08-31',
      '2026-09-01',
      '2026-09-04',
    ]);
    final refreshed = <DateTime>[];
    final plan = await service.load(
      refreshMonth: (month) async {
        refreshed.add(month);
        if (month.month == 9) {
          await saveReported('2026-09', {
            '2026-09-02': 8.30,
            '2026-09-04': 3.50,
          });
        }
      },
    );

    expect(plan.blockedReason, isNull);
    expect(plan.start, DateTime(2026, 8, 28));
    expect(plan.end, DateTime(2026, 9, 3));
    expect(refreshed, [DateTime(2026, 8), DateTime(2026, 9)]);
    expect(
      {for (final row in plan.rows) row.entry.date: row.suggested},
      {
        '2026-08-28': 1040,
        '2026-08-30': 1040,
        '2026-08-31': 1040,
        '2026-09-01': 800,
      },
    );
    expect(plan.rows.first.actual, 1042);
    expect(plan.snapshotsByMonth['2026-08']!.plan!.remainder, 5);
    final september = plan.snapshotsByMonth['2026-09']!;
    expect(september.plan!.carryover, -1);
    expect(plan.gapWarnings, isEmpty);
    expect(september.reportedByDate, {'2026-09-02': 830});
    expect((await balance.load(DateTime(2026, 9))).isReady, isFalse);
    expect(await balance.isCurrent(september), isTrue);
    await saveReported('2026-09', {'2026-09-01': 8.0, '2026-09-02': 8.3});
    expect(await balance.isCurrent(september), isFalse);
  });

  test('周报涉及月份均衡差距超 0.20 小时时返回警报并保留限幅后的周报建议', () async {
    await seedMonth(DateTime(2026, 8));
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
    expect(plan.gapWarnings.single, contains('0.30 小时'));
    expect(plan.gapWarnings.single, contains('超过 0.20 小时'));
  });

  test('更早的缓存月份有漏报，即使缺少旧 CSV 也先提醒补旧周', () async {
    await seedMonth(DateTime(2026, 7), actual: {4: 8, 16: 8});
    await seedEntries(['2026-08-28']);
    final refreshed = <DateTime>[];
    final plan = await service.load(
      refreshMonth: (month) async => refreshed.add(month),
    );

    expect(plan.earlierDate, DateTime(2026, 7, 4));
    expect(plan.blockedReason, contains('2026-07-04'));
    expect(plan.rows, isEmpty);
    expect(refreshed, [DateTime(2026, 7)]);
  });

  test('逐笔提交后移除已填日期，剩余逐日均衡值保持一致', () async {
    await seedMonth(
      DateTime(2026, 8),
      actual: {28: 10.42, 30: 10.37, 31: 10.46},
    );
    await seedMonth(DateTime(2026, 9), actual: {1: 8.13});
    await seedEntries(['2026-08-28', '2026-08-30', '2026-08-31', '2026-09-01']);
    final before = await service.load();
    expect(before.blockedReason, isNull);
    expect(before.rows.map((row) => row.suggested), [1040, 1040, 1040, 810]);

    await saveReported('2026-08', {'2026-08-28': 10.40});
    final after = await service.load();

    expect(after.blockedReason, isNull);
    expect(
      after.snapshotsByMonth['2026-08']!.reportedByDate['2026-08-28'],
      before.rows.first.suggested,
    );
    expect(
      {for (final row in after.rows) row.entry.date: row.suggested},
      {for (final row in before.rows.skip(1)) row.entry.date: row.suggested},
    );
    expect(after.snapshotsByMonth['2026-08']!.plan!.remainder, 5);
  });

  test('历史 CSV 涉及的月份考勤未确认，不生成新一周的填报计划', () async {
    await seedEntries(['2026-07-13', '2026-08-28']);
    final plan = await service.load();

    expect(plan.earlierDate, isNull);
    expect(plan.blockedReason, contains('2026-07'));
    expect(plan.rows, isEmpty);
  });

  test('本周存在无法分配正工时的日期，提示核对整月', () async {
    await seedMonth(DateTime(2026, 8), actual: {28: 0.06});
    // 该用例专门验证 0.06h 无法按 0.10h 步长分配正工时，先将该日确认为如实记录以通过异常拦截。
    await storage.saveSingleCalendarMark(team, '2026-08-28', {
      'isManual': false,
      'anomalyDismissed': true,
    });
    await seedMonth(DateTime(2026, 9));
    await seedEntries(['2026-08-28']);
    final plan = await service.load();

    expect(plan.blockedReason, contains('无法分配正工时'));
    expect(plan.rows, isEmpty);
  });

  test('缺少日报素材时显示缺少的日期，不能跳过缺失日期提交', () async {
    await seedMonth(DateTime(2026, 8), actual: {28: 8, 31: 8});
    await seedMonth(DateTime(2026, 9));
    await seedEntries(['2026-08-28']);
    final plan = await service.load();

    expect(plan.blockedReason, contains('2026-08-31 缺少日报素材'));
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
