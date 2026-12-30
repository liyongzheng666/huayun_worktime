import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:hikiot_worktime/models/monthly_report_balance.dart';

void main() {
  MonthlyReportPlan plan(
    Map<String, int> actual, [
    Map<String, int> reported = const {},
  ]) => MonthlyReportBalance.calculate(
    actualByDate: actual,
    reportedByDate: reported,
  );

  int sum(Iterable<int> values) => values.fold(0, (a, b) => a + b);

  test('用户样例三日合计不变，10.42/10.37/10.41均推荐10.40', () {
    final result = plan({
      '2026-11-01': 1042,
      '2026-11-02': 1037,
      '2026-11-03': 1041,
    });
    expect(result.actualTotal, 3120);
    expect(result.reportedTotal, 0);
    expect(result.remainingTotal, 3120);
    expect(result.remainder, 0);
    expect(result.suggestions, {
      '2026-11-01': 1040,
      '2026-11-02': 1040,
      '2026-11-03': 1040,
    });
    expect(result.problem, isNull);
    expect(result.isActionable, isTrue);
  });

  test('已填多报与少报均计入未填日期额度，受单日 ±0.20 小时限幅并保持已填日期不变', () {
    const actual = {
      '2026-11-01': 1000,
      '2026-11-02': 1042,
      '2026-11-03': 1037,
      '2026-11-04': 1041,
    };
    final over = plan(actual, {'2026-11-01': 1050});
    final under = plan(actual, {'2026-11-01': 950});
    expect(over.remainingTotal, 3070);
    // 三天最低可下调至 1030/1020/1030（合计 3080），差额 -0.10 小时在 0.20 小时内留待后续抵扣。
    expect(sum(over.suggestions.values), 3080);
    expect(over.carryover, -10);
    expect(over.exceedsGapLimit, isFalse);
    expect(under.remainingTotal, 3170);
    expect(sum(under.suggestions.values), 3170);
    expect(under.carryover, 0);
    expect(under.exceedsGapLimit, isFalse);
    expect(over.suggestions.keys, isNot(contains('2026-11-01')));
    expect(under.suggestions.keys, isNot(contains('2026-11-01')));
    expect(actual['2026-11-01'], 1000);
  });

  test('无法凑整的31.26只分配31.20并保留0.06尾差', () {
    final result = plan({'a': 1042, 'b': 1042, 'c': 1042});
    expect(sum(result.suggestions.values), 3120);
    expect(result.remainder, 6);
    expect(result.carryover, 6);
    expect(result.exceedsGapLimit, isFalse);
    expect(result.actualTotal, 3126);
  });

  test('已存在0工时日志仍视为已填，未填日按 ±0.20 小时限幅并触发超 0.20 小时警报', () {
    final result = plan({'a': 1000, 'b': 1000}, {'a': 0});
    expect(result.pendingActual, {'b': 1000});
    expect(result.suggestions, {'b': 1020});
    expect(result.carryover, 980);
    expect(result.exceedsGapLimit, isTrue);
    expect(result.isActionable, isTrue);
  });

  test('无未填日期时，±0.20 小时内正常结转，超限时标记问题并报警', () {
    final smallOver = plan({'a': 1000}, {'a': 1020});
    expect(smallOver.problem, isNull);
    expect(smallOver.carryover, -20);
    expect(smallOver.exceedsGapLimit, isFalse);

    final smallUnder = plan({'a': 1000}, {'a': 980});
    expect(smallUnder.problem, isNull);
    expect(smallUnder.carryover, 20);
    expect(smallUnder.exceedsGapLimit, isFalse);

    final largeOver = plan({'a': 1000}, {'a': 1021});
    expect(largeOver.problem, MonthlyReportProblem.overReported);
    expect(largeOver.remainingTotal, -21);
    expect(largeOver.carryover, -21);
    expect(largeOver.exceedsGapLimit, isTrue);
    expect(largeOver.suggestions, isEmpty);
    expect(largeOver.remainder, 0);
    expect(largeOver.isActionable, isFalse);

    final largeUnder = plan({'a': 1000}, {'a': 979});
    expect(largeUnder.problem, MonthlyReportProblem.noPendingDates);
    expect(largeUnder.remainingTotal, 21);
    expect(largeUnder.carryover, 21);
    expect(largeUnder.exceedsGapLimit, isTrue);
    expect(largeUnder.suggestions, isEmpty);
  });

  test('单日 ±0.20 小时边界精确限幅与累计 ±0.20 小时警报边界', () {
    // 10.42 允许 [10.30, 10.60]，10.40 允许 [10.20, 10.60]
    final low1042 = plan({'a': 1000, 'b': 1042}, {'a': 1015});
    expect(low1042.suggestions, {'b': 1030});
    expect(low1042.carryover, -3);
    expect(low1042.exceedsGapLimit, isFalse);

    // 0.20 允许 0.00，0.21 最低 0.10
    final edge20 = plan({'a': 1000, 'b': 20}, {'a': 1020});
    expect(edge20.suggestions, {'b': 0});
    expect(edge20.carryover, 0);
    final edge21 = plan({'a': 1000, 'b': 21}, {'a': 1021});
    expect(edge21.suggestions, {'b': 10});
    expect(edge21.carryover, -10);
    expect(edge21.exceedsGapLimit, isFalse);

    // 累计结转刚好 +0.20 / -0.20 不报警，+0.21 / -0.21 触发警报并保留限幅建议
    final atPlus20 = plan({'a': 1000, 'b': 1000}, {'a': 960});
    expect(atPlus20.suggestions, {'b': 1020});
    expect(atPlus20.carryover, 20);
    expect(atPlus20.exceedsGapLimit, isFalse);

    final overPlus20 = plan({'a': 1000, 'b': 1000}, {'a': 959});
    expect(overPlus20.suggestions, {'b': 1020});
    expect(overPlus20.carryover, 21);
    expect(overPlus20.exceedsGapLimit, isTrue);
    expect(overPlus20.isActionable, isTrue);

    final atMinus20 = plan({'a': 1000, 'b': 1000}, {'a': 1040});
    expect(atMinus20.suggestions, {'b': 980});
    expect(atMinus20.carryover, -20);
    expect(atMinus20.exceedsGapLimit, isFalse);

    final overMinus20 = plan({'a': 1000, 'b': 1000}, {'a': 1041});
    expect(overMinus20.suggestions, {'b': 980});
    expect(overMinus20.carryover, -21);
    expect(overMinus20.exceedsGapLimit, isTrue);
    expect(overMinus20.isActionable, isTrue);
  });

  test('全部填完且没有差额，以及空月份，均无需手工调整', () {
    for (final result in [
      plan({'a': 1000}, {'a': 1000}),
      plan({}),
    ]) {
      expect(result.problem, isNull);
      expect(result.remainingTotal, 0);
      expect(result.carryover, 0);
      expect(result.exceedsGapLimit, isFalse);
      expect(result.suggestions, isEmpty);
      expect(result.isActionable, isFalse);
    }
  });

  test('没有实际工时的日期不成为候选，短工时在 ±0.20 小时内可为 0，长工时不会降到 0', () {
    final shortOnly = plan({'a': 0, 'b': 9});
    expect(shortOnly.suggestions, {'b': 0});
    expect(shortOnly.carryover, 9);
    expect(shortOnly.exceedsGapLimit, isFalse);

    final largeOver = plan({'a': 1000, 'b': 1000}, {'a': 2000});
    expect(largeOver.problem, isNull);
    expect(largeOver.suggestions, {'b': 980});
    expect(largeOver.carryover, -980);
    expect(largeOver.exceedsGapLimit, isTrue);
  });

  test('补差巨大时按单日 ±0.20 小时上限给出建议并触发超限警报', () {
    final result = plan({'a': 2000, 'b': 1000}, {'a': 0});
    expect(result.problem, isNull);
    expect(result.remainingTotal, 3000);
    expect(result.suggestions, {'b': 1020});
    expect(result.carryover, 1980);
    expect(result.exceedsGapLimit, isTrue);
  });

  test('允许24小时边界以及不足0.1的尾差', () {
    final result = plan({'a': 2409});
    expect(result.problem, isNull);
    expect(result.suggestions, {'a': 2400});
    expect(result.remainder, 9);
    expect(result.carryover, 9);
  });

  test('报告中出现考勤表以外的已填日期也要扣入总量，并受 ±0.20 小时限幅约束', () {
    final result = plan({'a': 1000, 'b': 1000}, {'other': 500});
    expect(result.remainingTotal, 1500);
    expect(result.suggestions, {'a': 980, 'b': 980});
    expect(result.carryover, -460);
    expect(result.exceedsGapLimit, isTrue);
  });

  test('相同输入乱序仍给出稳定方案，等价增量优先日期较早的一天', () {
    final first = plan({'b': 1005, 'a': 1005});
    final second = plan({'a': 1005, 'b': 1005});
    expect(first.suggestions, {'a': 1010, 'b': 1000});
    expect(second.suggestions, first.suggestions);
    expect(first.suggestions.keys.toList(), ['a', 'b']);
  });

  test('计算结果不可修改，输入修改不会反向影响已生成方案', () {
    final actual = {'a': 1000};
    final result = plan(actual);
    actual['a'] = 2000;
    expect(result.pendingActual, {'a': 1000});
    expect(() => result.pendingActual['a'] = 10, throwsUnsupportedError);
    expect(() => result.suggestions.clear(), throwsUnsupportedError);
  });

  test('负数工时与空日期为无效输入', () {
    expect(() => plan({'a': -1}), throwsArgumentError);
    expect(() => plan({'a': 1}, {'a': -1}), throwsArgumentError);
    expect(() => plan({'': 1}), throwsArgumentError);
  });

  test('整数格式化固定两位，正确处理正负0.01和整小时', () {
    const cases = {
      0: '0.00',
      1: '0.01',
      -1: '-0.01',
      50: '0.50',
      -50: '-0.50',
      100: '1.00',
      -100: '-1.00',
      1040: '10.40',
      3126: '31.26',
    };
    for (final entry in cases.entries) {
      expect(MonthlyReportBalance.formatHundredths(entry.key), entry.value);
    }
  });

  test('小范围穷举验证分配方案在 ±0.20 小时约束下确实最小化每日平方偏差', () {
    final random = Random(20261115);
    for (var trial = 0; trial < 100; trial++) {
      final a = random.nextInt(400) + 1;
      final b = random.nextInt(400) + 1;
      final reported = random.nextInt(a + b + 1);
      final result = plan({'a': a, 'b': b}, {'filed': reported});
      expect(result.problem, isNull);
      final targetUnits = sum(result.suggestions.values) ~/ 10;
      final minA = ((a > 20 ? a - 20 : 0) + 9) ~/ 10;
      final maxA = (a + 20) ~/ 10;
      final minB = ((b > 20 ? b - 20 : 0) + 9) ~/ 10;
      final maxB = (b + 20) ~/ 10;
      var best = 1 << 60;
      for (var aUnits = minA; aUnits <= maxA; aUnits++) {
        final bUnits = targetUnits - aUnits;
        if (bUnits < minB || bUnits > maxB) continue;
        final da = aUnits * 10 - a;
        final db = bUnits * 10 - b;
        best = min(best, da * da + db * db);
      }
      final da = result.suggestions['a']! - a;
      final db = result.suggestions['b']! - b;
      expect(da.abs(), lessThanOrEqualTo(20));
      expect(db.abs(), lessThanOrEqualTo(20));
      expect(da * da + db * db, best, reason: 'trial $trial');
    }
  });

  test('随机整月输入保持总量、步长、单日 ±0.20 小时限幅、结转守恒和警报不变量', () {
    final random = Random(20261116);
    for (var trial = 0; trial < 120; trial++) {
      final days = random.nextInt(31) + 1;
      final actual = <String, int>{};
      final reported = <String, int>{};
      for (var day = 1; day <= days; day++) {
        final date = '2026-11-${day.toString().padLeft(2, '0')}';
        actual[date] = random.nextInt(2401);
        if (random.nextBool()) reported[date] = random.nextInt(2401);
      }
      final originalActual = Map.of(actual);
      final originalReported = Map.of(reported);
      final result = plan(actual, reported);
      expect(result.actualTotal, sum(actual.values));
      expect(result.reportedTotal, sum(reported.values));
      expect(result.remainingTotal, result.actualTotal - result.reportedTotal);
      expect(actual, originalActual);
      expect(reported, originalReported);
      expect(
        sum(result.suggestions.values) + result.carryover,
        result.remainingTotal,
      );
      expect(result.exceedsGapLimit, result.carryover.abs() > 20);
      if (result.problem != null) {
        expect(result.suggestions, isEmpty);
        continue;
      }
      for (final entry in result.suggestions.entries) {
        expect(reported.containsKey(entry.key), isFalse);
        expect(actual[entry.key], greaterThan(0));
        expect(entry.value, inInclusiveRange(0, 2400));
        expect(entry.value % 10, 0);
        expect((entry.value - actual[entry.key]!).abs(), lessThanOrEqualTo(20));
      }
    }
  });

  test('describeCarryover 与 gapAlertMessage 按统一盈余/亏欠口径输出全部分支', () {
    final balanced = MonthlyReportBalance.describeCarryover(
      plan({'2026-11-01': 1000}, {'2026-11-01': 1000}),
    );
    expect(balanced.kind, MonthlyCarryoverKind.balanced);
    expect(balanced.exceedsLimit, isFalse);
    expect(balanced.compactText, '均衡已平衡');
    expect(balanced.title, '均衡后已平衡 0.00 小时');

    final smallSurplusPlan = plan(
      {'2026-11-01': 1042, '2026-11-02': 1037, '2026-11-03': 1047},
      {},
    );
    final smallSurplus = MonthlyReportBalance.describeCarryover(
      smallSurplusPlan,
      prefix: '2026-11',
    );
    expect(smallSurplus.kind, MonthlyCarryoverKind.surplus);
    expect(smallSurplus.exceedsLimit, isFalse);
    expect(smallSurplus.compactText, '盈余 +0.06h');
    expect(smallSurplus.title, '2026-11 均衡后盈余 +0.06 小时（少填）');
    expect(smallSurplus.detail, contains('先保留至后续工作日凑整补平'));

    final monthEndSmallSurplus = MonthlyReportBalance.describeCarryover(
      smallSurplusPlan,
      isFinalMonthEnd: true,
    );
    expect(monthEndSmallSurplus.detail, contains('建议最终舍弃'));

    final mediumSurplus = MonthlyReportBalance.describeCarryover(
      plan({'2026-11-01': 1000, '2026-11-02': 1000}, {'2026-11-01': 965}),
    );
    expect(mediumSurplus.kind, MonthlyCarryoverKind.surplus);
    expect(mediumSurplus.exceedsLimit, isFalse);
    expect(mediumSurplus.compactText, '盈余 +0.15h');
    expect(mediumSurplus.detail, contains('≤ 0.20 小时'));

    final largeSurplusPlan = plan(
      {'2026-11-01': 1000, '2026-11-02': 1000},
      {'2026-11-01': 950},
    );
    final largeSurplus = MonthlyReportBalance.describeCarryover(
      largeSurplusPlan,
    );
    expect(largeSurplus.kind, MonthlyCarryoverKind.surplus);
    expect(largeSurplus.exceedsLimit, isTrue);
    expect(largeSurplus.compactText, '盈余超限 +0.30h');
    expect(largeSurplus.title, '均衡后盈余 +0.30 小时（少填）');
    expect(
      MonthlyReportBalance.gapAlertMessage(largeSurplusPlan, prefix: '2026-11'),
      contains('均衡后盈余 +0.30 小时（少填，超过 0.20 小时）'),
    );

    final smallDeficitPlan = plan(
      {'2026-11-01': 1000, '2026-11-02': 1000},
      {'2026-11-01': 1032},
    );
    final smallDeficit = MonthlyReportBalance.describeCarryover(
      smallDeficitPlan,
    );
    expect(smallDeficit.kind, MonthlyCarryoverKind.deficit);
    expect(smallDeficit.exceedsLimit, isFalse);
    expect(smallDeficit.compactText, '亏欠 -0.12h');
    expect(smallDeficit.title, '均衡后亏欠 -0.12 小时（多填）');
    expect(smallDeficit.detail, contains('留待后续工作日少填抵扣'));

    final monthEndDeficit = MonthlyReportBalance.describeCarryover(
      smallDeficitPlan,
      isFinalMonthEnd: true,
    );
    expect(monthEndDeficit.detail, contains('已到月底核对时间'));

    final largeDeficitPlan = plan(
      {'2026-11-01': 1000, '2026-11-02': 1000},
      {'2026-11-01': 1050},
    );
    final largeDeficit = MonthlyReportBalance.describeCarryover(
      largeDeficitPlan,
    );
    expect(largeDeficit.kind, MonthlyCarryoverKind.deficit);
    expect(largeDeficit.exceedsLimit, isTrue);
    expect(largeDeficit.compactText, '亏欠超限 -0.30h');
    expect(largeDeficit.title, '均衡后亏欠 -0.30 小时（多填）');
    expect(
      MonthlyReportBalance.gapAlertMessage(largeDeficitPlan, prefix: '2026-11'),
      contains('均衡后亏欠 -0.30 小时（多填，超过 0.20 小时）'),
    );
  });
}
