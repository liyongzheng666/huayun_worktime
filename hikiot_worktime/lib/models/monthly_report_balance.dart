import '../utils/decimal_hours.dart';

/// 月度差额无法继续分配时，提示用户核对已有日报。
enum MonthlyReportProblem { overReported, noPendingDates, capacityExceeded }

/// 月度填报建议，全部工时以 0.01 小时为单位保存。
///
/// [carryover] 是本次建议分配后剩余（正数）或欠缺（负数）的结转差额，留待后续工作日补平/抵扣；
/// [remainder] 是尚不足 0.10 小时的正尾差；
/// [exceedsGapLimit] 表示结转差额绝对值超过 0.20 小时，需要向用户发出警报；
/// [problem] 非空时不提供建议，避免把无法平衡的结果带入提交确认。
class MonthlyReportPlan {
  const MonthlyReportPlan({
    required this.actualTotal,
    required this.reportedTotal,
    required this.remainingTotal,
    required this.remainder,
    required this.pendingActual,
    required this.suggestions,
    this.problem,
    int? carryover,
    this.exceedsGapLimit = false,
  }) : _carryover = carryover;

  final int actualTotal;
  final int reportedTotal;
  final int remainingTotal;
  final int remainder;
  final int? _carryover;
  final bool exceedsGapLimit;
  final Map<String, int> pendingActual;
  final Map<String, int> suggestions;
  final MonthlyReportProblem? problem;

  /// 本次均衡后留给后续工作日的有符号结转差额（>0 剩余少填，<0 欠缺多填）。
  int get carryover => _carryover ?? remainder;

  bool get hasCarryover => carryover != 0;

  bool get isActionable => problem == null && suggestions.isNotEmpty;
}

/// 在整月额度与单日 ±0.20 小时偏差约束下，以 0.10 小时为步长调整未填日期。
///
/// 调用方负责确认考勤与已填报数据完整、有效。本类只处理确定的整数工时，
/// 不读缓存、不改原始考勤，也不写入或重新提交已有日报。
class MonthlyReportBalance {
  MonthlyReportBalance._();

  static const int _step = 10;
  static const int _maxDayUnits = 240;

  /// 单日建议工时相对当天实际工时的最大允许偏差（0.20 小时）。
  static const int maxDailyDeviation = 20;

  /// 均衡后结转给后续工作日的剩余/欠缺警报阈值（0.20 小时）。
  static const int maxCarryoverGap = 20;

