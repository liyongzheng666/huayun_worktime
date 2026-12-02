import 'package:flutter/foundation.dart';

import '../core/constants/constants.dart';
import '../models/today_wrap_up.dart';
import 'decimal_hours.dart';
import 'smart_day_type_helper.dart';
import 'work_time_calculator.dart';

/// 工时小财的心情状态
enum XiaoCaiMood {
  /// 未打上班卡 / 考勤未确认
  morning,

  /// 正常搬砖中
  working,

  /// 午休充电中
  lunch,

  /// 距离下一个 BOSS 0.1h 刻度仅差 1~3 分钟
  nearRoundUp,

  /// 今日已达标或日志已提交
  completed,

  /// 工时达到或超过 140%（11.20h）告警
  overwork,

  /// 周末 / 节假日 / 请假无工时
  rest,
}

/// 工时小财在今日工作台的展示状态
@immutable
class XiaoCaiState {
  const XiaoCaiState({
    required this.mood,
    required this.message,
    required this.accessibilityLabel,
    this.minutesToNextStep,
    this.nextStepHours,
  });

  final XiaoCaiMood mood;
  final String message;
  final String accessibilityLabel;
  final int? minutesToNextStep;
  final double? nextStepHours;
}

/// 纯本地推导「工时小财」心情与互动台词，不发起任何网络请求。
class XiaoCaiMoodResolver {
  XiaoCaiMoodResolver._();

  static const String purrMessage = '呼噜呼噜…小财很舒服，祝你准点收工 🖤';
  static const String puffedMessage = '哼！触发【炸毛小财】⚡ 快去认真摸鱼！';

  static const List<String> pokeMessages = [
    '喵呜？干嘛戳我！',
    '别撸啦，毛要炸了 ฅ`ω´ฅ',
    '小鱼干交出来就原谅你 🐟',
    '再摸一下，今天准点下班 ✨',
  ];

  static ({String message, bool isPuffed}) resolvePoke(int pokeCount) {
    if (pokeCount > 0 && pokeCount % 5 == 0) {
      return (message: puffedMessage, isPuffed: true);
    }
    final index = pokeCount <= 0 ? 0 : (pokeCount - 1) % pokeMessages.length;
    return (message: pokeMessages[index], isPuffed: false);
  }

  static XiaoCaiState resolve({
    required DateTime now,
    required int? checkInMinutes,
    required double? estimatedHours,
    required double effectiveHours,
    String? dayType,
    TodayWrapUpSummary? summary,
    bool attendanceFailed = false,
    int? lunchStartMinutes,
    int? lunchEndMinutes,
  }) {
    final nowMinutes = now.hour * 60 + now.minute;
    final effectiveCents = DecimalHours.tryHundredths(effectiveHours) ?? 0;
    final isRestOrLeave =
        SmartDayTypeHelper.isRestDayType(dayType) ||
        dayType == AppConstants.typeLeave;

    // 1. 休假/请假且无打卡工时
    if (isRestOrLeave && checkInMinutes == null && effectiveCents <= 0) {
      return const XiaoCaiState(
        mood: XiaoCaiMood.rest,
        message: '放假最大，小财陪你躺平晒太阳 🌸',
        accessibilityLabel: '工时小财休息中：放假最大，小财陪你躺平晒太阳',
      );
    }

    // 2. 考勤未确认或未打上班卡
    if (attendanceFailed) {
      return const XiaoCaiState(
        mood: XiaoCaiMood.morning,
        message: '考勤还没查清，拉一下刷新看看 ☕',
        accessibilityLabel: '工时小财提醒：考勤还没查清，拉一下刷新看看',
      );
    }

    if (checkInMinutes == null || nowMinutes < checkInMinutes) {
      return const XiaoCaiState(
        mood: XiaoCaiMood.morning,
        message: '早呀！小财陪你，别忘打上班卡 ☕',
        accessibilityLabel: '工时小财提醒：早呀，小财陪你，别忘打上班卡',
      );
    }

    // 3. 超时告警 ≥ 140%（11.20 小时）
    final activeHours = estimatedHours ?? effectiveHours;
    final activeCents = DecimalHours.tryHundredths(activeHours) ?? 0;
    if (activeCents >= 1120) {
      return const XiaoCaiState(
        mood: XiaoCaiMood.overwork,
        message: '超 140% 啦快跑！明天再干 🚨',
        accessibilityLabel: '工时小财提醒：工时已超140%，注意休息',
      );
    }

    // 4. 午休时段（且今日日志未提交）
    final lunchStart = lunchStartMinutes ?? WorkTimeCalculator.lunchStartMinutes;
    final lunchEnd = lunchEndMinutes ?? WorkTimeCalculator.lunchEndMinutes;
    final logSubmitted = summary?.primaryAction == TodayWrapUpAction.viewLog;
    if (!logSubmitted &&
        lunchEnd > lunchStart &&
        nowMinutes >= lunchStart &&
        nowMinutes < lunchEnd) {
      return const XiaoCaiState(
        mood: XiaoCaiMood.lunch,
        message: '小财充电中，快去午睡会儿 💤',
        accessibilityLabel: '工时小财午睡中：小财充电中，快去午睡会儿',
      );
    }

    // 5. 今日日志已提交
    if (logSubmitted) {
      return const XiaoCaiState(
        mood: XiaoCaiMood.completed,
        message: '日志已交，准点回家摸小财 ✨',
        accessibilityLabel: '工时小财开心：日志已交，准点回家摸小财',
      );
    }

    // 6. 距离下一个 BOSS 0.1h 刻度只差 1~3 分钟
    if (estimatedHours != null && estimatedHours.isFinite && estimatedHours > 0) {
      final minsLeft = WorkTimeCalculator.minutesToNextBossStep(estimatedHours);
      if (minsLeft >= 1 && minsLeft <= 3) {
        final nextHours = WorkTimeCalculator.nextBossStepHours(estimatedHours);
        final formatted = WorkTimeCalculator.formatHours(nextHours);
        return XiaoCaiState(
          mood: XiaoCaiMood.nearRoundUp,
          message: '再摸 $minsLeft 分钟就能凑满 ${formatted}h 小鱼干啦 🐟',
          accessibilityLabel: '工时小财提示：再摸 $minsLeft 分钟就能凑满 $formatted 小时',
          minutesToNextStep: minsLeft,
          nextStepHours: nextHours,
        );
      }
    }

    // 7. 满 8.00 小时
    if (activeCents >= 800) {
      return const XiaoCaiState(
        mood: XiaoCaiMood.completed,
        message: '满 8 小时啦！收拾收拾准备溜 ✨',
        accessibilityLabel: '工时小财开心：满 8 小时啦，准备收工',
      );
    }

    // 8. 默认搬砖中
    return const XiaoCaiState(
      mood: XiaoCaiMood.working,
      message: '戴好耳机，小财陪你稳稳攒工时 ⌨️',
      accessibilityLabel: '工时小财陪伴中：戴好耳机，稳稳攒工时',
    );
  }
}
