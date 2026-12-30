import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hikiot_worktime/models/monthly_report_balance.dart';
import 'package:hikiot_worktime/services/monthly_report_balance_service.dart';
import 'package:hikiot_worktime/services/weekly_report_plan_service.dart';
import 'package:hikiot_worktime/utils/work_log_csv_parser.dart';
import 'package:hikiot_worktime/widgets/monthly_report_balance_dialog.dart';
import 'package:hikiot_worktime/widgets/weekly_report_dialog.dart';

const _actual = {'2026-11-01': 1042, '2026-11-02': 1037, '2026-11-03': 1041};

MonthlyReportSnapshot _snapshot({
  Map<String, int> actual = _actual,
  Map<String, int> reported = const {},
  String? unavailableReason,
  bool monthEnd = false,
  DateTime? balancedThrough,
  bool excludedToday = false,
  String? excludedTodayReason,
}) => MonthlyReportSnapshot(
  month: DateTime(2026, 11),
  asOf: DateTime(2026, 11, monthEnd ? 30 : 10),
  lastWorkday: DateTime(2026, 11, 30),
  balancedThrough: balancedThrough,
  excludedToday: excludedToday,
  excludedTodayReason: excludedTodayReason,
  plan: MonthlyReportBalance.calculate(
    actualByDate: actual,
    reportedByDate: reported,
  ),
  unavailableReason: unavailableReason,
  bossRevision: 0,
  fingerprint: 'test-snapshot',
);

class _Answer {
  int? value;
  bool returned = false;
}

