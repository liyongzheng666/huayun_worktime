import '../core/constants/constants.dart';
import '../utils/attendance_anomaly_detector.dart';
import '../utils/attendance_parser.dart';
import '../utils/calendar_mark_merge.dart';
import '../utils/date_helper.dart';
import '../utils/decimal_hours.dart';
import '../utils/reminder_day_policy.dart';
import '../utils/smart_day_type_helper.dart';
import '../utils/work_time_calculator.dart';
import 'attendance_baseline_service.dart';
import 'notification_service.dart';
import 'reminder_attendance_fetcher.dart';
import 'storage_service.dart';

/// 打卡提醒检测服务
class PunchReminderService {
  /// 检查上班打卡
  static Future<void> checkMorningPunch() async {
    final notification = NotificationService();
    await notification.initialize();

    try {
      // 检查是否法定节假日
      if (await _isLegalHoliday()) {
        return; // 法定节假日不提醒
      }

      // 尝试联网获取今日考勤
      final result = await _fetchTodayAttendanceWithStatus();
      final attendance = result['data'] as Map<String, dynamic>?;
      final isTokenExpired = result['tokenExpired'] as bool;

      if (isTokenExpired) {
        // Token失效，提示用户重新登录
        await notification.showNotification(
          id: 101,
          title: '⚠️ 登录已过期',
          body: '请打开App重新登录后查看打卡状态',
        );
        return;
      }

      if (attendance == null) {
        // 无网络，发送通用提醒
        await notification.showNotification(
          id: 101,
          title: '上班打卡提醒',
          body: '记得检查今天的打卡状态哦~',
        );
        return;
      }

      // 解析打卡状态并结合日常上班基准检测是否偏晚疑似漏打早卡
      final message = await buildMorningNotificationMessage(
        attendance,
        titlePrefix: '',
      );
      await notification.showNotification(
        id: 101,
        title: message.title,
        body: message.body,
      );
    } catch (e) {
      // 出错时发送通用提醒
      await notification.showNotification(
        id: 101,
        title: '上班打卡提醒',
        body: '记得检查今天的打卡状态哦~',
      );
    }
  }

  /// 检查下班打卡
  static Future<void> checkEveningPunch() async {
    final notification = NotificationService();
    await notification.initialize();

    try {
      // 检查是否法定节假日
      if (await _isLegalHoliday()) {
        return;
      }

      // 尝试联网获取今日考勤
      final result = await _fetchTodayAttendanceWithStatus();
      final attendance = result['data'] as Map<String, dynamic>?;
      final isTokenExpired = result['tokenExpired'] as bool;

      if (isTokenExpired) {
        // Token失效，提示用户重新登录
        await notification.showNotification(
          id: 102,
          title: '⚠️ 登录已过期',
          body: '请打开App重新登录后查看打卡和工时状态',
        );
        return;
      }

      if (attendance == null) {
        // 无网络，发送通用提醒
        await notification.showNotification(
          id: 102,
          title: '下班打卡提醒',
          body: '记得检查今天的打卡和工时状态~',
        );
        return;
      }

      // 解析打卡状态和工时（叠加当日手工纠正与日常基准）
      final message = await buildEveningNotificationMessage(
        attendance,
        titlePrefix: '',
      );
      await notification.showNotification(
        id: 102,
        title: message.title,
        body: message.body,
      );
    } catch (e) {
      await notification.showNotification(
        id: 102,
        title: '下班打卡提醒',
        body: '记得检查今天的打卡和工时状态~',
      );
    }
  }

  /// 发送测试通知（完整测试流程）
  /// 1. 立即发送测试成功通知
  /// 2. 1秒后强制触发上班打卡提醒
  /// 3. 再1秒后强制触发下班打卡提醒
  static Future<void> sendTestNotification() async {
    final notification = NotificationService();
    await notification.initialize();

    // 第一步：发送测试成功通知
    await notification.showNotification(
      id: 100,
      title: '🔔 测试通知 (1/3)',
      body: '提醒功能测试中，接下来将模拟上班和下班提醒...',
    );

    // 第二步：1秒后触发上班打卡提醒（强制触发，不检查节假日）
    await Future.delayed(const Duration(seconds: 1));
    await _sendMorningPunchNotificationForTest();

    // 第三步：再1秒后触发下班打卡提醒（强制触发，不检查节假日）
    await Future.delayed(const Duration(seconds: 1));
    await _sendEveningPunchNotificationForTest();
  }

