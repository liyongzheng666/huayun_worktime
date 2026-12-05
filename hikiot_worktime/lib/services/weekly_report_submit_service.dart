import '../utils/decimal_hours.dart';
import '../utils/work_log_csv_parser.dart';
import '../utils/work_log_submit_script.dart';
import 'weekly_report_plan_service.dart';
import 'work_log_submit_service.dart';

/// 已尝试的日期保留单日结果，方便确认已写入与仍待处理的日期。
class WeeklyReportSubmitOutcome {
  const WeeklyReportSubmitOutcome._({
    required this.attempted,
    required this.unattemptedDates,
    this.message,
  });

  factory WeeklyReportSubmitOutcome.notStarted(
    Iterable<String> dates,
    String message,
  ) => WeeklyReportSubmitOutcome._(
    attempted: const {},
    unattemptedDates: List.unmodifiable(dates),
    message: message,
  );

  /// 构造已有单日结果的周报汇总（如前置并发防重命中已有日报时返回）。
  factory WeeklyReportSubmitOutcome.fromResults({
    required Map<String, WorkLogSubmitResult> attempted,
    required Iterable<String> unattemptedDates,
    String? message,
  }) => WeeklyReportSubmitOutcome._(
    attempted: Map.unmodifiable(attempted),
    unattemptedDates: List.unmodifiable(unattemptedDates),
    message: message,
  );

  final Map<String, WorkLogSubmitResult> attempted;
  final List<String> unattemptedDates;
  final String? message;

  List<String> get submittedDates => [
    for (final result in attempted.entries)
      if (result.value.ok) result.key,
  ];

  bool get isComplete => message == null;
}

/// 把用户核对过的日期、项目及均衡工时交给现有单日提交链路。
class WeeklyReportSubmitService {
  WeeklyReportSubmitService._();

  static Future<WeeklyReportSubmitOutcome> submit({
    required List<WeeklyReportRow> rows,
    required Map<String, Map<String, String>> constantsByProject,
    required Future<bool> Function(List<String> completedDates) canSubmit,
    bool Function()? isActive,
    void Function(WeeklyReportSubmitOutcome)? onProgress,
    required Future<WorkLogSubmitResult> Function(
      WorkLogEntry entry,
      String actWork,
      Map<String, String> constants,
    )
    submitRow,
  }) async {
    final ordered = rows.toList()
      ..sort((a, b) => a.entry.date.compareTo(b.entry.date));
    final dates = ordered.map((row) => row.entry.date).toList();
    final attempted = <String, WorkLogSubmitResult>{};
    final completed = <String>[];
    final configurations = <String, Map<String, String>>{};

    WeeklyReportSubmitOutcome finish(int nextIndex, {String? message}) =>
        WeeklyReportSubmitOutcome._(
          attempted: Map.unmodifiable(attempted),
          unattemptedDates: List.unmodifiable(dates.skip(nextIndex)),
          message: message,
        );

    if (dates.isEmpty || dates.toSet().length != dates.length) {
      return finish(0, message: '填报日期为空或重复，请重新生成方案');
    }
    for (final row in ordered) {
      final entry = row.entry;
      if (row.suggested <= 0 ||
          WorkLogSubmitScript.resolveLogType(entry.workType) == null) {
        return finish(0, message: '${entry.date} 的建议工时或日志类型无法提交');
      }
      final constants = constantsByProject[entry.projectName];
      if (constants == null ||
          constants['projectId']?.trim().isNotEmpty != true ||
          constants['auditor']?.trim().isNotEmpty != true) {
        return finish(0, message: '${entry.date} 的项目或审核人尚未确认');
      }
      configurations[entry.projectName] = Map.unmodifiable(constants);
    }

    const interrupted = '周日报已中断，请先核对已尝试日期的 BOSS 记录';
    for (var index = 0; index < ordered.length; index++) {
      final entry = ordered[index].entry;
      onProgress?.call(finish(index, message: interrupted));
      if (isActive?.call() == false) return finish(index, message: interrupted);
      try {
        if (!await canSubmit(List.unmodifiable(completed))) {
          return finish(index, message: '填报数据或会话已变化，请重新核对方案');
        }
      } catch (_) {
        return finish(index, message: '未能确认填报数据，请重新核对方案');
      }

      if (isActive?.call() == false) return finish(index, message: interrupted);
      // 进入单日链路后即按待确认记录，外层超时也能交付不可变快照。
      attempted[entry.date] = const WorkLogSubmitResult(
        status: WorkLogSubmitStatus.deferred,
      );
      onProgress?.call(finish(index + 1, message: interrupted));
      WorkLogSubmitResult result;
      try {
        result = await submitRow(
          entry,
          DecimalHours.formatHundredths(ordered[index].suggested),
          configurations[entry.projectName]!,
        );
      } catch (_) {
        result = const WorkLogSubmitResult(
          status: WorkLogSubmitStatus.deferred,
          message: '提交结果暂时无法确认，请先在 BOSS 核对该日记录',
        );
      }
      attempted[entry.date] = result;
      if (!result.ok) {
        return finish(index + 1, message: '${entry.date} 的提交已暂停，请核对该日后重新生成方案');
      }
      completed.add(entry.date);
    }
    return finish(ordered.length);
  }
}