  static MonthlyReportPlan calculate({
    required Map<String, int> actualByDate,
    required Map<String, int> reportedByDate,
  }) {
    _validateHours(actualByDate);
    _validateHours(reportedByDate);
    final actualTotal = actualByDate.values.fold(0, (a, b) => a + b);
    final reportedTotal = reportedByDate.values.fold(0, (a, b) => a + b);
    final remainingTotal = actualTotal - reportedTotal;
    final dates =
        actualByDate.keys
            .where(
              (date) =>
                  actualByDate[date]! > 0 && !reportedByDate.containsKey(date),
            )
            .toList()
          ..sort();
    final pending = Map<String, int>.unmodifiable({
      for (final date in dates) date: actualByDate[date]!,
    });

    MonthlyReportPlan result({
      MonthlyReportProblem? problem,
      Map<String, int> suggestions = const {},
      required int carryover,
    }) => MonthlyReportPlan(
      actualTotal: actualTotal,
      reportedTotal: reportedTotal,
      remainingTotal: remainingTotal,
      remainder: carryover > 0 && carryover < _step ? carryover : 0,
      carryover: carryover,
      exceedsGapLimit: carryover.abs() > maxCarryoverGap,
      pendingActual: pending,
      suggestions: Map<String, int>.unmodifiable(suggestions),
      problem: problem,
    );

    if (dates.isEmpty) {
      // 无未填日期时，±0.20 小时以内的剩余或欠缺视为正常结转，超限才标记问题。
      final MonthlyReportProblem? problem;
      if (remainingTotal < -maxCarryoverGap) {
        problem = MonthlyReportProblem.overReported;
      } else if (remainingTotal > maxCarryoverGap) {
        problem = MonthlyReportProblem.noPendingDates;
      } else {
        problem = null;
      }
      return result(problem: problem, carryover: remainingTotal);
    }

    // 计算每个未填日期在 [0, 24.00] 且与实际工时相差不超过 ±0.20 小时内的步长上下界。
    final minUnits = <String, int>{};
    final maxUnits = <String, int>{};
    var minTotalUnits = 0;
    var maxTotalUnits = 0;
    for (final date in dates) {
      final a = pending[date]!;
      final lowerBound = a > maxDailyDeviation ? a - maxDailyDeviation : 0;
      final upperBound = a + maxDailyDeviation < _maxDayUnits * _step
          ? a + maxDailyDeviation
          : _maxDayUnits * _step;
      final maxU = upperBound ~/ _step;
      final rawMinU = (lowerBound + _step - 1) ~/ _step;
      final minU = rawMinU > maxU ? maxU : rawMinU;
      minUnits[date] = minU;
      maxUnits[date] = maxU;
      minTotalUnits += minU;
      maxTotalUnits += maxU;
    }

    final rawTargetUnits = _floorDivStep(remainingTotal);
    final targetUnits = rawTargetUnits.clamp(minTotalUnits, maxTotalUnits);

    // 从各天向下取整（夹紧到允许区间）开始；每次选择平方误差增加最少的一天加减 0.1 小时。
    // 步长相同，比较「原值 - 当前建议」即可，计算全程不需要浮点数。
    final units = <String, int>{};
    var allocatedUnits = 0;
    for (final date in dates) {
      final initial = (pending[date]! ~/ _step).clamp(
        minUnits[date]!,
        maxUnits[date]!,
      );
      units[date] = initial;
      allocatedUnits += initial;
    }
    while (allocatedUnits != targetUnits) {
      final adding = allocatedUnits < targetUnits;
      String? chosen;
      int? chosenGap;
      for (final date in dates) {
        final current = units[date]!;
        if (adding ? current >= maxUnits[date]! : current <= minUnits[date]!) {
          continue;
        }
        final gap = pending[date]! - current * _step;
        if (chosenGap == null || (adding ? gap > chosenGap : gap < chosenGap)) {
          chosen = date;
          chosenGap = gap;
        }
      }
      // targetUnits 已夹紧到 [minTotalUnits, maxTotalUnits]，保证必有可调整日期。
      if (chosen == null) throw StateError('月度填报额度无法分配');
      final change = adding ? 1 : -1;
      units[chosen] = units[chosen]! + change;
      allocatedUnits += change;
    }

    final allocatedTotal = targetUnits * _step;
    final carryover = remainingTotal - allocatedTotal;
    return result(
      suggestions: {for (final date in dates) date: units[date]! * _step},
      carryover: carryover,
    );
  }

  /// 生成超 0.20 小时差距警报文案，供整月弹窗、内联卡片、提醒与周报共用。
  static String gapAlertMessage(MonthlyReportPlan plan, {String? prefix}) {
    final head = prefix == null || prefix.isEmpty ? '警报：' : '$prefix 警报：';
    final capHint = plan.suggestions.isNotEmpty ? '已按单日 ±0.20 小时上限分配，' : '';
    if (plan.carryover >= 0) {
      return '$head$capHint均衡后仍剩余 ${formatHundredths(plan.carryover)} 小时'
          '（超过 0.20 小时），请核对已填日报或由后续工作日继续补平。';
    }
    return '$head$capHint均衡后仍欠缺（多填）${formatHundredths(plan.carryover.abs())} 小时'
        '（超过 0.20 小时），请核对已填日报或由后续工作日继续抵扣。';
  }

  /// 已经是百分之一小时的整数，直接格式化，避免再乘浮点数造成少一分。
  static String formatHundredths(int value) =>
      DecimalHours.formatHundredths(value);

  /// 精确向下取整除以步长，规避 Dart `~/` 对负数向零截断的问题。
  static int _floorDivStep(int value) =>
      value >= 0 ? value ~/ _step : -((-value + _step - 1) ~/ _step);

  static void _validateHours(Map<String, int> values) {
    for (final entry in values.entries) {
      if (entry.key.isEmpty || entry.value < 0) {
        throw ArgumentError.value(values, 'values', '日期不能为空，工时不能为负');
      }
    }
  }
}
