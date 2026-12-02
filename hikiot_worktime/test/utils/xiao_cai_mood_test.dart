import 'package:flutter_test/flutter_test.dart';
import 'package:hikiot_worktime/core/constants/app_constants.dart';
import 'package:hikiot_worktime/models/today_wrap_up.dart';
import 'package:hikiot_worktime/utils/xiao_cai_mood.dart';

TodayWrapUpSummary _summary(TodayWrapUpAction action) => TodayWrapUpSummary(
  title: 'title',
  subtitle: 'subtitle',
  attendance: const TodayWrapUpItem(
    label: 'a',
    detail: 'a',
    status: TodayWrapUpItemStatus.complete,
  ),
  csv: const TodayWrapUpItem(
    label: 'b',
    detail: 'b',
    status: TodayWrapUpItemStatus.complete,
  ),
  submission: const TodayWrapUpItem(
    label: 'c',
    detail: 'c',
    status: TodayWrapUpItemStatus.complete,
  ),
  primaryAction: action,
  actionLabel: 'action',
);

void main() {
  group('XiaoCaiMoodResolver', () {
    test('休假或请假且无工时返回 rest', () {
      final state = XiaoCaiMoodResolver.resolve(
        now: DateTime(2026, 12, 2, 10, 0),
        checkInMinutes: null,
        estimatedHours: null,
        effectiveHours: 0,
        dayType: AppConstants.typeRestDay,
      );
      expect(state.mood, XiaoCaiMood.rest);
      expect(state.message, contains('躺平'));
    });

    test('考勤查询失败、未打上班卡或早于上班卡均返回 morning', () {
      final failed = XiaoCaiMoodResolver.resolve(
        now: DateTime(2026, 12, 2, 10, 0),
        checkInMinutes: null,
        estimatedHours: null,
        effectiveHours: 0,
        attendanceFailed: true,
      );
      expect(failed.mood, XiaoCaiMood.morning);
      expect(failed.message, contains('刷新'));

      final notPunched = XiaoCaiMoodResolver.resolve(
        now: DateTime(2026, 12, 2, 9, 0),
        checkInMinutes: null,
        estimatedHours: null,
        effectiveHours: 0,
        dayType: AppConstants.typeWorkday,
      );
      expect(notPunched.mood, XiaoCaiMood.morning);

      final beforeCheckIn = XiaoCaiMoodResolver.resolve(
        now: DateTime(2026, 12, 2, 8, 29),
        checkInMinutes: 8 * 60 + 30,
        estimatedHours: null,
        effectiveHours: 0,
      );
      expect(beforeCheckIn.mood, XiaoCaiMood.morning);
    });

    test('达到或超过 140%（11.20h）优先级高于已提交与午休，返回 overwork', () {
      final state = XiaoCaiMoodResolver.resolve(
        now: DateTime(2026, 12, 2, 21, 15),
        checkInMinutes: 8 * 60 + 30,
        estimatedHours: 11.20,
        effectiveHours: 11.20,
        summary: _summary(TodayWrapUpAction.viewLog),
      );
      expect(state.mood, XiaoCaiMood.overwork);
      expect(state.message, contains('140%'));
    });

    test('自定义午休时段内且未提交日志返回 lunch，已提交则转为 completed', () {
      final napping = XiaoCaiMoodResolver.resolve(
        now: DateTime(2026, 12, 2, 11, 45),
        checkInMinutes: 8 * 60 + 30,
        estimatedHours: 3.00,
        effectiveHours: 0,
        lunchStartMinutes: 11 * 60 + 30,
        lunchEndMinutes: 12 * 60 + 30,
      );
      expect(napping.mood, XiaoCaiMood.lunch);
      expect(napping.message, contains('午睡'));

      final submittedAtLunch = XiaoCaiMoodResolver.resolve(
        now: DateTime(2026, 12, 2, 11, 45),
        checkInMinutes: 8 * 60 + 30,
        estimatedHours: 3.00,
        effectiveHours: 0,
        lunchStartMinutes: 11 * 60 + 30,
        lunchEndMinutes: 12 * 60 + 30,
        summary: _summary(TodayWrapUpAction.viewLog),
      );
      expect(submittedAtLunch.mood, XiaoCaiMood.completed);
    });

    test('距离下一个 BOSS 0.1h 刻度差 1~3 分钟返回 nearRoundUp，差 4 分钟或 0 分钟不触发', () {
      // 7.06h = 424 分钟（ceil(7.06*60 - 1e-6) = 424），距 426（7.10h）差 2 分钟
      final near = XiaoCaiMoodResolver.resolve(
        now: DateTime(2026, 12, 2, 16, 34),
        checkInMinutes: 8 * 60 + 30,
        estimatedHours: 7.06,
        effectiveHours: 0,
        lunchStartMinutes: 12 * 60,
        lunchEndMinutes: 13 * 60,
      );
      expect(near.mood, XiaoCaiMood.nearRoundUp);
      expect(near.minutesToNextStep, 2);
      expect(near.message, contains('再摸 2 分钟就能凑满 7.10h'));

      // 7.03h = 422 分钟，距 426 差 4 分钟 -> working
      final fourMins = XiaoCaiMoodResolver.resolve(
        now: DateTime(2026, 12, 2, 16, 32),
        checkInMinutes: 8 * 60 + 30,
        estimatedHours: 7.03,
        effectiveHours: 0,
        lunchStartMinutes: 12 * 60,
        lunchEndMinutes: 13 * 60,
      );
      expect(fourMins.mood, XiaoCaiMood.working);

      // 8.00h = 480 分钟，已落在刻度上（差 0 分钟）-> completed
      final exact8 = XiaoCaiMoodResolver.resolve(
        now: DateTime(2026, 12, 2, 17, 30),
        checkInMinutes: 8 * 60 + 30,
        estimatedHours: 8.00,
        effectiveHours: 0,
        lunchStartMinutes: 12 * 60,
        lunchEndMinutes: 13 * 60,
      );
      expect(exact8.mood, XiaoCaiMood.completed);
    });

    test('轻戳 1~4 次轮播台词，第 5 次触发炸毛彩蛋', () {
      final first = XiaoCaiMoodResolver.resolvePoke(1);
      final fourth = XiaoCaiMoodResolver.resolvePoke(4);
      final fifth = XiaoCaiMoodResolver.resolvePoke(5);
      final tenth = XiaoCaiMoodResolver.resolvePoke(10);

      expect(first.isPuffed, isFalse);
      expect(fourth.isPuffed, isFalse);
      expect(first.message, isNot(fourth.message));
      expect(fifth.isPuffed, isTrue);
      expect(fifth.message, contains('炸毛小财'));
      expect(tenth.isPuffed, isTrue);
    });
  });
}
