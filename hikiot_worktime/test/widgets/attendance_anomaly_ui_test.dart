import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hikiot_worktime/core/constants/constants.dart';
import 'package:hikiot_worktime/models/attendance_anomaly.dart';
import 'package:hikiot_worktime/utils/calendar_mark_merge.dart';
import 'package:hikiot_worktime/utils/work_log_csv_parser.dart';
import 'package:hikiot_worktime/utils/work_log_edit_script.dart';
import 'package:hikiot_worktime/services/work_log_repository.dart';
import 'package:hikiot_worktime/widgets/attendance_correction_dialog.dart';
import 'package:hikiot_worktime/widgets/ios_workbench.dart';
import 'package:hikiot_worktime/widgets/work_log_confirm_dialog.dart';
import 'package:hikiot_worktime/widgets/work_log_edit_dialog.dart';

void main() {
  group('AttendanceCorrectionDialog 双模式纠正弹层', () {
    testWidgets('支持一键填入日常上班时间，今天允许下班留空单边锁早卡', (tester) async {
      AttendanceCorrectionResult? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () async {
                  result = await AttendanceCorrectionDialog.show(
                    context: context,
                    date: DateTime(2026, 12, 25),
                    now: DateTime(2026, 12, 25, 10, 15),
                    dayData: const {
                      'type': AppConstants.typeWorkday,
                      'checkIn': '10:02',
                      'checkOut': null,
                      'hours': 0.0,
                    },
                    baseline: const DailyCheckInBaseline(
                      autoMedianMinutes: 8 * 60,
                      sampleCount: 12,
                    ),
                  );
                },
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();

      // 点一键填入日常上班 08:00
      await tester.tap(find.byKey(const ValueKey('fill-baseline-checkin-chip')));
      await tester.pumpAndSettle();

      expect(find.textContaining('仅锁定上班时间为 08:00'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('correction-save-btn')));
      await tester.pumpAndSettle();

      expect(result, isNotNull);
      expect(result!.restoreOriginal, isFalse);
      expect(result!.isDirectHours, isFalse);
      expect(result!.checkIn, '08:00');
      expect(result!.checkOut, isNull);
    });

    testWidgets('直接输入工时严格两位截断，且窄屏 320px/1.4x 字体无溢出', (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      AttendanceCorrectionResult? result;
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: const TextScaler.linear(1.4)),
            child: child!,
          ),
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () async {
                  result = await AttendanceCorrectionDialog.show(
                    context: context,
                    date: DateTime(2026, 12, 24),
                    now: DateTime(2026, 12, 25, 10, 15),
                    dayData: const {
                      'type': AppConstants.typeWorkday,
                      'checkIn': '10:00',
                      'checkOut': null,
                      'hours': 0.0,
                      CalendarMarkMerge.correctionModeKey:
                          CalendarMarkMerge.correctionModeHours,
                      CalendarMarkMerge.correctedHoursKey: 8.0,
                    },
                  );
                },
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();

      // 已处于直接输入工时模式，输入 8.559 验证截断为 8.55
      await tester.enterText(
        find.byKey(const ValueKey('correction-direct-hours-field')),
        '8.559',
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('8.55 小时'), findsOneWidget);
      expect(find.byKey(const ValueKey('correction-restore-btn')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('correction-save-btn')));
      await tester.pumpAndSettle();

      expect(result, isNotNull);
      expect(result!.directHours, 8.55);
      expect(tester.takeException(), isNull);
    });
  });

  group('IosWorkbench 与工作日志确认/编辑对话框异常联动', () {
    testWidgets('今日工作台展示异常横幅与快捷按钮，且单边纠偏上班时间立即更新预计工时', (tester) async {
      var correctTapped = false;
      var dismissTapped = false;
      const anomaly = AttendanceAnomaly(
        dateStr: '2026-12-25',
        kinds: [AttendanceAnomalyKind.lateCheckInSuspectedMissed],
        headline: '疑似早上忘打卡',
        detail: '上班打卡 10:02，比日常 08:00 晚 2 小时 2 分钟，疑似早上遗忘打卡',
        isToday: true,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: IosWorkbench(
              selectedDate: DateTime(2026, 12, 25),
              clock: () => DateTime(2026, 12, 25, 14, 0),
              hours: 0.0,
              attendanceData: const {'checkInTime': '10:02', 'checkOutTime': null},
              effectiveCheckIn: '08:00',
              hasManualCorrection: true,
              anomaly: anomaly,
              onRefresh: () {},
              onSelectDate: (_) {},
              onAction: (_) {},
              onEditAttendance: () {},
              onCorrectDuration: () => correctTapped = true,
              onDismissAnomaly: () => dismissTapped = true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 08:00 到 14:00 扣 1h 午休 = 5.00h，证明预估卡已按纠正后的 08:00 计算而非原始 10:02
      expect(find.text('5.00'), findsOneWidget);
      expect(find.text('今日工时 · 已纠正'), findsOneWidget);
      expect(find.textContaining('问题日期 · 疑似早上忘打卡'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('anomaly-correct-btn-2026-12-25')));
      await tester.tap(find.byKey(const ValueKey('anomaly-dismiss-btn-2026-12-25')));
      expect(correctTapped, isTrue);
      expect(dismissTapped, isTrue);
    });

    testWidgets('WorkLogConfirmDialog 展示问题日期警示并支持跳去先纠正工时', (tester) async {
      WorkLogConfirmOutcome? outcome;
      const anomaly = AttendanceAnomaly(
        dateStr: '2026-12-24',
        kinds: [AttendanceAnomalyKind.insufficientHours],
        headline: '工时不足 8 小时',
        detail: '当前工时 6.50 小时不足 8H，请确认是否早退或遗忘打卡',
        isToday: false,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () async {
                  outcome = await WorkLogConfirmDialog.show(
                    context: context,
                    date: '2026-12-24',
                    entry: const WorkLogEntry(
                      date: '2026-12-24',
                      projectName: '项目A',
                      workType: '研发',
                      stage: '开发',
                      activity: '编码',
                      title: '功能实现',
                      content: '完成考勤异常检测',
                    ),
                    hours: const WorkLogHours(
                      hours: 6.5,
                      checkIn: '10:00',
                      checkOut: '17:30',
                    ),
                    existingHours: 0,
                    constants: const {
                      'projectId': 'PROJECT_1',
                      'projectName': '项目A',
                      'auditor': 'USER_1',
                      'auditorName': '张三',
                    },
                    canCorrectDuration: true,
                    anomaly: anomaly,
                  );
                },
                child: const Text('提交'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('提交'));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('confirm-dialog-anomaly-warning')),
        findsOneWidget,
      );
      await tester.tap(find.text('先去纠正考勤工时'));
      await tester.pumpAndSettle();

      expect(outcome, isNotNull);
      expect(outcome!.correctDuration, isTrue);
    });

    testWidgets('WorkLogEditDialog 接收预填纠正工时后直接启用保存并回传新时长', (tester) async {
      WorkLogEditOutcome? outcome;
      final record = BossWorkLogRecord(
        objectId: 'WORKLOG_1',
        rawData: const {
          'EID': 'WORKLOG_1',
          'LOGDATE': '2026-12-24',
          'ENAME': '原日报',
          'LOGCONTENT': '原内容',
          'ACTWORK': '6.5',
          'PROJECTNAME': '项目A',
        },
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () async {
                  outcome = await WorkLogEditDialog.show(
                    context: context,
                    record: record,
                    initialHoursOverride: 9.0,
                  );
                },
                child: const Text('编辑'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('编辑'));
      await tester.pumpAndSettle();

      expect(find.textContaining('已按本地纠正工时 9.00 小时预填'), findsOneWidget);
      await tester.tap(find.text('保存修改'));
      await tester.pumpAndSettle();

      expect(outcome, isNotNull);
      expect(outcome!.actWork, '9.00');
    });
  });
}
