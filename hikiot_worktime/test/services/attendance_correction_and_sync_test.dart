import 'package:flutter_test/flutter_test.dart';
import 'package:hikiot_worktime/core/constants/constants.dart';
import 'package:hikiot_worktime/models/attendance_anomaly.dart';
import 'package:hikiot_worktime/services/daily_attendance_repository.dart';
import 'package:hikiot_worktime/services/monthly_attendance_repository.dart';
import 'package:hikiot_worktime/services/monthly_report_balance_service.dart';
import 'package:hikiot_worktime/services/punch_reminder_service.dart';
import 'package:hikiot_worktime/services/settings_repository.dart';
import 'package:hikiot_worktime/services/storage_service.dart';
import 'package:hikiot_worktime/services/weekly_report_plan_service.dart';
import 'package:hikiot_worktime/services/work_log_repository.dart';
import 'package:hikiot_worktime/utils/calendar_mark_merge.dart';
import 'package:hikiot_worktime/utils/date_helper.dart';
import 'package:hikiot_worktime/utils/work_log_csv_parser.dart';
import 'package:hikiot_worktime/widgets/attendance_correction_dialog.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const team = 'team-1';
  const person = 'person-1';

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final storage = StorageService();
    await storage.saveToken('token-1');
    await storage.saveTeamContext(teamNo: team, personNo: person);
  });

  group('同步防覆盖与今天单边锁上班时间自动衔接', () {
    test('全量同步与智能同步均不得覆盖已保存的双模式纠正工时', () async {
      final storage = StorageService();
      final repo = MonthlyAttendanceRepository(
        storage: storage,
        loadMonthlyAttendance: (_, _) async => {
          'dailyRecords': [
            {
              'date': '2026-12-22',
              'checkIn': '10:00',
              'checkOut': '18:00',
              'hours': 7.0,
              'isRestDay': false,
            },
            {
              'date': '2026-12-23',
              'checkIn': '08:00',
              'checkOut': null,
              'hours': 0.0,
              'isRestDay': false,
            },
          ],
        },
        loadDailyAttendance: (date, _) async => {
          'dailyDetail': {
            'shiftId': 1,
            'shiftName': '工作日',
            'shiftDetails': [
              date == '2026-12-22'
                  ? {'clockInTime': '10:00', 'clockOffTime': '18:00'}
                  : {'clockInTime': '08:00', 'clockOffTime': null},
            ],
          },
        },
      );

      final initial = await repo.loadMonth(
        teamNo: team,
        personNo: person,
        selectedMonth: DateTime(2026, 12),
        forceRefresh: true,
      );

      // 22 日按时间纠正为 08:00-18:00 (9.00h)，23 日直接纠正工时 8.55h
      final step1 = await repo.saveDurationCorrection(
        teamNo: team,
        selectedMonth: DateTime(2026, 12),
        currentData: initial.monthlyData,
        dateStr: '2026-12-22',
        checkIn: '08:00',
        checkOut: '18:00',
      );
      final step2 = await repo.saveDurationCorrection(
        teamNo: team,
        selectedMonth: DateTime(2026, 12),
        currentData: step1.monthlyData,
        dateStr: '2026-12-23',
        directHours: 8.55,
      );

      // 再次全量同步与智能更新
      final afterForce = await repo.forceRefreshMonth(
        teamNo: team,
        personNo: person,
        selectedMonth: DateTime(2026, 12),
      );
      expect(afterForce.monthlyData['2026-12-22']?['hours'], 9.0);
      expect(
        afterForce.monthlyData['2026-12-22']?['type'],
        AppConstants.typeWorkday,
      );
      expect(afterForce.monthlyData['2026-12-22']?['checkIn'], '10:00');
      expect(afterForce.monthlyData['2026-12-23']?['hours'], 8.55);
      expect(
        afterForce.monthlyData['2026-12-23']?['type'],
        AppConstants.typeWorkday,
      );

      final afterSmart = await repo.smartQuickUpdate(
        teamNo: team,
        personNo: person,
        selectedMonth: DateTime(2026, 12),
        currentData: step2.monthlyData,
        now: DateTime(2026, 12, 24, 10),
      );
      expect(afterSmart.monthlyData['2026-12-22']?['hours'], 9.0);
      expect(afterSmart.monthlyData['2026-12-23']?['hours'], 8.55);
    });

    test('今天白天单边锁上班 08:00，晚间刷新拿到真实 18:30 下班卡后自动算出 9.50H', () async {
      final storage = StorageService();
      var eveningPunched = false;
      final dailyRepo = DailyAttendanceRepository(
        storage: storage,
        loadDailyAttendance: (_, date, _) async => {
          'dailyDetail': {
            'shiftId': 1,
            'shiftName': '工作日',
            'shiftDetails': [
              {
                'clockInTime': '10:02',
                'clockOffTime': eveningPunched ? '18:30' : null,
              },
            ],
          },
        },
      );

      final today = DateTime(2026, 12, 25);
      final morning = await dailyRepo.load(today, workDate: today);
      expect(morning.dayData['hours'], 0.0);

      // 白天只纠正上班时间为 08:00，下班留空
      final corrected = await dailyRepo.saveDurationCorrection(
        selectedDate: today,
        currentData: morning.dayData,
        attendanceData: morning.attendanceData,
        checkIn: '08:00',
        checkOut: null,
        teamNo: team,
      );
      expect(corrected, isNotNull);
      expect(CalendarMarkMerge.effectiveCheckIn(corrected!.dayData), '08:00');
      expect(CalendarMarkMerge.effectiveCheckOut(corrected.dayData), isNull);
      expect(corrected.dayData['hours'], 0.0);

      // 晚间真实下班卡 18:30 到达，重新加载每日页
      eveningPunched = true;
      final evening = await dailyRepo.load(today, workDate: today);
      expect(CalendarMarkMerge.effectiveCheckIn(evening.dayData), '08:00');
      expect(CalendarMarkMerge.effectiveCheckOut(evening.dayData), '18:30');
      expect(evening.dayData['hours'], 9.5);
      expect(evening.dayData['checkIn'], '10:02');
      expect(evening.dayData['type'], AppConstants.typeWorkday);
    });
  });

  group('华天汇报对齐、均衡分级拦截与周条联动', () {
    Future<void> seedBalancedMonth(
      StorageService storage,
      DateTime now, {
      required Map<int, ({String? checkIn, String? checkOut, double hours})>
      days,
      Map<String, double> reported = const {},
    }) async {
      final monthKey = DateHelper.formatMonth(now);
      final lastDay = DateTime(now.year, now.month + 1, 0).day;
      await storage.saveMonthlyData(team, monthKey, {
        for (var d = 1; d <= lastDay; d++)
          DateHelper.formatDate(DateTime(now.year, now.month, d)): {
            'type': DateTime(now.year, now.month, d).weekday <= 5
                ? AppConstants.typeWorkday
                : AppConstants.typeRestDay,
            'hours': days[d]?.hours ?? 0.0,
            'apiHours': days[d]?.hours ?? 0.0,
            'checkIn': days[d]?.checkIn,
            'checkOut': days[d]?.checkOut,
            'isManual': false,
            'dataSourceStatus': d <= now.day ? 'apiConfirmed' : 'unknown',
          },
      });
      await storage.saveMonthlyHoursCalculationVersion(team, monthKey);
      await storage.saveBossHours(
        monthKey,
        reported,
        refreshedAt: now,
        expectedAuthRevision: await storage.loadAuthRevision(),
        expectedScope: await storage.loadBossCredentialScope(),
      );
    }

    test('未提交华天的问题日期拦截整月均衡与周报，已提交历史问题日期不阻塞；纠正后直接采用新工时', () async {
      final storage = StorageService();
      final now = DateTime(2026, 9, 10, 19);
      // 9-01~04 正常 08:00 上班形成中位数 08:00；
      // 9-07 已提交华天（早退 7.5h 未消标，不应阻塞）；
      // 9-08 未提交华天且 10:00 才打早卡（即使满 8.5h 也属疑似忘打早卡，应拦截！）
      await seedBalancedMonth(
        storage,
        now,
        days: {
          1: (checkIn: '08:00', checkOut: '17:30', hours: 8.5),
          2: (checkIn: '08:00', checkOut: '17:30', hours: 8.5),
          3: (checkIn: '08:00', checkOut: '17:30', hours: 8.5),
          4: (checkIn: '08:00', checkOut: '17:30', hours: 8.5),
          7: (checkIn: '08:00', checkOut: '16:30', hours: 7.5),
          8: (checkIn: '10:00', checkOut: '19:30', hours: 8.5),
          9: (checkIn: '08:00', checkOut: '17:30', hours: 8.5),
          10: (checkIn: '08:00', checkOut: '17:30', hours: 8.5),
        },
        reported: {
          '2026-09-01': 8.5,
          '2026-09-02': 8.5,
          '2026-09-03': 8.5,
          '2026-09-04': 8.5,
          '2026-09-07': 7.5,
        },
      );
      await storage.saveWorkLogEntries({
        for (final d in ['2026-09-08', '2026-09-09', '2026-09-10'])
          d: WorkLogEntry(
            date: d,
            projectName: '项目A',
            workType: '研发',
            stage: '开发',
            activity: '编码',
            title: '日报',
            content: '完成任务',
          ).toJson(),
      });

      final balanceService = MonthlyReportBalanceService(
        storage: storage,
        clock: () => now,
      );
      final weeklyService = WeeklyReportPlanService(
        storage: storage,
        balanceService: balanceService,
      );

      // 1. 9-08 未处理：整月均衡与周报均拦截，且 9-07（已报华天）不在拦截名单内
      final blockedSnapshot = await balanceService.load(DateTime(2026, 9));
      expect(blockedSnapshot.isReady, isFalse);
      expect(
        blockedSnapshot.unhandledAnomalies.map((a) => a.dateStr).toList(),
        ['2026-09-08'],
      );

      final blockedWeek = await weeklyService.load();
      expect(blockedWeek.blockedReason, contains('2026-09-08'));
      expect(
        blockedWeek.blockingAnomalies.map((a) => a.dateStr).toList(),
        ['2026-09-08'],
      );

      // 2. 将 9-08 上班时间纠正为 08:00 ~ 19:30 (10.50h) 后立即解除拦截并按 10.50h 均衡
      await storage.saveSingleCalendarMark(
        team,
        '2026-09-08',
        CalendarMarkMerge.buildTimeCorrectionMark(
          checkIn: '08:00',
          checkOut: '19:30',
        ),
      );

      final unblocked = await balanceService.load(DateTime(2026, 9));
      expect(unblocked.isReady, isTrue, reason: unblocked.unavailableReason);
      expect(unblocked.plan!.pendingActual['2026-09-08'], 1050);

      final readyWeek = await weeklyService.load();
      expect(readyWeek.blockedReason, isNull);
      expect(
        readyWeek.rows.map((r) => r.entry.date).toList(),
        ['2026-09-08', '2026-09-09', '2026-09-10'],
      );
      expect(
        readyWeek.rows
            .firstWhere((r) => r.entry.date == '2026-09-08')
            .suggested,
        1050,
      );

      // 3. WorkLogRepository 读取到纠正后的生效工时与标记
      final workLogRepo = WorkLogRepository(storage: storage);
      final local = await workLogRepo.loadLocalSnapshot(DateTime(2026, 9, 8));
      expect(local.draft.hours.hours, 10.5);
      expect(local.draft.hours.checkIn, '08:00');
      expect(local.draft.hours.hasManualCorrection, isTrue);
    });

    test('本地纠正工时与华天已填差超 0.1H 时触发对齐提示检测，差值 <= 0.1H 不误报', () async {
      final storage = StorageService();
      final scope = await storage.loadBossCredentialScope();
      final rev = await storage.loadAuthRevision();
      await storage.saveBossHours(
        '2026-12',
        {'2026-12-22': 7.5},
        refreshedAt: DateTime.now(),
        expectedScope: scope,
        expectedAuthRevision: rev,
      );
      await storage.saveWorkLogObjectIdsBatch(
        {'2026-12-22': 'WORKLOG_001'},
        scope: scope!,
        userId: 'USER_1',
      );

      final mismatch = await AttendanceCorrectionDialog.checkBossMismatch(
        dateStr: '2026-12-22',
        correctedHours: 9.0,
        storage: storage,
      );
      expect(mismatch, isNotNull);
      expect(mismatch!.bossHours, 7.5);
      expect(mismatch.canEditRecord, isTrue);

      final consistent = await AttendanceCorrectionDialog.checkBossMismatch(
        dateStr: '2026-12-22',
        correctedHours: 7.55,
        storage: storage,
      );
      expect(consistent, isNull);
    });
  });

  group('晚间/早间通知文案与设置持久化', () {
    test('晚间通知同步早退/未打下班卡/疑似漏早卡文案，且遵循当日手工纠正', () async {
      final storage = StorageService();
      final now = DateTime(2026, 12, 25, 18, 30);
      await storage.saveAttendanceAnomalySettings(
        const AttendanceAnomalySettings(
          enabled: true,
          manualBaselineStart: '08:00',
          lateThresholdMinutes: 60,
        ),
      );

      // 1. 有上班卡无下班卡 -> 询问是否早退或遗忘打卡
      final noCheckOut = await PunchReminderService.buildEveningNotificationMessage(
        {
          'dailyDetail': {
            'shiftId': 1,
            'shiftDetails': [
              {'clockInTime': '08:00', 'clockOffTime': null},
            ],
          },
        },
        storage: storage,
        now: now,
      );
      expect(noCheckOut.body, contains('早退或遗忘打卡'));

      // 2. 上下班齐全但不足 8H -> 提醒工时不足 8H 是否早退或遗忘打卡
      final shortMsg = await PunchReminderService.buildEveningNotificationMessage(
        {
          'dailyDetail': {
            'shiftId': 1,
            'shiftDetails': [
              {'clockInTime': '08:00', 'clockOffTime': '16:30'},
            ],
          },
        },
        storage: storage,
        now: now,
      );
      expect(shortMsg.body, contains('不足 8H'));
      expect(shortMsg.body, contains('早退或遗忘打卡'));

      // 3. 满 8.5H 但早上 10:00 才打 -> 提示核对是否早上忘打卡
      final lateFull = await PunchReminderService.buildEveningNotificationMessage(
        {
          'dailyDetail': {
            'shiftId': 1,
            'shiftDetails': [
              {'clockInTime': '10:00', 'clockOffTime': '19:30'},
            ],
          },
        },
        storage: storage,
        now: now,
      );
      expect(lateFull.body, contains('早上忘打卡'));

      // 4. 手工纠正今天工时为 9.00h 后，通知按纠正工时正常播报
      await storage.saveSingleCalendarMark(
        team,
        '2026-12-25',
        CalendarMarkMerge.buildTimeCorrectionMark(
          checkIn: '08:00',
          checkOut: '18:00',
        ),
      );
      final correctedMsg =
          await PunchReminderService.buildEveningNotificationMessage(
            {
              'dailyDetail': {
                'shiftId': 1,
                'shiftDetails': [
                  {'clockInTime': '10:00', 'clockOffTime': '18:00'},
                ],
              },
            },
            storage: storage,
            now: now,
          );
      expect(correctedMsg.body, contains('9.00 小时'));
      expect(correctedMsg.body, isNot(contains('早退')));
    });

    test('SettingsRepository 持久化与边界夹紧异常检测配置', () async {
      final repo = SettingsRepository();
      final defaults = await repo.load();
      expect(defaults.anomalySettings.enabled, isTrue);
      expect(defaults.anomalySettings.lateThresholdMinutes, 60);
      expect(defaults.anomalySettings.manualBaselineStart, isNull);

      await repo.saveAttendanceAnomalySettings(
        const AttendanceAnomalySettings(
          enabled: false,
          manualBaselineStart: '08:15',
          lateThresholdMinutes: 90,
        ),
      );
      final loaded = await repo.load();
      expect(loaded.anomalySettings.enabled, isFalse);
      expect(loaded.anomalySettings.manualBaselineStart, '08:15');
      expect(loaded.anomalySettings.lateThresholdMinutes, 90);
    });
  });
}
