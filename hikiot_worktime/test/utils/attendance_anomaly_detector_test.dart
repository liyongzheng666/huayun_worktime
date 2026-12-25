import 'package:flutter_test/flutter_test.dart';
import 'package:hikiot_worktime/core/constants/constants.dart';
import 'package:hikiot_worktime/models/attendance_anomaly.dart';
import 'package:hikiot_worktime/utils/attendance_anomaly_detector.dart';
import 'package:hikiot_worktime/utils/attendance_parser.dart';
import 'package:hikiot_worktime/utils/calendar_mark_merge.dart';
import 'package:hikiot_worktime/utils/smart_day_type_helper.dart';

void main() {
  group('AttendanceAnomalyDetector 日常上班时间中位数基准', () {
    test('按近 60 天正常工作日原始打卡计算中位数，忽略离群点与非工作日', () {
      final today = DateTime(2026, 12, 25);
      final history = <String, Map<String, dynamic>>{
        // 5 个正常工作日：07:55, 08:00, 08:02, 08:05, 10:15 -> 中位数 08:02 (482)
        '2026-12-15': {'type': AppConstants.typeWorkday, 'checkIn': '07:55'},
        '2026-12-16': {'type': AppConstants.typeWorkday, 'checkIn': '08:00'},
        '2026-12-17': {'type': AppConstants.typeWorkday, 'checkIn': '08:02'},
        '2026-12-18': {'type': AppConstants.typeWorkday, 'checkIn': '08:05'},
        '2026-12-21': {'type': AppConstants.typeWorkday, 'checkIn': '10:15'},
        // 以下应被过滤，不污染日常上班时间基准：
        '2026-12-19': {'type': AppConstants.typeOvertime, 'checkIn': '11:00'},
        '2026-12-20': {'type': AppConstants.typeRestDay, 'checkIn': '12:00'},
        '2026-12-22': {
          'type': AppConstants.typeWorkday,
          'checkIn': '11:30',
          'correctionMode': CalendarMarkMerge.correctionModeTime,
          'correctedCheckIn': '08:00',
        },
        // 凌晨跨天打卡（< 04:00）不拉低早间基准
        '2026-12-23': {'type': AppConstants.typeWorkday, 'checkIn': '00:35'},
        // 超过 60 天的旧数据不计入
        '2026-10-01': {'type': AppConstants.typeWorkday, 'checkIn': '09:30'},
      };

      final baseline = AttendanceAnomalyDetector.computeBaseline(
        historyRows: history,
        today: today,
      );

      expect(baseline.sampleCount, 5);
      expect(baseline.autoMedianMinutes, 8 * 60 + 2);
      expect(baseline.effectiveTimeStr, '08:02');
      expect(baseline.isManual, isFalse);
    });

    test('有效样本不足 3 天时不产出自动中位数，手动固定基准始终优先', () {
      final today = DateTime(2026, 12, 25);
      final sparse = <String, Map<String, dynamic>>{
        '2026-12-23': {'type': AppConstants.typeWorkday, 'checkIn': '08:00'},
        '2026-12-24': {'type': AppConstants.typeWorkday, 'checkIn': '08:10'},
      };

      final autoOnly = AttendanceAnomalyDetector.computeBaseline(
        historyRows: sparse,
        today: today,
      );
      expect(autoOnly.sampleCount, 2);
      expect(autoOnly.autoMedianMinutes, isNull);
      expect(autoOnly.hasBaseline, isFalse);

      final withManual = AttendanceAnomalyDetector.computeBaseline(
        historyRows: sparse,
        today: today,
        manualStartMinutes: 8 * 60,
      );
      expect(withManual.isManual, isTrue);
      expect(withManual.effectiveTimeStr, '08:00');
    });
  });

  group('AttendanceAnomalyDetector 问题日期判定全矩阵', () {
    const settings = AttendanceAnomalySettings(
      enabled: true,
      lateThresholdMinutes: 60,
    );
    const baseline = DailyCheckInBaseline(
      autoMedianMinutes: 8 * 60,
      sampleCount: 10,
    );
    final now = DateTime(2026, 12, 25, 17, 30);

    Map<String, dynamic> confirmedRow({
      String type = AppConstants.typeWorkday,
      String? checkIn,
      String? checkOut,
      double hours = 0.0,
      bool isManual = false,
    }) => {
      'type': type,
      'checkIn': checkIn,
      'checkOut': checkOut,
      'hours': hours,
      'apiHours': hours,
      'isManual': isManual,
      SmartDayTypeHelper.dataSourceStatusKey:
          SmartDayTypeHelper.dataSourceStatusApiConfirmed,
    };

    test('历史工作日：只打晚卡缺早卡标 missingCheckIn，且不再被误判请假', () {
      final parsed = AttendanceParser.parse({
        'shiftId': 1,
        'shiftName': '工作日',
        'shiftDetails': [
          {'clockInTime': null, 'clockOffTime': '18:10'},
        ],
      });
      expect(parsed.hasValidData, isTrue);
      expect(parsed.hasCheckIn, isFalse);
      expect(parsed.hasCheckOut, isTrue);

      final inferred = SmartDayTypeHelper.inferDayType(
        currentType: AppConstants.typeWorkday,
        hours: 0,
        dateStr: '2026-12-24',
        hasCheckIn: parsed.hasCheckIn,
        hasCheckOut: parsed.hasCheckOut,
        dataSourceStatus: DayDataSourceStatus.apiConfirmed,
        currentWorkDate: DateTime(2026, 12, 25),
      );
      expect(inferred, isNull);

      final anomaly = AttendanceAnomalyDetector.detectDay(
        dateStr: '2026-12-24',
        dayData: confirmedRow(checkIn: null, checkOut: '18:10', hours: 0.0),
        baseline: baseline,
        settings: settings,
        now: now,
      );
      expect(anomaly, isNotNull);
      expect(anomaly!.kinds, [AttendanceAnomalyKind.missingCheckIn]);
    });

    test('历史工作日：早卡比日常晚 >= 60 分钟，即使加班满 8.50H 依然提示疑似忘打早卡', () {
      final anomaly = AttendanceAnomalyDetector.detectDay(
        dateStr: '2026-12-24',
        dayData: confirmedRow(checkIn: '10:00', checkOut: '19:30', hours: 8.5),
        baseline: baseline,
        settings: settings,
        now: now,
      );
      expect(anomaly, isNotNull);
      expect(anomaly!.kinds, [
        AttendanceAnomalyKind.lateCheckInSuspectedMissed,
      ]);
      expect(anomaly.detail, contains('比日常 08:00 晚 2 小时'));
    });

    test('历史工作日：完整打卡但工时不足 8H 提示早退/漏卡；满 8H 且偏晚不足阈值正常通过', () {
      final shortDay = AttendanceAnomalyDetector.detectDay(
        dateStr: '2026-12-24',
        dayData: confirmedRow(checkIn: '08:00', checkOut: '16:59', hours: 7.98),
        baseline: baseline,
        settings: settings,
        now: now,
      );
      expect(shortDay, isNotNull);
      expect(shortDay!.kinds, [AttendanceAnomalyKind.insufficientHours]);

      final normalDay = AttendanceAnomalyDetector.detectDay(
        dateStr: '2026-12-24',
        dayData: confirmedRow(checkIn: '08:59', checkOut: '17:59', hours: 8.0),
        baseline: baseline,
        settings: settings,
        now: now,
      );
      expect(normalDay, isNull);
    });

    test('周末加班日不强求满 8H 或 8 点上班，仅在单边缺卡时标问题', () {
      final shortOvertime = AttendanceAnomalyDetector.detectDay(
        dateStr: '2026-12-19',
        dayData: confirmedRow(
          type: AppConstants.typeOvertime,
          checkIn: '10:30',
          checkOut: '15:00',
          hours: 3.5,
        ),
        baseline: baseline,
        settings: settings,
        now: now,
      );
      expect(shortOvertime, isNull);

      final missingOutOvertime = AttendanceAnomalyDetector.detectDay(
        dateStr: '2026-12-19',
        dayData: confirmedRow(
          type: AppConstants.typeOvertime,
          checkIn: '10:30',
          checkOut: null,
          hours: 0.0,
        ),
        baseline: baseline,
        settings: settings,
        now: now,
      );
      expect(missingOutOvertime, isNotNull);
      expect(missingOutOvertime!.kinds, [
        AttendanceAnomalyKind.missingCheckOut,
      ]);
    });

    test('今天进行中：16:59 不误报未打下班卡，17:00 起提醒确认是否早退或忘打卡', () {
      final todayRow = confirmedRow(
        checkIn: '08:00',
        checkOut: null,
        hours: 0.0,
      );

      final beforeOff = AttendanceAnomalyDetector.detectDay(
        dateStr: '2026-12-25',
        dayData: todayRow,
        baseline: baseline,
        settings: settings,
        now: DateTime(2026, 12, 25, 16, 59),
        lunchDurationMinutes: 60,
      );
      expect(beforeOff, isNull);

      final afterOff = AttendanceAnomalyDetector.detectDay(
        dateStr: '2026-12-25',
        dayData: todayRow,
        baseline: baseline,
        settings: settings,
        now: DateTime(2026, 12, 25, 17, 0),
        lunchDurationMinutes: 60,
      );
      expect(afterOff, isNotNull);
      expect(afterOff!.kinds, [AttendanceAnomalyKind.eveningNoCheckOutYet]);
      expect(afterOff.detail, contains('17:00'));
    });

    test('确认如实记录消标在原始打卡不变时生效，后台补录变出新打卡后重新评估', () {
      final raw = confirmedRow(checkIn: '08:00', checkOut: '16:30', hours: 7.5);
      final sig = AttendanceAnomalyDetector.punchSignatureFromRow(raw);
      final dismissed = CalendarMarkMerge.applyMark(
        raw,
        CalendarMarkMerge.buildDismissAnomalyMark(punchSignature: sig),
      );

      expect(
        AttendanceAnomalyDetector.detectDay(
          dateStr: '2026-12-24',
          dayData: dismissed,
          baseline: baseline,
          settings: settings,
          now: now,
        ),
        isNull,
      );

      // 模拟海康接口返回了新下班时间 16:45（7.75h），原始签名变化后重新触发提醒
      final changedRaw = confirmedRow(
        checkIn: '08:00',
        checkOut: '16:45',
        hours: 7.75,
      );
      final reMerged = CalendarMarkMerge.applyMark(
        changedRaw,
        CalendarMarkMerge.buildDismissAnomalyMark(punchSignature: sig),
      );
      final reDetected = AttendanceAnomalyDetector.detectDay(
        dateStr: '2026-12-24',
        dayData: reMerged,
        baseline: baseline,
        settings: settings,
        now: now,
      );
      expect(reDetected, isNotNull);
      expect(reDetected!.kinds, [AttendanceAnomalyKind.insufficientHours]);
    });
  });

  group('CalendarMarkMerge 双模式工时纠正与单边锁定', () {
    test('直接输入工时严格截断两位不四舍五入，且保留工作日原类型与原始打卡', () {
      final raw = <String, dynamic>{
        'type': AppConstants.typeWorkday,
        'checkIn': '10:00',
        'checkOut': '17:30',
        'hours': 6.5,
        'apiHours': 6.5,
        'isManual': false,
        SmartDayTypeHelper.dataSourceStatusKey:
            SmartDayTypeHelper.dataSourceStatusApiConfirmed,
      };
      final mark = CalendarMarkMerge.buildHoursCorrectionMark(hours: 8.559);
      final merged = CalendarMarkMerge.applyMark(raw, mark);

      expect(merged['type'], AppConstants.typeWorkday);
      expect(merged['hours'], 8.55);
      expect(merged['checkIn'], '10:00');
      expect(merged['checkOut'], '17:30');
      expect(merged['apiHours'], 6.5);
      expect(CalendarMarkMerge.hasManualCorrection(merged), isTrue);
      expect(CalendarMarkMerge.isFullyCorrected(merged), isTrue);
    });

    test('今天单边锁上班时间 08:00，晚间真实下班卡 18:30 同步后自动衔接算出 9.50H', () {
      final mark = CalendarMarkMerge.buildTimeCorrectionMark(
        checkIn: '08:00',
        checkOut: null,
      );

      final daytimeRaw = <String, dynamic>{
        'type': AppConstants.typeWorkday,
        'checkIn': '10:05',
        'checkOut': null,
        'hours': 0.0,
        'apiHours': 0.0,
        'isManual': false,
        SmartDayTypeHelper.dataSourceStatusKey:
            SmartDayTypeHelper.dataSourceStatusApiConfirmed,
      };
      final daytimeMerged = CalendarMarkMerge.applyMark(daytimeRaw, mark);
      expect(CalendarMarkMerge.effectiveCheckIn(daytimeMerged), '08:00');
      expect(CalendarMarkMerge.effectiveCheckOut(daytimeMerged), isNull);
      expect(CalendarMarkMerge.needsLiveCheckOutSync(daytimeMerged), isTrue);
      expect(CalendarMarkMerge.isFullyCorrected(daytimeMerged), isFalse);
      expect(daytimeMerged['hours'], 0.0);

      // 晚间真实下班卡 18:30 同步到达
      final eveningRaw = <String, dynamic>{
        ...daytimeRaw,
        'checkOut': '18:30',
        'hours': 7.41,
        'apiHours': 7.41,
      };
      final eveningMerged = CalendarMarkMerge.applyMark(eveningRaw, mark);
      expect(CalendarMarkMerge.effectiveCheckIn(eveningMerged), '08:00');
      expect(CalendarMarkMerge.effectiveCheckOut(eveningMerged), '18:30');
      expect(eveningMerged['hours'], 9.5);
      expect(eveningMerged['checkIn'], '10:05');
      expect(eveningMerged['type'], AppConstants.typeWorkday);
      expect(CalendarMarkMerge.isFullyCorrected(eveningMerged), isTrue);
    });
  });
}
