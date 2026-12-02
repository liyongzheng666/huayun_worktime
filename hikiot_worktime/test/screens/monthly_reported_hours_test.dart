import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:hikiot_worktime/core/constants/storage_keys.dart';
import 'package:hikiot_worktime/models/today_wrap_up.dart';
import 'package:hikiot_worktime/screens/work_log_screen.dart';
import 'package:hikiot_worktime/services/boss_hours_auto_refresh_service.dart';
import 'package:hikiot_worktime/services/boss_session_runner.dart';
import 'package:hikiot_worktime/services/work_log_repository.dart';
import 'package:hikiot_worktime/services/work_log_submit_service.dart';
import 'package:hikiot_worktime/utils/work_log_csv_parser.dart';
import 'package:hikiot_worktime/screens/monthly_calendar_screen.dart';
import 'package:hikiot_worktime/services/hikiot_api_client.dart';
import 'package:hikiot_worktime/services/platform_capabilities.dart';
import 'package:hikiot_worktime/services/storage_service.dart';
import 'package:hikiot_worktime/utils/date_helper.dart';
import 'package:hikiot_worktime/utils/haptic_utils.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Api extends HikiotApiClient {
  @override
  Future<Map<String, dynamic>?> getAccountDetail() async => {
    'teamInfoList': [
      {'teamNo': 'test-team', 'teamName': '测试团队', 'personNo': 'person'},
    ],
  };
  @override
  Future<bool> changeTeam(String teamNo) async => true;
  @override
  Future<Map<String, dynamic>?> getMonthlyAttendance(
    String month,
    String personNo,
  ) async => {
    'dailyRecords': [
      {
        'date': '$month-01',
        'hours': 8.0,
        'checkIn': '09:00',
        'checkOut': '18:00',
        'isRestDay': false,
        'dataSourceStatus': 'apiConfirmed',
      },
    ],
  };
  @override
  Future<Map<String, dynamic>?> getDailyAttendance(
    String date,
    String personNo,
  ) async => null;
}

class _UnusedWebView implements InAppWebViewController {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// 仅网页响应使用替身，提交后回读、存储通知与两个页面使用真实实现。
class _Submit extends WorkLogSubmitService {
  _Submit() : super(_UnusedWebView());
  int writes = 0;
  final reads = <String>[];
  @override
  Future<String?> runScript(String script, {bool logResult = true}) async {
    writes++;
    return '{"ok":true,"objectId":"WORKLOG_saved"}';
  }

