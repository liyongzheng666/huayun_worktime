import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hikiot_worktime/core/theme/app_skin.dart';
import 'package:hikiot_worktime/screens/work_log_screen.dart';
import 'package:hikiot_worktime/services/boss_hours_auto_refresh_service.dart';
import 'package:hikiot_worktime/services/boss_session_runner.dart';
import 'package:hikiot_worktime/services/storage_service.dart';
import 'package:hikiot_worktime/services/work_log_repository.dart';
import 'package:hikiot_worktime/utils/date_helper.dart';
import 'package:hikiot_worktime/utils/haptic_utils.dart';
import 'package:hikiot_worktime/widgets/week_strip.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _CountingWorkLogRepository extends WorkLogRepository {
  _CountingWorkLogRepository({super.loadWorkHours});

  int loadWeekCalls = 0;

  @override
  Future<List<WorkLogDaySummary>> loadWeek(DateTime anyDayInWeek) {
    loadWeekCalls++;
    return super.loadWeek(anyDayInWeek);
  }
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await StorageService().saveToken('test-token');
    await StorageService().saveTeamContext(
      teamNo: 'test-team',
      personNo: 'test-person',
    );
    await HapticUtils.setMode(HapticMode.off);
  });

  tearDown(() async {
    await HapticUtils.setMode(HapticMode.advanced);
  });

  Future<void> pumpRedesignedWorkLog(
    WidgetTester tester, {
    required Size size,
    double textScale = 1.0,
    bool withCsv = true,
  }) async {
    final today = DateHelper.getWorkDate();
    final dateStr = DateHelper.formatDate(today);
    final repo = WorkLogRepository(
      loadWorkHours: (_) async => const WorkLogHours(
        hours: 9.6,
        checkIn: '09:02',
        checkOut: '19:38',
      ),
    );
    if (withCsv) {
      await repo.importFromCsv(
        '日期,项目名称,BOSS工作类型,项目阶段,阶段活动,标题,工作内容\n'
        '$dateStr,华云工时移动客户端研发项目,研发任务,编码,客户端开发,工时统计与月度配平逻辑优化,完成工时与日志页面视觉重构\n',
        sourceName: 'worklog_sample.csv',
      );
    }

    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      MaterialApp(
        theme: AppSkin.defaultSkin.themeData,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: WorkLogScreen(
          repository: repo,
          bossAutoRefresh: BossHoursAutoRefreshService(
            loadDay: (_) async =>
                const BossSessionResult(BossSessionStatus.ok, 0),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('方案 B 展示顶栏菜单、快捷双胶囊、合一确认单与单行底栏', (tester) async {
    await pumpRedesignedWorkLog(tester, size: const Size(390, 844));

    expect(find.text('导入 CSV'), findsOneWidget);
    expect(find.text('已载入 1 条'), findsOneWidget);
    expect(find.text('尚未导入日志 CSV'), findsNothing);

    expect(
      find.byKey(const ValueKey('work-log-monthly-balance-action')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('work-log-weekly-submit-action')),
      findsOneWidget,
    );
    expect(find.text('整月建议'), findsOneWidget);
    expect(find.text('批量填本周'), findsOneWidget);
    expect(find.text('当前周均衡补填'), findsOneWidget);
    expect(find.text('近一周均衡补填'), findsNothing);

    expect(find.text('9.60'), findsOneWidget);
    expect(find.text('上班 09:02 · 下班 19:38'), findsOneWidget);
    expect(find.text('客户端开发'), findsOneWidget);
    expect(find.byTooltip('复制日志内容'), findsOneWidget);
    expect(find.byTooltip('复制工作时长'), findsNothing);

    expect(find.text('BOSS'), findsOneWidget);
    expect(find.text('一键填报近一周日报'), findsNothing);

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(find.text('BOSS 登录与密码记忆'), findsOneWidget);
    expect(find.text('BOSS 提交配置'), findsOneWidget);
    expect(find.text('打开 BOSS 网页'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('320px 窄屏与 1.4 倍字体下无布局溢出', (tester) async {
    await pumpRedesignedWorkLog(
      tester,
      size: const Size(320, 640),
      textScale: 1.4,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('未导入 CSV 时显示引导并保持单行底栏提示', (tester) async {
    await pumpRedesignedWorkLog(
      tester,
      size: const Size(390, 844),
      withCsv: false,
    );
    expect(find.text('尚未导入日志 CSV'), findsOneWidget);
    expect(find.text('选择 CSV 文件'), findsOneWidget);
    expect(find.text('请先导入日志 CSV'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('长日志向上滑到底部再滑回不会销毁或重读周条', (tester) async {
    final today = DateHelper.getWorkDate();
    final dateStr = DateHelper.formatDate(today);
    final longContent = List.generate(
      40,
      (index) => '第 ${index + 1} 行：验证长日志向上滑动到底部与回弹不销毁周条组件',
    ).join('\n');
    final repo = _CountingWorkLogRepository(
      loadWorkHours: (_) async => const WorkLogHours(
        hours: 9.6,
        checkIn: '09:02',
        checkOut: '19:38',
      ),
    );
    await repo.importFromCsv(
      '日期,项目名称,BOSS工作类型,项目阶段,阶段活动,标题,工作内容\n'
      '$dateStr,华云工时移动客户端研发项目,研发任务,编码,客户端开发,长日志滚动回归测试,"$longContent"\n',
      sourceName: 'long_worklog.csv',
    );

    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      MaterialApp(
        theme: AppSkin.defaultSkin.themeData.copyWith(platform: TargetPlatform.iOS),
        home: WorkLogScreen(
          repository: repo,
          bossAutoRefresh: BossHoursAutoRefreshService(
            loadDay: (_) async =>
                const BossSessionResult(BossSessionStatus.ok, 0),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final initialCalls = repo.loadWeekCalls;
    expect(initialCalls, greaterThan(0));
    final weekStripState = tester.state<WeekStripState>(find.byType(WeekStrip));

    final scrollable = find.byKey(const ValueKey('work-log-scroll'));
    await tester.drag(scrollable, const Offset(0, -600));
    await tester.pumpAndSettle();
    await tester.drag(scrollable, const Offset(0, -600));
    await tester.pumpAndSettle();

    expect(find.byType(WeekStrip), findsOneWidget);
    expect(
      identical(tester.state<WeekStripState>(find.byType(WeekStrip)), weekStripState),
      isTrue,
    );
    expect(repo.loadWeekCalls, initialCalls);

    await tester.drag(scrollable, const Offset(0, 600));
    await tester.pumpAndSettle();
    await tester.drag(scrollable, const Offset(0, 600));
    await tester.pumpAndSettle();

    expect(
      identical(tester.state<WeekStripState>(find.byType(WeekStrip)), weekStripState),
      isTrue,
    );
    expect(repo.loadWeekCalls, initialCalls);
    expect(tester.takeException(), isNull);
  });
}