  /// 测试用：强制发送上班打卡提醒（不检查节假日）
  static Future<void> _sendMorningPunchNotificationForTest() async {
    final notification = NotificationService();
    await notification.initialize();

    try {
      final result = await _fetchTodayAttendanceWithStatus();
      final attendance = result['data'] as Map<String, dynamic>?;
      final isTokenExpired = result['tokenExpired'] as bool;

      if (isTokenExpired) {
        await notification.showNotification(
          id: 101,
          title: '⚠️ 上班提醒测试 (2/3)',
          body: '登录已过期，请重新登录',
        );
        return;
      }

      if (attendance == null) {
        await notification.showNotification(
          id: 101,
          title: '上班打卡提醒 (2/3)',
          body: '记得检查今天的打卡状态哦~',
        );
        return;
      }

      final message = await buildMorningNotificationMessage(
        attendance,
        titlePrefix: ' (2/3)',
      );
      await notification.showNotification(
        id: 101,
        title: message.title,
        body: message.body,
      );
    } catch (e) {
      await notification.showNotification(
        id: 101,
        title: '上班打卡提醒 (2/3)',
        body: '记得检查今天的打卡状态哦~',
      );
    }
  }

  /// 测试用：强制发送下班打卡提醒（不检查节假日）
  static Future<void> _sendEveningPunchNotificationForTest() async {
    final notification = NotificationService();
    await notification.initialize();

    try {
      final result = await _fetchTodayAttendanceWithStatus();
      final attendance = result['data'] as Map<String, dynamic>?;
      final isTokenExpired = result['tokenExpired'] as bool;

      if (isTokenExpired) {
        await notification.showNotification(
          id: 102,
          title: '⚠️ 下班提醒测试 (3/3)',
          body: '登录已过期，请重新登录',
        );
        return;
      }

      if (attendance == null) {
        await notification.showNotification(
          id: 102,
          title: '下班打卡提醒 (3/3)',
          body: '记得检查今天的打卡和工时状态~',
        );
        return;
      }

      final message = await buildEveningNotificationMessage(
        attendance,
        titlePrefix: ' (3/3)',
      );
      await notification.showNotification(
        id: 102,
        title: message.title,
        body: message.body,
      );
    } catch (e) {
      await notification.showNotification(
        id: 102,
        title: '下班打卡提醒 (3/3)',
        body: '记得检查今天的打卡和工时状态~',
      );
    }
  }

  /// 构造上班提醒通知文案（供生产与单元测试共用）。
  static Future<({String title, String body})> buildMorningNotificationMessage(
    Map<String, dynamic> attendance, {
    String titlePrefix = '',
    StorageService? storage,
    DateTime? now,
  }) async {
    await WorkTimeCalculator.initialize();
    final resolvedStorage = storage ?? StorageService();
    final moment = now ?? DateTime.now();
    final merged = await _buildTodayMergedRow(
      attendance,
      storage: resolvedStorage,
      now: moment,
    );
    final checkInTime = CalendarMarkMerge.effectiveCheckIn(merged);
    if (checkInTime == null) {
      return (title: '上班打卡提醒$titlePrefix', body: '今天还没有打上班卡，别忘了打卡！');
    }

    final context = await AttendanceBaselineService(
      storage: resolvedStorage,
    ).loadContext(referenceDate: moment);
    final anomaly = AttendanceAnomalyDetector.detectDay(
      dateStr: DateHelper.formatDate(DateHelper.getWorkDate(now: moment)),
      dayData: merged,
      baseline: context.baseline,
      settings: context.settings,
      now: moment,
    );
    if (anomaly != null && anomaly.isLateSuspected) {
      final base = context.baseline.effectiveTimeStr ?? '日常时间';
      return (
        title: '上班打卡异常提醒$titlePrefix',
        body: '已打上班卡：$checkInTime（比日常 $base 偏晚，如早间忘打卡可在 App 纠正工时）',
      );
    }
    return (title: '上班打卡状态$titlePrefix', body: '已打上班卡：$checkInTime');
  }

