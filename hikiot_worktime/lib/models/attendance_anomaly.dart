import '../core/constants/constants.dart';
import '../utils/work_time_calculator.dart';

/// 考勤异常类型
enum AttendanceAnomalyKind {
  /// 缺少上班打卡（只打了下班卡）
  missingCheckIn,

  /// 缺少下班打卡（历史日只打了上班卡）
  missingCheckOut,

  /// 上班打卡明显晚于日常上班基准，疑似早上忘打卡
  lateCheckInSuspectedMissed,

  /// 上下班打卡齐全，但有效工时不足 8.00 小时
  insufficientHours,

  /// 今天已超过日常下班时间点，但仍未查到下班打卡
  eveningNoCheckOutYet,
}

/// 考勤异常检测配置
class AttendanceAnomalySettings {
  const AttendanceAnomalySettings({
    this.enabled = true,
    this.manualBaselineStart,
    this.lateThresholdMinutes = AppConstants.defaultLateThresholdMinutes,
  });

  /// 是否启用考勤异常检测
  final bool enabled;

  /// 用户手动固定的日常上班时间（HH:mm）；为 null 时按历史中位数自动统计
  final String? manualBaselineStart;

  /// 比日常上班时间晚多少分钟以上判定为疑似早上忘打卡
  final int lateThresholdMinutes;

  int? get manualBaselineMinutes =>
      WorkTimeCalculator.parseTimeToMinutes(manualBaselineStart);

  AttendanceAnomalySettings copyWith({
    bool? enabled,
    String? manualBaselineStart,
    bool clearManualBaseline = false,
    int? lateThresholdMinutes,
  }) {
    return AttendanceAnomalySettings(
      enabled: enabled ?? this.enabled,
      manualBaselineStart: clearManualBaseline
          ? null
          : (manualBaselineStart ?? this.manualBaselineStart),
      lateThresholdMinutes: lateThresholdMinutes ?? this.lateThresholdMinutes,
    );
  }

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is AttendanceAnomalySettings &&
            enabled == other.enabled &&
            manualBaselineStart == other.manualBaselineStart &&
            lateThresholdMinutes == other.lateThresholdMinutes;
  }

  @override
  int get hashCode =>
      Object.hash(enabled, manualBaselineStart, lateThresholdMinutes);
}

/// 日常上班时间统计基准快照
class DailyCheckInBaseline {
  const DailyCheckInBaseline({
    this.autoMedianMinutes,
    this.sampleCount = 0,
    this.manualStartMinutes,
  });

  /// 从历史正常工作日上班打卡计算出的中位数（分钟）
  final int? autoMedianMinutes;

  /// 参与统计的有效正常工作日样本数
  final int sampleCount;

  /// 用户手动固定的日常上班时间（分钟）
  final int? manualStartMinutes;

  /// 当前生效的日常上班基准（手动优先，否则取自动中位数）
  int? get effectiveMinutes => manualStartMinutes ?? autoMedianMinutes;

  /// 是否使用用户手动固定基准
  bool get isManual => manualStartMinutes != null;

  /// 是否具备可用的日常上班时间基准
  bool get hasBaseline => effectiveMinutes != null;

  /// 生效的基准时间字符串（HH:mm）
  String? get effectiveTimeStr => effectiveMinutes == null
      ? null
      : WorkTimeCalculator.minutesToTimeStr(effectiveMinutes!);

  /// 自动统计出的中位数时间字符串（HH:mm）
  String? get autoMedianTimeStr => autoMedianMinutes == null
      ? null
      : WorkTimeCalculator.minutesToTimeStr(autoMedianMinutes!);
}

/// 单日考勤异常检测结果
class AttendanceAnomaly {
  const AttendanceAnomaly({
    required this.dateStr,
    required this.kinds,
    required this.headline,
    required this.detail,
    required this.isToday,
    this.baselineMinutes,
    this.rawCheckIn,
    this.rawCheckOut,
    this.rawHours = 0.0,
    this.effectiveHours = 0.0,
    this.lateMinutes,
  });

  final String dateStr;
  final List<AttendanceAnomalyKind> kinds;
  final String headline;
  final String detail;
  final bool isToday;
  final int? baselineMinutes;
  final String? rawCheckIn;
  final String? rawCheckOut;
  final double rawHours;
  final double effectiveHours;
  final int? lateMinutes;

  bool get isMissingPunch =>
      kinds.contains(AttendanceAnomalyKind.missingCheckIn) ||
      kinds.contains(AttendanceAnomalyKind.missingCheckOut);

  bool get isEveningPending =>
      kinds.contains(AttendanceAnomalyKind.eveningNoCheckOutYet);

  bool get isLateSuspected =>
      kinds.contains(AttendanceAnomalyKind.lateCheckInSuspectedMissed);

  bool get isInsufficientHours =>
      kinds.contains(AttendanceAnomalyKind.insufficientHours);

  /// 简短角标/列表原因摘要
  String get shortReason => switch (kinds.first) {
    AttendanceAnomalyKind.missingCheckIn => '缺上班卡',
    AttendanceAnomalyKind.missingCheckOut => '缺下班卡',
    AttendanceAnomalyKind.lateCheckInSuspectedMissed => '疑似忘打早卡',
    AttendanceAnomalyKind.insufficientHours => '工时不足8H',
    AttendanceAnomalyKind.eveningNoCheckOutYet => '未打下班卡',
  };
}

/// 页面与服务共用的考勤异常检测上下文快照
class AttendanceAnomalyContext {
  const AttendanceAnomalyContext({
    required this.settings,
    required this.baseline,
  });

  final AttendanceAnomalySettings settings;
  final DailyCheckInBaseline baseline;
}
