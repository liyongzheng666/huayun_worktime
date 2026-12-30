import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hikiot_worktime/core/constants/constants.dart';
import 'package:hikiot_worktime/screens/work_log_screen.dart';
import 'package:hikiot_worktime/services/boss_credentials_service.dart';
import 'package:hikiot_worktime/services/boss_hours_auto_refresh_service.dart';
import 'package:hikiot_worktime/services/boss_session_runner.dart';
import 'package:hikiot_worktime/services/monthly_report_balance_service.dart';
import 'package:hikiot_worktime/services/storage_service.dart';
import 'package:hikiot_worktime/services/work_log_repository.dart';
import 'package:hikiot_worktime/utils/date_helper.dart';
import 'package:hikiot_worktime/utils/work_log_csv_parser.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  Future<void> seedMonth(
    StorageService storage, {
    required String team,
    required DateTime month,
    required DateTime now,
    Map<String, double> hoursByDate = const {},
  }) async {
    final monthKey = DateHelper.formatMonth(month);
    final lastDay = DateTime(month.year, month.month + 1, 0).day;
    await storage.saveMonthlyData(team, monthKey, {
      for (var day = 1; day <= lastDay; day++)
        DateHelper.formatDate(DateTime(month.year, month.month, day)): {
          'hours':
              hoursByDate[DateHelper.formatDate(
                DateTime(month.year, month.month, day),
              )] ??
              0.0,
          'type': AppConstants.typeWorkday,
          'dataSourceStatus': 'apiConfirmed',
          'checkIn': hoursByDate.containsKey(
            DateHelper.formatDate(DateTime(month.year, month.month, day)),
          )
              ? '08:00'
              : null,
          'checkOut': hoursByDate.containsKey(
            DateHelper.formatDate(DateTime(month.year, month.month, day)),
          )
              ? '17:30'
              : null,
        },
    });
    await storage.saveMonthlyHoursCalculationVersion(team, monthKey);
    await storage.saveBossHours(
      monthKey,
      const {},
      refreshedAt: now,
      expectedAuthRevision: await storage.loadAuthRevision(),
      expectedScope: await storage.loadBossCredentialScope(),
    );
  }

  testWidgets('翻到上一周点批量填本周，严格按页面显示周弹出核对本周日报', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final storage = StorageService();
    const team = 'test-team';
    final today = DateHelper.getWorkDate();
    final now = DateTime(today.year, today.month, today.day, 19);
    final thisMonday = DateHelper.mondayOf(today);
    final prevMonday = DateTime(
      thisMonday.year,
      thisMonday.month,
      thisMonday.day - 7,
    );
    final prevSunday = DateHelper.sundayOf(prevMonday);
    final prevTuesday = DateTime(
      prevMonday.year,
      prevMonday.month,
      prevMonday.day + 1,
    );
    final prevTuesdayKey = DateHelper.formatDate(prevTuesday);
    final thisMondayKey = DateHelper.formatDate(thisMonday);

    await storage.saveToken('test-token');
    await storage.saveTeamContext(teamNo: team, personNo: 'test-person');
    await BossCredentialsService(
      storage: storage,
    ).bindCurrentSession(userName: 'tester');
    await storage.saveBossConstants({
      'projectId': 'P1',
      'projectName': '项目A',
      'auditor': 'A1',
      'auditorName': '审核人',
    });

    final months = <DateTime>{
      DateTime(prevMonday.year, prevMonday.month),
      DateTime(prevSunday.year, prevSunday.month),
      DateTime(thisMonday.year, thisMonday.month),
    };
    for (final month in months) {
      await seedMonth(
        storage,
        team: team,
        month: month,
        now: now,
        hoursByDate: {
          if (prevTuesdayKey.startsWith(DateHelper.formatMonth(month)))
            prevTuesdayKey: 8.56,
          if (thisMondayKey.startsWith(DateHelper.formatMonth(month)))
            thisMondayKey: 8.50,
        },
      );
    }
    await storage.saveWorkLogEntries({
      prevTuesdayKey: WorkLogEntry(
        date: prevTuesdayKey,
        projectName: '项目A',
        workType: '研发',
        stage: '开发',
        activity: '编码',
        title: '上一周任务标题',
        content: '完成上一周任务',
      ).toJson(),
      thisMondayKey: WorkLogEntry(
        date: thisMondayKey,
        projectName: '项目A',
        workType: '研发',
        stage: '开发',
        activity: '编码',
        title: '当周任务标题',
        content: '完成本周任务',
      ).toJson(),
    });

    final repo = WorkLogRepository(
      storage: storage,
      loadWorkHours: (_) async => const WorkLogHours(hours: 8.5),
    );
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: WorkLogScreen(
          repository: repo,
          monthlyBalanceService: MonthlyReportBalanceService(clock: () => now),
          bossAutoRefresh: BossHoursAutoRefreshService(
            now: () => now,
            loadDay: (_) async =>
                const BossSessionResult(BossSessionStatus.ok, 0.0),
            loadMonth: (_) async => const {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 向右滑一页，翻到上一周
    await tester.fling(find.byType(PageView), const Offset(300, 0), 1000);
    await tester.pumpAndSettle();

    // 工作日志主界面「整月建议」胶囊副标题实时透出该月均衡后盈余信息。
    expect(find.text('盈余 +0.06h'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('work-log-weekly-submit-action')));
    await tester.pumpAndSettle();

    expect(find.text('核对本周日报'), findsOneWidget);
    expect(find.text('核对近一周日报'), findsNothing);
    expect(find.text('请先补填更早的日报'), findsNothing);
    expect(
      find.text(
        '${DateHelper.formatDate(prevMonday)} 至 '
        '${DateHelper.formatDate(prevSunday)}',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('均衡后盈余 +0.06 小时（少填）'), findsOneWidget);
    expect(find.textContaining('上一周任务标题'), findsOneWidget);
    expect(find.textContaining('当周任务标题'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('翻到未来周点批量填本周，提示所选周尚未开始', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final storage = StorageService();
    const team = 'test-team';
    final today = DateHelper.getWorkDate();
    final now = DateTime(today.year, today.month, today.day, 19);

    await storage.saveToken('test-token');
    await storage.saveTeamContext(teamNo: team, personNo: 'test-person');

    final repo = WorkLogRepository(
      storage: storage,
      loadWorkHours: (_) async => const WorkLogHours(),
    );
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: WorkLogScreen(
          repository: repo,
          monthlyBalanceService: MonthlyReportBalanceService(clock: () => now),
          bossAutoRefresh: BossHoursAutoRefreshService(
            now: () => now,
            loadDay: (_) async =>
                const BossSessionResult(BossSessionStatus.ok, 0.0),
            loadMonth: (_) async => const {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 向左滑一页，翻到下一周（未来周）
    await tester.fling(find.byType(PageView), const Offset(-300, 0), 1000);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('work-log-weekly-submit-action')));
    await tester.pumpAndSettle();

    expect(find.text('本周日报'), findsOneWidget);
    expect(find.text('当前所选周尚未开始，暂不能批量填报'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