  @override
  Future<double?> queryExistingHours(
    String date, {
    String? expectedUserId,
  }) async {
    reads.add(date);
    return 7.25;
  }
}

void main() {
  final storage = StorageService();
  late String scope;
  late int revision;
  late String month;
  late String date;
  late GlobalKey<MonthlyCalendarScreenState> screenKey;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PlatformCapabilities.debugOverride =
        const PlatformCapabilitiesOverride.android();
    await HapticUtils.setMode(HapticMode.off);
    FlutterSecureStorage.setMockInitialValues({});
    await storage.saveToken('test');
    await storage.saveTeamContext(teamNo: 'test-team', personNo: 'person');
    scope = (await storage.loadBossCredentialScope())!;
    revision = await storage.loadAuthRevision();
    month = DateHelper.formatMonth(DateTime.now());
    date = '$month-01';
    screenKey = GlobalKey<MonthlyCalendarScreenState>();
    await storage.saveBossHours(
      month,
      {date: 6.5},
      expectedScope: scope,
      expectedAuthRevision: revision,
    );
  });
  tearDown(() => PlatformCapabilities.debugOverride = null);

  Future<void> open(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(900, 1500));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: MonthlyCalendarScreen(
          key: screenKey,
          token: 'test',
          apiClient: _Api(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> detail(WidgetTester tester) async {
    final cell = find.descendant(
      of: find.byType(GridView),
      matching: find.text('1'),
    );
    await tester.ensureVisible(cell);
    await tester.pumpAndSettle();
    await tester.tap(cell);
    await tester.pumpAndSettle();
  }

  testWidgets('安卓其他页面更新日报合计后，月历无需网络或手动刷新即可读到新值', (tester) async {
    await open(tester);
    await storage.saveBossHoursForDate(
      date,
      7.25,
      expectedScope: scope,
      expectedAuthRevision: revision,
    );
    await tester.pumpAndSettle();
    await detail(tester);
    expect(find.textContaining('BOSS 已填 7.25h'), findsOneWidget);
    expect(find.textContaining('BOSS 已填 6.50h'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('月度明细打开时日报合计变化也立即更新，不用关掉重进', (tester) async {
    await open(tester);
    await detail(tester);
    expect(find.textContaining('BOSS 已填 6.50h'), findsOneWidget);
    await storage.saveBossHoursForDate(
      date,
      7.25,
      expectedScope: scope,
      expectedAuthRevision: revision,
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('BOSS 已填 7.25h'), findsOneWidget);
    expect(find.textContaining('BOSS 已填 6.50h'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('整月缓存仍新鲜时切回月度页也必须采用新日报合计', (tester) async {
    await open(tester);
    await storage.saveBossHours(
      month,
      {date: 7.25},
      expectedScope: scope,
      expectedAuthRevision: revision,
    );
    await screenKey.currentState!.refreshFromStorage();
    await tester.pumpAndSettle();
    await detail(tester);
    expect(find.textContaining('BOSS 已填 7.25h'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('保存后合计尚未确认时保留上次值并标明待确认', (tester) async {
    await open(tester);
    await detail(tester);
    await storage.markBossHoursDateChanged(
      date,
      expectedScope: scope,
      expectedAuthRevision: revision,
    );
    await tester.pumpAndSettle();
    expect(find.text('上次 BOSS 已填 6.50h，当前待确认'), findsOneWidget);
  });

  testWidgets('同月损坏保留已显示值，公开选择器切月往返后不复活旧月值', (tester) async {
    final current = DateTime.parse('$month-01');
    final previous = DateTime(current.year, current.month - 1);
    final prefs = await SharedPreferences.getInstance();
    await open(tester);
    await detail(tester);
    expect(find.textContaining('BOSS 已填 6.50h'), findsOneWidget);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();

    // 同月坏缓存不能用零覆盖最后一次可用显示。
    await prefs.setString(StorageKeys.bossHoursKey(month), 'broken-json');
    await prefs.setString(
      StorageKeys.bossHoursKey(DateHelper.formatMonth(previous)),
      'broken-json',
    );
    await screenKey.currentState!.refreshFromStorage();
    await tester.pumpAndSettle();
    await detail(tester);
    expect(find.textContaining('BOSS 已填 6.50h'), findsOneWidget);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();

    var selected = current;
    for (final target in [previous, current]) {
      final header = find.text(
        '${selected.year}年${selected.month.toString().padLeft(2, '0')}月',
      );
      await tester.ensureVisible(header);
      await tester.tap(header);
      await tester.pumpAndSettle();
      expect(find.text('选择年月'), findsOneWidget);
      if (target.year != selected.year) {
        await tester.tap(find.byType(DropdownButton<int>).first);
        await tester.pumpAndSettle();
        final year = find.text('${target.year}年').last;
        await tester.ensureVisible(year);
        await tester.tap(year);
        await tester.pumpAndSettle();
      }
      await tester.tap(find.byType(DropdownButton<int>).last);
      await tester.pumpAndSettle();
      final targetMonth = find.text('${target.month}月').last;
      await tester.ensureVisible(targetMonth);
      await tester.tap(targetMonth);
      await tester.pumpAndSettle();
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      selected = target;
      await detail(tester);
      expect(find.textContaining('BOSS 已填'), findsNothing);
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('确认当日未填报时显示未填报，不把零当成已填金额', (tester) async {
    await open(tester);
    await detail(tester);
    await storage.saveBossHoursForDate(
      date,
      0,
      expectedScope: scope,
      expectedAuthRevision: revision,
    );
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.textContaining('未填报'),
      ),
      findsOneWidget,
    );
    expect(find.textContaining('BOSS 已填 0.00h'), findsNothing);
    expect(find.textContaining('BOSS 已填 6.50h'), findsNothing);
  });

  testWidgets('完整月查询确认无该日记录时显示未填报，不补出已填0.00h', (tester) async {
    await open(tester);
    await storage.saveBossHours(
      month,
      {},
      expectedScope: scope,
      expectedAuthRevision: revision,
    );
    await tester.pumpAndSettle();
    await detail(tester);
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.textContaining('未填报'),
      ),
      findsOneWidget,
    );
    expect(find.textContaining('BOSS 已填 0.00h'), findsNothing);
  });

  testWidgets('零合计新增历史记录ID后，已打开详情改为核对记录而非未填报', (tester) async {
    await storage.saveBossHoursForDate(
      date,
      0,
      expectedScope: scope,
      expectedAuthRevision: revision,
    );
    await open(tester);
    await detail(tester);
    expect(find.text('BOSS 未填报'), findsOneWidget);
    await storage.bindWorkLogOwner('WORKLOG_history', scope, 'USER_fixture');
    await storage.saveWorkLogObjectId(date, 'WORKLOG_history');
    await screenKey.currentState!.refreshFromStorage();
    await tester.pumpAndSettle();
    expect(find.text('已有日报记录，工时待核对'), findsOneWidget);
    expect(find.text('BOSS 未填报'), findsNothing);
    expect(find.textContaining('BOSS 已填 0.00h'), findsNothing);
  });

  testWidgets('打开详情时切账号立即隐藏原工时及记录，即使缓存损坏', (tester) async {
    await storage.bindWorkLogOwner('WORKLOG_previous', scope, 'USER_A');
    await storage.saveWorkLogObjectId(date, 'WORKLOG_previous');
    await open(tester);
    await detail(tester);
    expect(find.textContaining('BOSS 已填 6.50h'), findsOneWidget);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(StorageKeys.bossHoursKey(month), 'broken-json');
    await storage.saveTeamContext(
      teamNo: 'test-team',
      personNo: 'other-person',
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('6.50h'), findsNothing);
    expect(find.text('已有日报记录，工时待核对'), findsNothing);
    expect(find.textContaining('待确认'), findsWidgets);
  });

  testWidgets('过期的零合计只显示待确认，不显示已填零或未填报', (tester) async {
    await storage.saveBossHoursForDate(
      date,
      0,
      expectedScope: scope,
      expectedAuthRevision: revision,
      refreshedAt: DateTime.now().subtract(const Duration(days: 1)),
    );
    await open(tester);
    await detail(tester);
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.textContaining('待确认'),
      ),
      findsOneWidget,
    );
    expect(find.textContaining('BOSS 已填 0.00h'), findsNothing);
    expect(find.text('BOSS 未填报'), findsNothing);
  });

  testWidgets('没有日报查询缓存时详情明确显示待确认', (tester) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(StorageKeys.bossHoursKey(month));
    await prefs.remove(StorageKeys.bossHoursDateConfirmedAtKey(date));
    await open(tester);
    await detail(tester);
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.textContaining('待确认'),
      ),
      findsOneWidget,
    );
    expect(find.textContaining('BOSS 已填 0.00h'), findsNothing);
    expect(find.text('BOSS 未填报'), findsNothing);
  });

  testWidgets('安卓一次真实提交编排贯通缓存、日志时长和月度明细，保持打卡工时独立', (tester) async {
    await tester.binding.setSurfaceSize(const Size(900, 1500));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var dayQueries = 0;
    var monthQueries = 0;
    final refresh = BossHoursAutoRefreshService(
      loadDay: (_) async {
        dayQueries++;
        return const BossSessionResult(BossSessionStatus.ok, 6.5);
      },
      loadMonth: (_) async {
        monthQueries++;
        return null;
      },
    );
    final logKey = GlobalKey<WorkLogScreenState>();
    await tester.pumpWidget(
      MaterialApp(
        home: IndexedStack(
          children: [
            MonthlyCalendarScreen(
              key: screenKey,
              token: 'test',
              apiClient: _Api(),
              bossAutoRefresh: refresh,
            ),
            WorkLogScreen(
              key: logKey,
              bossAutoRefresh: refresh,
              repository: WorkLogRepository(
                loadWorkHours: (_) async => const WorkLogHours(hours: 8),
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    await logKey.currentState!.handleWrapUpAction(
      DateTime.parse(date),
      TodayWrapUpAction.checkAttendance,
    );
    await tester.pumpAndSettle();
    final queriesBefore = (dayQueries, monthQueries);
    await storage.saveToken('test');
    await storage.saveTeamContext(teamNo: 'test-team', personNo: 'person');
    final service = _Submit();
    final result = await service.submit(
      identity: (
        scope: (await storage.loadBossCredentialScope())!,
        authRevision: await storage.loadAuthRevision(),
        userId: 'person',
      ),
      entry: WorkLogEntry(
        date: date,
        projectName: '测试项目',
        workType: '研发',
        stage: '无',
        activity: '无',
        title: '测试日报',
        content: '测试内容',
      ),
      actWork: '8.00',
      constants: const {'projectId': 'PROJECT_test', 'auditor': 'USER_test'},
    );
    await tester.pumpAndSettle();
    expect(result.status, WorkLogSubmitStatus.submitted);
    expect(service.writes, 1);
    expect(service.reads, [date]);
    expect((dayQueries, monthQueries), queriesBefore);
    expect(
      tester
          .widget<Text>(
            find.byKey(
              const ValueKey('reported-boss-hours'),
              skipOffstage: false,
            ),
          )
          .data,
      '7.25 小时',
    );
    expect(
      find.descendant(
        of: find
            .ancestor(
              of: find.text('打卡工时', skipOffstage: false),
              matching: find.byType(Column, skipOffstage: false),
            )
            .first,
        matching: find.text('8.00', skipOffstage: false),
      ),
      findsOneWidget,
    );
    await detail(tester);
    expect(find.textContaining('BOSS 已填 7.25h'), findsOneWidget);
    expect((await storage.loadBossHours(month))[date], 7.25);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await storage.saveBossHoursForDate(
      date,
      9,
      expectedScope: scope,
      expectedAuthRevision: revision,
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