Future<_Answer> _open(
  WidgetTester tester,
  MonthlyReportSnapshot snapshot, {
  String? selectedDate,
  double textScale = 1,
}) async {
  final answer = _Answer();
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(
          context,
        ).copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: Builder(
        builder: (context) => Scaffold(
          body: ElevatedButton(
            onPressed: () async {
              answer.value = await MonthlyReportBalanceDialog.show(
                context: context,
                snapshot: snapshot,
                selectedDate: selectedDate,
              );
              answer.returned = true;
            },
            child: const Text('查看'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('查看'));
  await tester.pumpAndSettle();
  return answer;
}

void main() {
  testWidgets('预览完整合计及未填日建议，关闭不采用且没有提交操作', (tester) async {
    final answer = await _open(tester, _snapshot());

    expect(find.text('月度填报工时建议'), findsOneWidget);
    expect(find.text('实际工作总工时'), findsOneWidget);
    expect(find.text('已填报总工时'), findsOneWidget);
    expect(find.text('未填日期可分配工时'), findsOneWidget);
    expect(find.text('本次建议合计'), findsOneWidget);
    expect(find.text('31.20 小时'), findsNWidgets(3));
    expect(find.text('建议 10.40'), findsNWidgets(3));
    expect(find.text('原工时 10.37'), findsOneWidget);
    expect(find.byType(FilledButton), findsNothing);
    expect(find.text('确认提交'), findsNothing);
    expect(answer.returned, isFalse);

    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(answer.returned, isTrue);
    expect(answer.value, isNull);
  });

  testWidgets('明确采用当前日期时返回整数建议，供原确认流程继续核对', (tester) async {
    final answer = await _open(tester, _snapshot(), selectedDate: '2026-11-02');
    expect(find.text('当前日期 · 2026-11-02'), findsOneWidget);
    expect(answer.returned, isFalse);

    await tester.tap(find.text('采用 2026-11-02 建议'));
    await tester.pumpAndSettle();
    expect(answer.returned, isTrue);
    expect(answer.value, 1040);
  });

  testWidgets('数据未确认时展示原因，即使有旧计划也不能采用', (tester) async {
    await _open(
      tester,
      _snapshot(unavailableReason: '华天工时已过期，请先同步本月数据'),
      selectedDate: '2026-11-02',
    );
    expect(find.text('华天工时已过期，请先同步本月数据'), findsOneWidget);
    expect(find.byType(FilledButton), findsNothing);
    expect(find.text('本次建议合计'), findsNothing);
  });

  testWidgets('多报且无待填日期时显示负差额并提示手动编辑已有日报', (tester) async {
    await _open(
      tester,
      _snapshot(
        actual: const {'2026-11-01': 1000},
        reported: const {'2026-11-01': 1100},
      ),
      selectedDate: '2026-11-01',
    );
    expect(find.text('均衡后亏欠（多填）'), findsOneWidget);
    expect(find.text('-1.00 小时'), findsNWidgets(2));
    expect(find.textContaining('未填日期无法继续抵扣'), findsOneWidget);
    expect(find.textContaining('手动编辑已填日报'), findsOneWidget);
    expect(find.byType(FilledButton), findsNothing);
  });

  testWidgets('没有未填日期但仍有超 0.20 小时差额时提示核对已有日报', (tester) async {
    await _open(
      tester,
      _snapshot(
        actual: const {'2026-11-01': 1000},
        reported: const {'2026-11-01': 950},
      ),
    );
    expect(find.textContaining('已没有可分配的未填日期'), findsOneWidget);
    expect(find.byType(FilledButton), findsNothing);
  });

  testWidgets('已填日期没有采用入口，差额在 ±0.20 小时内进入其他未填日期，超限则警报并保留限幅建议', (tester) async {
    await _open(
      tester,
      _snapshot(
        actual: const {'2026-11-01': 1000, '2026-11-02': 1000},
        reported: const {'2026-11-01': 950},
      ),
      selectedDate: '2026-11-01',
    );
    expect(find.text('建议 10.20'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('monthly-balance-gap-alert')),
      findsOneWidget,
    );
    expect(find.textContaining('超过 0.20 小时'), findsOneWidget);
    expect(find.textContaining('所选日期不在本次待填建议中'), findsOneWidget);
    expect(find.byType(FilledButton), findsNothing);
  });

  testWidgets('差额超过 0.20 小时触发警报时，仍按 ±0.20 小时限幅给出建议并允许采用', (tester) async {
    final answer = await _open(
      tester,
      _snapshot(
        actual: const {'2026-11-01': 1000, '2026-11-02': 1000},
        reported: const {'2026-11-01': 1050},
      ),
      selectedDate: '2026-11-02',
    );
    expect(
      find.byKey(const ValueKey('monthly-balance-gap-alert')),
      findsOneWidget,
    );
    expect(find.textContaining('均衡后亏欠 -0.30 小时（多填）'), findsOneWidget);
    expect(find.text('建议 9.80'), findsOneWidget);
    await tester.tap(find.text('采用 2026-11-02 建议'));
    await tester.pumpAndSettle();
    expect(answer.value, 980);
  });

  testWidgets('今日未下班被跳过时显示截至昨天与温和提示；选历史日可采用，选今日提示暂未计入', (tester) async {
    final answer = await _open(
      tester,
      _snapshot(
        balancedThrough: DateTime(2026, 11, 9),
        excludedToday: true,
        excludedTodayReason: '今日（2026-11-10）尚未取得下班打卡且未填报，暂未计入本次均衡，后续再补填',
      ),
      selectedDate: '2026-11-02',
    );
    expect(find.text('2026-11 · 截至 2026-11-09'), findsOneWidget);
    expect(find.textContaining('暂未计入本次均衡'), findsOneWidget);
    await tester.tap(find.text('采用 2026-11-02 建议'));
    await tester.pumpAndSettle();
    expect(answer.value, 1040);

    await _open(
      tester,
      _snapshot(
        balancedThrough: DateTime(2026, 11, 9),
        excludedToday: true,
        excludedTodayReason: '今日（2026-11-10）尚未取得下班打卡且未填报，暂未计入本次均衡，后续再补填',
      ),
      selectedDate: '2026-11-10',
    );
    expect(find.byType(FilledButton), findsNothing);
    expect(find.textContaining('暂未计入本次均衡'), findsNWidgets(2));
  });

  testWidgets('零建议保留在预览中并提示无需提交零工时日志', (tester) async {
    await _open(
      tester,
      _snapshot(
        actual: const {'2026-11-01': 100, '2026-11-02': 20},
        reported: const {'2026-11-01': 120},
      ),
      selectedDate: '2026-11-02',
    );
    expect(find.text('建议 0.00'), findsOneWidget);
    expect(find.textContaining('无需提交零工时日志'), findsOneWidget);
    expect(find.byType(FilledButton), findsNothing);
  });

  testWidgets('月底前保留盈余提示，月底预览提示最终舍弃不足步长部分', (tester) async {
    const actual = {'2026-11-01': 1042, '2026-11-02': 1037, '2026-11-03': 1047};
    await _open(tester, _snapshot(actual: actual));
    expect(
      find.byKey(const ValueKey('monthly-balance-carryover-card')),
      findsOneWidget,
    );
    expect(find.text('均衡后盈余 +0.06 小时（少填）'), findsOneWidget);
    expect(find.textContaining('先保留至后续工作日凑整补平'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();

    await _open(tester, _snapshot(actual: actual, monthEnd: true));
    expect(find.text('均衡后盈余 +0.06 小时（少填）'), findsOneWidget);
    expect(find.textContaining('建议最终舍弃'), findsOneWidget);
  });

  testWidgets('窄屏大字支持滚动至月末日期且保留采用操作', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final answer = await _open(
      tester,
      _snapshot(
        actual: {
          for (var day = 1; day <= 30; day++)
            '2026-11-${day.toString().padLeft(2, '0')}': 1000,
        },
      ),
      selectedDate: '2026-11-30',
      textScale: 2,
    );
    expect(tester.takeException(), isNull);
    final scrollable = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(Scrollable),
    );
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('monthly-balance-2026-11-30')),
      250,
      scrollable: scrollable.first,
    );
    expect(find.text('当前日期 · 2026-11-30'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('采用 2026-11-30 建议'));
    await tester.pumpAndSettle();
    expect(answer.value, 1000);
    expect(tester.takeException(), isNull);
  });

  testWidgets('窄屏大字展示超 0.20 小时警报与今日跳过说明无溢出，周报确认弹窗同步展示警报', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final answer = await _open(
      tester,
      _snapshot(
        actual: const {'2026-11-01': 1000, '2026-11-02': 1000},
        reported: const {'2026-11-01': 1050},
        balancedThrough: DateTime(2026, 11, 9),
        excludedToday: true,
        excludedTodayReason: '今日（2026-11-10）尚未取得下班打卡且未填报，暂未计入本次均衡，后续再补填',
      ),
      selectedDate: '2026-11-02',
      textScale: 2,
    );
    expect(
      find.byKey(const ValueKey('monthly-balance-gap-alert')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('采用 2026-11-02 建议'));
    await tester.pumpAndSettle();
    expect(answer.value, 980);

    bool? weeklyConfirmed;
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: const TextScaler.linear(2)),
          child: child!,
        ),
        home: Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () async {
                weeklyConfirmed = await WeeklyReportDialog.confirm(
                  context: context,
                  plan: WeeklyReportPlan(
                    start: DateTime(2026, 11, 1),
                    end: DateTime(2026, 11, 7),
                    rows: const [
                      WeeklyReportRow(
                        entry: WorkLogEntry(
                          date: '2026-11-02',
                          projectName: '项目A',
                          workType: '研发',
                          stage: '开发',
                          activity: '编码',
                          title: '日报',
                          content: '内容',
                        ),
                        actual: 1000,
                        suggested: 980,
                      ),
                    ],
                    gapWarnings: const [
                      '2026-11 警报：已按单日 ±0.20 小时上限分配，均衡后亏欠 -0.30 小时（多填，超过 0.20 小时），累计填报比实际打卡多 0.30 小时，请核对已填日报或由后续工作日继续少填抵扣。',
                    ],
                  ),
                  constantsByProject: const {
                    '项目A': {'projectName': '项目A', 'auditorName': '审核人'},
                  },
                );
              },
              child: const Text('打开周报'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开周报'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('weekly-report-gap-alert')), findsOneWidget);
    expect(find.textContaining('0.30 小时'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('确认填报 1 份'));
    await tester.pumpAndSettle();
    expect(weeklyConfirmed, isTrue);
  });

  testWidgets('周报确认弹窗在未超 0.20 小时时也明确展示盈余/亏欠卡片且窄屏大字无溢出', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final plan = MonthlyReportBalance.calculate(
      actualByDate: const {'2026-11-01': 1000, '2026-11-02': 1000},
      reportedByDate: const {'2026-11-01': 1032},
    );
    final summary = MonthlyReportBalance.describeCarryover(
      plan,
      prefix: '2026-11',
    );
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: const TextScaler.linear(2)),
          child: child!,
        ),
        home: Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () async {
                await WeeklyReportDialog.confirm(
                  context: context,
                  plan: WeeklyReportPlan(
                    start: DateTime(2026, 11, 2),
                    end: DateTime(2026, 11, 8),
                    rows: const [
                      WeeklyReportRow(
                        entry: WorkLogEntry(
                          date: '2026-11-02',
                          projectName: '项目A',
                          workType: '研发',
                          stage: '开发',
                          activity: '编码',
                          title: '日报',
                          content: '内容',
                        ),
                        actual: 1000,
                        suggested: 980,
                      ),
                    ],
                    carryoverSummaries: [summary],
                  ),
                  constantsByProject: const {
                    '项目A': {'projectName': '项目A', 'auditorName': '审核人'},
                  },
                );
              },
              child: const Text('打开周报'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开周报'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('weekly-report-carryover-0')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('weekly-report-gap-alert')), findsNothing);
    expect(find.text('2026-11 均衡后亏欠 -0.12 小时（多填）'), findsOneWidget);
    expect(find.textContaining('留待后续工作日少填抵扣'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
