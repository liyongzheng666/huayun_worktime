import '../models/attendance_anomaly.dart';
import '../utils/attendance_anomaly_detector.dart';
import '../utils/calendar_mark_merge.dart';
import '../utils/date_helper.dart';
import 'storage_service.dart';

/// 本地考勤异常基准与配置加载服务（纯读本地缓存，0 次网络请求）。
class AttendanceBaselineService {
  AttendanceBaselineService({StorageService? storage})
    : _storage = storage ?? StorageService();

  final StorageService _storage;

  /// 读取当前团队近期已缓存考勤（默认回溯最近 3 个月）并计算日常上班时间基准。
  Future<AttendanceAnomalyContext> loadContext({
    String? teamNo,
    DateTime? referenceDate,
    Map<String, Map<String, dynamic>>? extraMonthRows,
  }) async {
    final settings = await _storage.loadAttendanceAnomalySettings();
    final today = DateHelper.getWorkDate(now: referenceDate);
    final resolvedTeam = teamNo ?? await _storage.loadTeamNo();
    if (resolvedTeam == null || resolvedTeam.isEmpty) {
      return AttendanceAnomalyContext(
        settings: settings,
        baseline: DailyCheckInBaseline(
          manualStartMinutes: settings.manualBaselineMinutes,
        ),
      );
    }

    final marks = await _storage.loadCalendarMarks(resolvedTeam);
    final historyRows = <String, Map<String, dynamic>>{};

    // 回溯基准日期所在月及前 2 个自然月，完整覆盖 60 天窗口。
    final targetMonths = <String>{
      for (var offset = 0; offset < 3; offset++)
        DateHelper.formatMonth(DateTime(today.year, today.month - offset, 1)),
    };

    for (final monthKey in targetMonths) {
      final cached = await _storage.loadMonthlyData(resolvedTeam, monthKey);
      if (cached == null) continue;
      for (final entry in cached.entries) {
        final mark = marks[entry.key];
        historyRows[entry.key] = mark == null
            ? Map<String, dynamic>.from(entry.value)
            : CalendarMarkMerge.applyMark(entry.value, mark);
      }
    }

    if (extraMonthRows != null) {
      for (final entry in extraMonthRows.entries) {
        final mark = marks[entry.key];
        historyRows[entry.key] = mark == null
            ? Map<String, dynamic>.from(entry.value)
            : CalendarMarkMerge.applyMark(entry.value, mark);
      }
    }

    final baseline = AttendanceAnomalyDetector.computeBaseline(
      historyRows: historyRows,
      today: today,
      manualStartMinutes: settings.manualBaselineMinutes,
    );
    return AttendanceAnomalyContext(settings: settings, baseline: baseline);
  }
}
