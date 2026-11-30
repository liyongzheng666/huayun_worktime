import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hikiot_worktime/core/constants/constants.dart';
import 'package:hikiot_worktime/screens/work_log_screen.dart';
import 'package:hikiot_worktime/services/boss_hours_auto_refresh_service.dart';
import 'package:hikiot_worktime/services/boss_session_runner.dart';
import 'package:hikiot_worktime/services/monthly_report_balance_service.dart';
import 'package:hikiot_worktime/services/storage_service.dart';
import 'package:hikiot_worktime/services/work_log_repository.dart';
import 'package:hikiot_worktime/utils/date_helper.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('日志底栏发现较早漏报，去补填会选中该日', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final storage = StorageService();
    const team = 'test-team';
    final now = DateTime(2026, 9, 14, 10);
    final earlier = DateTime(2026, 9, 4);
    final month = DateHelper.formatMonth(now);
    await storage.saveToken('test-token');
    await storage.saveTeamContext(teamNo: team, personNo: 'test-person');
    await storage.saveMonthlyData(team, month, {
      for (var day = 1; day <= 14; day++)
        DateHelper.formatDate(DateTime(2026, 9, day)): {
          'hours': day == earlier.day ? 8.2 : 0,
          'type': AppConstants.typeWorkday,
          'dataSourceStatus': 'apiConfirmed',
        },
    });
    await storage.saveMonthlyHoursCalculationVersion(team, month);
    final loadedDates = <DateTime>[];
    final repo = WorkLogRepository(
      storage: storage,
      loadWorkHours: (date) async {
        loadedDates.add(date);
        return const WorkLogHours(hours: 8.2);
      },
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
    await tester.tap(find.byKey(const ValueKey('work-log-weekly-submit-action')));
    await tester.pumpAndSettle();

    expect(find.text('请先补填更早的日报'), findsOneWidget);
    expect(find.textContaining('2026-09-04'), findsOneWidget);
    expect(find.text('核对近一周日报'), findsNothing);
    await tester.tap(find.text('去补填'));
    await tester.pumpAndSettle();
    expect(loadedDates.last, earlier);
    expect(tester.takeException(), isNull);
  });
}
