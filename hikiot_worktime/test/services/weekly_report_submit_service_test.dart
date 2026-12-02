import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:hikiot_worktime/services/weekly_report_plan_service.dart';
import 'package:hikiot_worktime/services/weekly_report_submit_service.dart';
import 'package:hikiot_worktime/services/work_log_submit_service.dart';
import 'package:hikiot_worktime/utils/work_log_csv_parser.dart';

WeeklyReportRow _row(int day, int suggested, {String project = '甲项目'}) =>
    WeeklyReportRow(
      entry: WorkLogEntry(
        date: '2026-11-${day.toString().padLeft(2, '0')}',
        projectName: project,
        workType: '研发',
        stage: '',
        activity: '',
        title: '任务 $day',
        content: '当天工作内容',
      ),
      actual: 817,
      suggested: suggested,
    );

const _constants = {
  '甲项目': {'projectId': 'PROJECT_A', 'auditor': ';USER_A'},
  '乙项目': {'projectId': 'PROJECT_B', 'auditor': ';USER_B'},
};

const _success = WorkLogSubmitResult(
  status: WorkLogSubmitStatus.submitted,
  objectId: 'WORKLOG_TEST',
);

void main() {
  test('按日期依次提交已核对的项目和均衡工时，每笔写前重新校验', () async {
    final sequence = <String>[];
    final result = await WeeklyReportSubmitService.submit(
      rows: [
        _row(24, 820, project: '乙项目'),
        _row(23, 810),
      ],
      constantsByProject: _constants,
      canSubmit: (completed) async {
        sequence.add('校验 ${completed.join(',')}');
        return true;
      },
      submitRow: (entry, actWork, constants) async {
        sequence.add(
          '${entry.date} $actWork ${constants['projectId']} ${constants['auditor']}',
        );
        return _success;
      },
    );

    expect(sequence, [
      '校验 ',
      '2026-11-23 8.10 PROJECT_A ;USER_A',
      '校验 2026-11-23',
      '2026-11-24 8.20 PROJECT_B ;USER_B',
    ]);
    expect(result.isComplete, isTrue);
    expect(result.submittedDates, ['2026-11-23', '2026-11-24']);
    expect(result.unattemptedDates, isEmpty);
  });

  for (final status in [
    WorkLogSubmitStatus.alreadySubmitted,
    WorkLogSubmitStatus.deferred,
    WorkLogSubmitStatus.failed,
  ]) {
    test('第二天返回 ${status.name} 时保留首日结果并停在当天', () async {
      final writes = <String>[];
      final result = await WeeklyReportSubmitService.submit(
        rows: [_row(23, 810), _row(24, 820), _row(25, 820)],
        constantsByProject: _constants,
        canSubmit: (_) async => true,
        submitRow: (entry, _, _) async {
          writes.add(entry.date);
          if (entry.date == '2026-11-23') return _success;
          return WorkLogSubmitResult(status: status);
        },
      );

      expect(writes, ['2026-11-23', '2026-11-24']);
      expect(result.isComplete, isFalse);
      expect(result.submittedDates, ['2026-11-23']);
      expect(result.attempted['2026-11-24']?.status, status);
      expect(result.unattemptedDates, ['2026-11-25']);
    });
  }

  test('保存抛异常时将结果标为待确认，当前及后续日期都不重试', () async {
    var writes = 0;
    final result = await WeeklyReportSubmitService.submit(
      rows: [_row(23, 810), _row(24, 820)],
      constantsByProject: _constants,
      canSubmit: (_) async => true,
      submitRow: (_, _, _) async {
        writes++;
        throw StateError('保存响应中断');
      },
    );

    expect(writes, 1);
    expect(result.submittedDates, isEmpty);
    expect(
      result.attempted['2026-11-23']?.status,
      WorkLogSubmitStatus.deferred,
    );
    expect(result.unattemptedDates, ['2026-11-24']);
  });

  test('已成功一日后会话检查失败，当前日及后续日期保留为尚未尝试', () async {
    final writes = <String>[];
    final result = await WeeklyReportSubmitService.submit(
      rows: [_row(23, 810), _row(24, 820), _row(25, 820)],
      constantsByProject: _constants,
      canSubmit: (completed) async => completed.isEmpty,
      submitRow: (entry, _, _) async {
        writes.add(entry.date);
        return _success;
      },
    );

    expect(writes, ['2026-11-23']);
    expect(result.submittedDates, ['2026-11-23']);
    expect(result.unattemptedDates, ['2026-11-24', '2026-11-25']);
    expect(result.isComplete, isFalse);
  });

  test('整批在第二日保存时超时，保留首日和待确认日期，迟到响应不能启动第三日', () async {
    final started = Completer<void>();
    final reply = Completer<WorkLogSubmitResult>();
    final writes = <String>[];
    var active = true;
    WeeklyReportSubmitOutcome? snapshot;
    final batch = WeeklyReportSubmitService.submit(
      rows: [_row(23, 810), _row(24, 820), _row(25, 820)],
      constantsByProject: _constants,
      isActive: () => active,
      onProgress: (value) {
        if (active) snapshot = value;
      },
      canSubmit: (_) async => true,
      submitRow: (entry, _, _) async {
        writes.add(entry.date);
        if (writes.length == 1) return _success;
        started.complete();
        return reply.future;
      },
    );
    await started.future;
    active = false;
    final displayed = snapshot!;
    expect(displayed.submittedDates, ['2026-11-23']);
    expect(
      displayed.attempted['2026-11-24']?.status,
      WorkLogSubmitStatus.deferred,
    );
    expect(displayed.unattemptedDates, ['2026-11-25']);
    reply.complete(_success);
    await batch;
    expect(writes, ['2026-11-23', '2026-11-24']);
    expect(displayed.submittedDates, ['2026-11-23']);
  });

  test('校验期间过期时当前日仍未尝试', () async {
    var active = true;
    final result = await WeeklyReportSubmitService.submit(
      rows: [_row(23, 810)],
      constantsByProject: _constants,
      isActive: () => active,
      canSubmit: (_) async {
        active = false;
        return true;
      },
      submitRow: (_, _, _) async => fail('过期后不得进入单日提交'),
    );
    expect(result.attempted, isEmpty);
    expect(result.unattemptedDates, ['2026-11-23']);
  });

  test('后一天缺审核人时整批拦截，避免先写第一天', () async {
    final result = await WeeklyReportSubmitService.submit(
      rows: [
        _row(23, 810),
        _row(24, 820, project: '未配置项目'),
      ],
      constantsByProject: _constants,
      canSubmit: (_) async => true,
      submitRow: (_, _, _) async => _success,
    );

    expect(result.attempted, isEmpty);
    expect(result.unattemptedDates, ['2026-11-23', '2026-11-24']);
    expect(result.message, contains('2026-11-24'));
  });
}
