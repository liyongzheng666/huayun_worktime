import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hikiot_worktime/models/monthly_report_balance.dart';
import 'package:hikiot_worktime/services/monthly_report_balance_service.dart';
import 'package:hikiot_worktime/services/storage_service.dart';
import 'package:hikiot_worktime/widgets/monthly_report_reminder.dart';
import 'package:shared_preferences/shared_preferences.dart';

MonthlyReportSnapshot _value({
  int reported = 1020,
  int revision = 0,
  int day = 31,
  String? reason,
}) => MonthlyReportSnapshot(
  month: DateTime(2026, 10),
  asOf: DateTime(2026, 10, day, 20),
  lastWorkday: DateTime(2026, 10, 31),
  bossRevision: revision,
  fingerprint: 'proof-$revision',
  reviewScope: '["test","person"]',
  unavailableReason: reason,
  plan: reason != null
      ? null
      : MonthlyReportBalance.calculate(
          actualByDate: {'2026-10-01': 1020},
          reportedByDate: {'2026-10-01': reported},
        ),
);

class _Service extends MonthlyReportBalanceService {
  MonthlyReportSnapshot value = _value();
  @override
  DateTime get now => value.asOf;
  @override
  Future<MonthlyReportSnapshot> load(DateTime month, {DateTime? now}) async =>
      value;
}

class _ChangingStorage extends StorageService {
  _ChangingStorage(this.afterSave);
  final VoidCallback afterSave;

  @override
  Future<void> saveMonthReportReview(String month, String signature) async {
    await super.saveMonthReportReview(month, signature);
    afterSave();
  }
}

void main() {
  late _Service service;
  late GlobalKey<MonthlyReportReminderState> key;
  late StorageService storage;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    storage = StorageService();
    service = _Service();
    key = GlobalKey();
    await storage.saveTeamContext(teamNo: 'test', personNo: 'person');
  });
  Future<void> open(WidgetTester tester, {bool enabled = true}) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MonthlyReportReminder(
            key: key,
            service: service,
            reviewStorage: storage,
            autoPromptEnabled: enabled,
            synchronizeMonth: (_) async {},
            child: const Text('主页面'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('调休末日启动即使差额为零也弹核对，明确核对后重启不重复', (tester) async {
    await open(tester);
    expect(find.text('本月填报差额核对'), findsOneWidget);
    expect(find.text('一致，差额 0.00 小时'), findsOneWidget);
    expect(find.text('接受差额，本月不再提醒'), findsNothing);
    await tester.tap(find.text('我已核对'));
    await tester.pumpAndSettle();
    expect(
      await storage.loadMonthReportReview('2026-10'),
      service.value.reviewSignature,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    key = GlobalKey();
    await open(tester);
    expect(find.text('本月填报差额核对'), findsNothing);
  });

  testWidgets('卡片接受差额后，重启和当月差额变化都不再出现提醒', (tester) async {
    service.value = _value(reported: 1019);
    await open(tester, enabled: false);
    expect(find.text('月底填报核对'), findsOneWidget);
    await tester.tap(find.text('接受差额，本月不再提醒'));
    await tester.pumpAndSettle();
    expect(find.text('月底填报核对'), findsNothing);
    expect(await storage.loadMonthReportReview('2026-10'), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    key = GlobalKey();
    service.value = _value(reported: 999, revision: 2);
    await open(tester);
    expect(find.text('月底填报核对'), findsNothing);
    expect(find.text('本月填报差额核对'), findsNothing);
  });

  testWidgets('自动弹窗也可以接受差额，回到前台时不再弹', (tester) async {
    service.value = _value(reported: 1019);
    await open(tester);
    expect(find.text('本月填报差额核对'), findsOneWidget);
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('接受差额，本月不再提醒'),
      ),
    );
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('本月填报差额核对'), findsNothing);
    expect(find.text('月底填报核对'), findsNothing);
  });

  testWidgets('只是缓存证明版本变化不重弹，工时摘要变化会再弹', (tester) async {
    await open(tester);
    await tester.tap(find.text('我已核对'));
    await tester.pumpAndSettle();
    service.value = _value(revision: 99);
    await key.currentState!.refresh();
    await tester.pumpAndSettle();
    expect(find.text('本月填报差额核对'), findsNothing);
    service.value = _value(reported: 1000, revision: 100);
    await key.currentState!.refresh();
    await tester.pumpAndSettle();
    expect(find.text('少填 0.20 小时'), findsOneWidget);
    await tester.tap(find.text('稍后核对'));
    await tester.pumpAndSettle();
  });

  testWidgets('核对收据保存期间后台同步变化，关闭后不连续弹窗', (tester) async {
    final seen = service.value.reviewSignature;
    storage = _ChangingStorage(() => service.value = _value(reported: 1000));
    await open(tester);
    await tester.tap(find.text('我已核对'));
    await tester.pumpAndSettle();
    expect(await storage.loadMonthReportReview('2026-10'), seen);
    expect(find.text('本月填报差额核对'), findsNothing);
  });

  testWidgets('弹窗内刷新改变摘要后稍后核对，关闭后不重复弹窗', (tester) async {
    service.value = _value(reason: '请同步');
    await open(tester);
    service.value = _value();
    await tester.tap(find.text('刷新核对'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('稍后核对'));
    await tester.pumpAndSettle();
    expect(find.text('本月填报差额核对'), findsNothing);
    expect(await storage.loadMonthReportReview('2026-10'), isNull);
  });

  testWidgets('月末之前不弹，启动准备完成后才允许自动弹窗', (tester) async {
    service.value = _value(day: 30);
    await open(tester);
    expect(find.text('本月填报差额核对'), findsNothing);
    service.value = _value();
    await open(tester, enabled: false);
    expect(find.text('本月填报差额核对'), findsNothing);
    await open(tester, enabled: true);
    expect(find.text('本月填报差额核对'), findsOneWidget);
    await tester.tap(find.text('稍后核对'));
    await tester.pumpAndSettle();
  });

  testWidgets('未知月额弹待确认，稍后不记已核对，返回前台再提醒', (tester) async {
    service.value = _value(reason: '请先同步考勤');
    await open(tester);
    expect(find.text('待确认'), findsNWidgets(3));
    final button = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '我已核对'),
    );
    expect(button.onPressed, isNull);
    await tester.tap(find.text('稍后核对'));
    await tester.pumpAndSettle();
    expect(await storage.loadMonthReportReview('2026-10'), isNull);
    await key.currentState!.refresh();
    await tester.pumpAndSettle();
    expect(find.text('本月填报差额核对'), findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('本月填报差额核对'), findsOneWidget);
    await tester.tap(find.text('稍后核对'));
    await tester.pumpAndSettle();
  });

  testWidgets('其它模态页面打开时不抢焦点，返回后刷新再弹', (tester) async {
    await open(tester, enabled: false);
    final context = tester.element(find.text('主页面'));
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('原确认'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('返回'),
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    await open(tester, enabled: true);
    expect(find.text('本月填报差额核对'), findsNothing);
    await tester.tap(find.text('返回'));
    await tester.pumpAndSettle();
    await key.currentState!.refresh();
    await tester.pumpAndSettle();
    expect(find.text('本月填报差额核对'), findsOneWidget);
    await tester.tap(find.text('稍后核对'));
    await tester.pumpAndSettle();
  });
}