  /// 构造下班提醒通知文案（同步 App 内早退/未打下班卡/疑似漏早卡口径，供生产与单测共用）。
  static Future<({String title, String body})> buildEveningNotificationMessage(
    Map<String, dynamic> attendance, {
    String titlePrefix = '',
    StorageService? storage,
    DateTime? now,
  }) async {
    await WorkTimeCalculator.initialize();
    final resolvedStorage = storage ?? StorageService();
    final moment = now ?? DateTime.now();
    final merged = await _buildTodayMergedRow(
      attendance,
      storage: resolvedStorage,
      now: moment,
    );
    final checkInTime = CalendarMarkMerge.effectiveCheckIn(merged);
    final checkOutTime = CalendarMarkMerge.effectiveCheckOut(merged);
    final workHours = CalendarMarkMerge.effectiveHours(merged);
    final hoursCents = DecimalHours.tryHundredths(workHours) ?? 0;

    if (checkOutTime == null) {
      if (checkInTime != null) {
        return (
          title: '下班打卡提醒$titlePrefix',
          body: '今天尚未打下班卡，请确认是否早退或遗忘打卡！',
        );
      }
      return (
        title: '下班打卡提醒$titlePrefix',
        body: '今天还没有打卡记录，别忘了确认打卡状态！',
      );
    }

    if (hoursCents < AttendanceAnomalyDetector.standardWorkHundredths) {
      return (
        title: '下班工时不足提醒$titlePrefix',
        body:
            '已打下班卡：$checkOutTime，工时 ${WorkTimeCalculator.formatHours(workHours)} 小时不足 8H，请确认是否早退或遗忘打卡',
      );
    }

    final context = await AttendanceBaselineService(
      storage: resolvedStorage,
    ).loadContext(referenceDate: moment);
    final anomaly = AttendanceAnomalyDetector.detectDay(
      dateStr: DateHelper.formatDate(DateHelper.getWorkDate(now: moment)),
      dayData: merged,
      baseline: context.baseline,
      settings: context.settings,
      now: moment,
    );
    if (anomaly != null && anomaly.isLateSuspected) {
      return (
        title: '下班打卡核对$titlePrefix',
        body:
            '已打下班卡：$checkOutTime，工时 ${WorkTimeCalculator.formatHours(workHours)} 小时（早卡 ${checkInTime ?? '--:--'} 偏晚，请确认是否早上忘打卡）',
      );
    }

    return (
      title: '下班打卡状态$titlePrefix',
      body: '已打下班卡：$checkOutTime，工时 ${WorkTimeCalculator.formatHours(workHours)} 小时',
    );
  }

  static Future<Map<String, dynamic>> _buildTodayMergedRow(
    Map<String, dynamic> attendance, {
    required StorageService storage,
    required DateTime now,
  }) async {
    final dailyDetail = attendance['dailyDetail'] as Map<String, dynamic>?;
    final parsed = AttendanceParser.parse(dailyDetail);
    final dateStr = DateHelper.formatDate(DateHelper.getWorkDate(now: now));
    var row = <String, dynamic>{
      'type': parsed.isRestDay
          ? AppConstants.typeOvertime
          : AppConstants.typeWorkday,
      'hours': parsed.hours,
      'apiHours': parsed.hours,
      'checkIn': parsed.checkIn,
      'checkOut': parsed.checkOut,
      'isLate': parsed.isLate,
      'isEarlyLeave': parsed.isEarlyLeave,
      'hasCrossDayPunch': parsed.hasCrossDayPunch,
      'crossDayPunchTime': parsed.crossDayPunchTime,
      'isManual': false,
      SmartDayTypeHelper.dataSourceStatusKey:
          SmartDayTypeHelper.dataSourceStatusApiConfirmed,
    };
    final teamNo = await storage.loadTeamNo();
    if (teamNo != null && teamNo.isNotEmpty) {
      final marks = await storage.loadCalendarMarks(teamNo);
      final mark = marks[dateStr];
      if (mark != null) {
        row = CalendarMarkMerge.applyMark(row, mark);
      }
    }
    return row;
  }

  /// 获取今日考勤数据（带Token状态）
  /// 返回 {'data': Map?, 'tokenExpired': bool}
  static Future<Map<String, dynamic>> _fetchTodayAttendanceWithStatus() async {
    final result = await ReminderAttendanceFetcher().fetchToday();
    return {'data': result.data, 'tokenExpired': result.tokenExpired};
  }

  /// 检查是否为休息日（不需要提醒）
  /// 休息日包括：法定节假日、普通周末（非调休）
  static Future<bool> _isLegalHoliday() async {
    return ReminderDayPolicy().shouldSkipWorkReminder(DateTime.now());
  }
}
