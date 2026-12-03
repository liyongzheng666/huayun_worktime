import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:hikiot_worktime/core/constants/constants.dart';
import 'package:hikiot_worktime/screens/main_screen.dart';
import 'package:hikiot_worktime/screens/monthly_calendar_screen.dart';
import 'package:hikiot_worktime/screens/work_log_screen.dart';
import 'package:hikiot_worktime/services/boss_hours_auto_refresh_service.dart';
import 'package:hikiot_worktime/services/boss_session_runner.dart';
import 'package:hikiot_worktime/services/daily_attendance_repository.dart';
import 'package:hikiot_worktime/services/hikiot_api_client.dart';
import 'package:hikiot_worktime/services/monthly_report_balance_service.dart';
import 'package:hikiot_worktime/services/platform_capabilities.dart';
import 'package:hikiot_worktime/services/storage_service.dart';
import 'package:hikiot_worktime/services/team_context_service.dart';
import 'package:hikiot_worktime/utils/date_helper.dart';
import 'package:hikiot_worktime/utils/haptic_utils.dart';
import 'package:hikiot_worktime/widgets/week_strip.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _TrackingApiClient extends HikiotApiClient {
  int dailyCalls = 0;
  int monthCalls = 0;

  @override
  Future<Map<String, dynamic>?> getAccountDetail() async => {
    'nickName': '测试用户',
    'onLineTeamNo': 'test-team',
    'teamInfoList': [
      {'teamNo': 'test-team', 'teamName': '测试团队', 'personNo': 'test-person'},
    ],
  };

  @override
  Future<bool> changeTeam(String teamNo) async => true;

  @override
  Future<Map<String, dynamic>?> getMonthlyAttendance(
    String month,
    String personNo,
  ) async {
    monthCalls++;
    return {'dailyRecords': <dynamic>[]};
  }

  @override
  Future<Map<String, dynamic>?> getDailyAttendance(
    String date,
    String personNo,
  ) async {
    dailyCalls++;
    return {
      'dailyDetail': {
        'checkInTime': '09:00',
        'checkOutTime': '19:30',
        'workHours': 9.5,
      },
    };
  }
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({
      StorageKeys.onboardingCompleted: true,
    });
    await HapticUtils.setMode(HapticMode.off);
  });

  tearDown(() async {
    PlatformCapabilities.debugOverride = null;
    await HapticUtils.setMode(HapticMode.advanced);
  });

  group('TeamContextService 冗余团队切换优化', () {
    test('onLineTeamNo 与本地当前团队一致时跳过 POST team/change', () async {
      final storage = StorageService();
      await storage.saveSelectedTeam('team-2');
      await storage.saveTeamContext(
        teamNo: 'team-2',
        personNo: 'person-2',
        teamName: '旧团队名',
      );
      var changeCalls = 0;

      final service = TeamContextService(
        storage: storage,
        loadAccountDetail: () async => {
          'nickName': '新昵称',
          'onLineTeamNo': 'team-2',
          'teamInfoList': [
            {'teamNo': 'team-1', 'personNo': 'person-1', 'teamName': '一队'},
            {'teamNo': 'team-2', 'personNo': 'person-2', 'teamName': '二队'},
          ],
        },
        changeTeam: (_) async {
          changeCalls++;
          return true;
        },
      );

      final result = await service.initialize();
      expect(changeCalls, 0);
      expect(result.teamNo, 'team-2');
      expect(result.teamChanged, isFalse);
      expect(await storage.loadTeamName(), '二队');
      expect(await storage.loadUserName(), '新昵称');
    });

    test('onLineTeamNo 与本地团队不同时仍执行 changeTeam 激活', () async {
      final storage = StorageService();
      await storage.saveSelectedTeam('team-2');
      await storage.saveTeamContext(
        teamNo: 'team-2',
        personNo: 'person-2',
        teamName: '二队',
      );
      var changeCalls = 0;

      final service = TeamContextService(
        storage: storage,
        loadAccountDetail: () async => {
          'nickName': '测试用户',
          'onLineTeamNo': 'team-1',
          'teamInfoList': [
            {'teamNo': 'team-1', 'personNo': 'person-1', 'teamName': '一队'},
            {'teamNo': 'team-2', 'personNo': 'person-2', 'teamName': '二队'},
          ],
        },
        changeTeam: (_) async {
          changeCalls++;
          return true;
        },
      );

      await service.initialize();
      expect(changeCalls, 1);
    });
  });

  testWidgets('工作日志切换已确认历史日期时不发日请求且不触发全屏转圈，下拉才强刷', (tester) async {
    final storage = StorageService();
    final today = DateHelper.getWorkDate();
    final monday = DateTime(
      today.year,
      today.month,
      today.day,
    ).subtract(Duration(days: today.weekday - 1));
    final historyDate = today.weekday > 1
        ? monday
        : monday.subtract(const Duration(days: 7));
    final historyMonth = DateHelper.formatMonth(historyDate);

    await storage.saveToken('test-token');
    await storage.saveTeamContext(
      teamNo: 'test-team',
      personNo: 'test-person',
    );
    // 为历史周（含连续滑两周的兜底日期）写入已确认月度缓存，今天不写入以验证当天仍刷新。
    final seededByMonth = <String, Map<String, Map<String, dynamic>>>{};
    for (var offset = 1; offset <= 21; offset++) {
      final d = today.subtract(Duration(days: offset));
      final m = DateHelper.formatMonth(d);
      (seededByMonth[m] ??= {})[DateHelper.formatDate(d)] = {
        'type': AppConstants.typeWorkday,
        'hours': 9.25,
        'checkIn': '09:00',
        'checkOut': '19:15',
        'isManual': false,
        'dataSourceStatus': 'apiConfirmed',
      };
    }
    for (final entry in seededByMonth.entries) {
      await storage.saveMonthlyData('test-team', entry.key, entry.value);
    }
    await storage.saveBossHours(
      DateHelper.formatMonth(today),
      {},
      refreshedAt: today,
    );
    if (historyMonth != DateHelper.formatMonth(today)) {
      await storage.saveBossHours(historyMonth, {}, refreshedAt: today);
    }

    final requestedDates = <String>[];
    final dailyRepo = DailyAttendanceRepository(
      storage: storage,
      loadDailyAttendance: (token, date, personNo) async {
        requestedDates.add(date);
        return {
          'dailyDetail': {
            'checkInTime': '09:00',
            'checkOutTime': '19:15',
            'workHours': 9.25,
          },
        };
      },
    );

    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: WorkLogScreen(
          dailyRepository: dailyRepo,
          bossAutoRefresh: BossHoursAutoRefreshService(
            loadDay: (_) async =>
                const BossSessionResult(BossSessionStatus.ok, 0),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 初次停留在今天，请求今天 1 次。
    expect(requestedDates, [DateHelper.formatDate(today)]);
    requestedDates.clear();

    // 若历史日在同一周，通过周条直接点击；否则切到上一周。
    if (today.weekday > 1) {
      await tester.tap(
        find.descendant(
          of: find.byType(WeekStrip),
          matching: find.text('${historyDate.day}'),
        ),
      );
    } else {
      await tester.fling(find.byType(PageView), const Offset(400, 0), 1200);
    }
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.pumpAndSettle();

    // 已确认历史日期直接使用月度缓存工时，不再发单日 HTTP 请求。
    expect(requestedDates, isEmpty);
    expect(find.text('上班 09:00 · 下班 19:15'), findsOneWidget);

    final selectedKey = DateHelper.formatDate(
      tester.widget<WeekStrip>(find.byType(WeekStrip)).selectedDate,
    );
    // 用户显式下拉刷新时才重新请求远程考勤。
    await tester.fling(
      find.byKey(const ValueKey('work-log-scroll')),
      const Offset(0, 300),
      1000,
    );
    await tester.pumpAndSettle();
    expect(requestedDates, [selectedKey]);
  });

  testWidgets('冷启动停留在今日时不抢跑隐藏月度 BOSS WebView，切到月度复用今日确认结果', (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    PlatformCapabilities.debugOverride =
        const PlatformCapabilitiesOverride.ios();
    final storage = StorageService();
    final today = DateHelper.getWorkDate();
    final monthKey = DateHelper.formatMonth(today);
    final dateKey = DateHelper.formatDate(today);
    await storage.saveToken('test-token');
    await storage.saveSelectedTeam('test-team');
    await storage.saveTeamContext(
      teamNo: 'test-team',
      personNo: 'test-person',
    );
    await storage.saveMonthlyData('test-team', monthKey, {
      dateKey: {
        'type': AppConstants.typeWorkday,
        'hours': 8.0,
        'checkIn': '09:00',
        'checkOut': '18:00',
        'dataSourceStatus': 'apiConfirmed',
      },
    });
    await storage.saveMonthlyHoursCalculationVersion('test-team', monthKey);

    var bossMonthCalls = 0;
    final staleBoss = BossHoursAutoRefreshService(
      storage: storage,
      now: () => today,
      loadDay: (_) async => const BossSessionResult(BossSessionStatus.ok, 0),
      loadMonth: (_) async {
        bossMonthCalls++;
        return {};
      },
    );
    final api = _TrackingApiClient();
    final dailyRepo = DailyAttendanceRepository(
      storage: storage,
      loadDailyAttendance: (_, date, personNo) =>
          api.getDailyAttendance(date, personNo),
    );

    await tester.binding.setSurfaceSize(const Size(900, 1300));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: MainScreen(
          token: 'test-token',
          apiClient: api,
          dailyRepository: dailyRepo,
          monthlyBalanceService: MonthlyReportBalanceService(
            clock: () => DateTime(2026, 11, 10, 12),
          ),
        ),
      ),
    );
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    // 单独挂载不可见的 MonthlyCalendarScreen，验证冷启动缓存加载不触发 BOSS 整月查询。
    final monthlyKey = GlobalKey<MonthlyCalendarScreenState>();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MonthlyCalendarScreen(
            key: monthlyKey,
            token: 'test-token',
            isActive: false,
            autoInitialize: false,
            apiClient: api,
            bossAutoRefresh: staleBoss,
          ),
        ),
      ),
    );
    await monthlyKey.currentState!.initializeUserContext();
    await monthlyKey.currentState!.refreshStartupMonth();
    await tester.pumpAndSettle();
    expect(bossMonthCalls, 0);

    // 同步今日已确认考勤快照到月度页：0 次额外日请求。
    final callsBeforeSync = api.dailyCalls;
    await monthlyKey.currentState!.syncConfirmedDayFromDaily(today, {
      'checkInTime': '09:00',
      'checkOutTime': '19:30',
      'hours': 9.5,
    });
    expect(api.dailyCalls, callsBeforeSync);
    final updated = await storage.loadMonthlyData('test-team', monthKey);
    expect(updated![dateKey]!['hours'], 9.5);
  });
}
