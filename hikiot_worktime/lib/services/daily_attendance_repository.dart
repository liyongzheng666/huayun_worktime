import '../core/constants/constants.dart';
import '../utils/attendance_parser.dart';
import '../utils/calendar_mark_merge.dart';
import '../utils/date_helper.dart';
import '../utils/holiday_utils.dart';
import '../utils/smart_day_type_helper.dart';
import 'hikiot_api_client.dart';
import 'storage_service.dart';

typedef DailyAttendanceApiLoader =
    Future<Map<String, dynamic>?> Function(
      String token,
      String date,
      String personNo,
    );

enum DailyAttendanceLoadStatus {
  loaded,
  missingTeam,
  missingToken,
  missingPersonNo,
}

class DailyAttendanceLoadResult {
  const DailyAttendanceLoadResult({
    required this.status,
    required this.teamNo,
    required this.holidayPlan,
    required this.dayData,
    required this.pinnedTarget,
    required this.baseTarget,
    required this.minTarget,
    this.attendanceData,
  });

  final DailyAttendanceLoadStatus status;
  final String? teamNo;
  final Map<String, String> holidayPlan;
  final Map<String, dynamic> dayData;
  final Map<String, dynamic>? attendanceData;
  final int? pinnedTarget;
  final int baseTarget;

  /// 目标进度列表的起点百分比
  final int minTarget;
}

class DailyMarkMutationResult {
  const DailyMarkMutationResult({
    required this.teamNo,
    required this.dateStr,
    required this.dayData,
  });

  final String teamNo;
  final String dateStr;
  final Map<String, dynamic> dayData;
}

class DailyAttendanceRepository {
  DailyAttendanceRepository({
    StorageService? storage,
    DailyAttendanceApiLoader? loadDailyAttendance,
  }) : _storage = storage ?? StorageService(),
       _loadDailyAttendance = loadDailyAttendance ?? _defaultLoadDaily;

  final StorageService _storage;
  final DailyAttendanceApiLoader _loadDailyAttendance;

  Future<DailyAttendanceLoadResult> load(
    DateTime selectedDate, {
    DateTime? workDate,
  }) async {
    final pinnedTarget = await _storage.loadPinnedTarget();
    final baseTarget = await _storage.loadBaseTarget();
    final minTarget = await _storage.loadMinTarget();
    final teamNo = await _storage.loadTeamNo();
    final dateKey = DateHelper.formatDate(selectedDate);

    if (teamNo == null) {
      return _result(
        status: DailyAttendanceLoadStatus.missingTeam,
        selectedDate: selectedDate,
        dateKey: dateKey,
        teamNo: null,
        holidayPlan: const {},
        dayData: const {},
        pinnedTarget: pinnedTarget,
        baseTarget: baseTarget,
        minTarget: minTarget,
      );
    }

    final holidayPlan = await _loadHolidayPlan(selectedDate);
    var dayData = await _buildDefaultDayData(
      selectedDate: selectedDate,
      dateKey: dateKey,
      teamNo: teamNo,
      holidayPlan: holidayPlan,
    );

    final effectiveWorkDate = workDate ?? DateHelper.getWorkDate();
    if (selectedDate.isAfter(effectiveWorkDate)) {
      return _result(
        status: DailyAttendanceLoadStatus.loaded,
        selectedDate: selectedDate,
        dateKey: dateKey,
        teamNo: teamNo,
        holidayPlan: holidayPlan,
        dayData: dayData,
        pinnedTarget: pinnedTarget,
        baseTarget: baseTarget,
        minTarget: minTarget,
      );
    }

    final token = await _storage.loadToken();
    if (token == null || token.isEmpty) {
      return _result(
        status: DailyAttendanceLoadStatus.missingToken,
        selectedDate: selectedDate,
        dateKey: dateKey,
        teamNo: teamNo,
        holidayPlan: holidayPlan,
        dayData: dayData,
        pinnedTarget: pinnedTarget,
        baseTarget: baseTarget,
        minTarget: minTarget,
      );
    }

    final personNo = await _storage.loadPersonNo();
    if (personNo == null || personNo.isEmpty) {
      return _result(
        status: DailyAttendanceLoadStatus.missingPersonNo,
        selectedDate: selectedDate,
        dateKey: dateKey,
        teamNo: teamNo,
        holidayPlan: holidayPlan,
        dayData: dayData,
        pinnedTarget: pinnedTarget,
        baseTarget: baseTarget,
        minTarget: minTarget,
      );
    }

    final response = await _loadDailyAttendance(token, dateKey, personNo);
    if (response == null) {
      return _result(
        status: DailyAttendanceLoadStatus.loaded,
        selectedDate: selectedDate,
        dateKey: dateKey,
        teamNo: teamNo,
        holidayPlan: holidayPlan,
        dayData: dayData,
        pinnedTarget: pinnedTarget,
        baseTarget: baseTarget,
        minTarget: minTarget,
      );
    }

    final attendance = AttendanceParser.parseFromResponse(response);
    final attendanceData = _toAttendanceData(attendance);
    dayData = await _applyAttendance(
      selectedDate: selectedDate,
      dateKey: dateKey,
      teamNo: teamNo,
      holidayPlan: holidayPlan,
      dayData: dayData,
      attendance: attendance,
    );

    return _result(
      status: DailyAttendanceLoadStatus.loaded,
      selectedDate: selectedDate,
      dateKey: dateKey,
      teamNo: teamNo,
      holidayPlan: holidayPlan,
      dayData: dayData,
      attendanceData: attendanceData,
      pinnedTarget: pinnedTarget,
      baseTarget: baseTarget,
      minTarget: minTarget,
    );
  }

  /// 保存双模式工时纠正（保留原日期类型并同步重算当日展示数据）。
  Future<DailyMarkMutationResult?> saveDurationCorrection({
    required DateTime selectedDate,
    required Map<String, dynamic> currentData,
    Map<String, dynamic>? attendanceData,
    String? checkIn,
    String? checkOut,
    double? directHours,
    String? teamNo,
  }) async {
    final resolvedTeamNo = teamNo ?? await _storage.loadTeamNo();
    if (resolvedTeamNo == null) return null;

    final dateStr = DateHelper.formatDate(selectedDate);
    final marks = await _storage.loadCalendarMarks(resolvedTeamNo);
    final existingMark = marks[dateStr];
    final markData = directHours != null
        ? CalendarMarkMerge.buildHoursCorrectionMark(
            existingMark: existingMark,
            hours: directHours,
          )
        : CalendarMarkMerge.buildTimeCorrectionMark(
            existingMark: existingMark,
            checkIn: checkIn,
            checkOut: checkOut,
          );
    await _storage.saveSingleCalendarMark(resolvedTeamNo, dateStr, markData);

    final base = Map<String, dynamic>.from(currentData);
    if (attendanceData != null) {
      base['checkIn'] ??= attendanceData['checkInTime'];
      base['checkOut'] ??= attendanceData['checkOutTime'];
      base['apiHours'] ??= attendanceData['hours'];
    }
    return DailyMarkMutationResult(
      teamNo: resolvedTeamNo,
      dateStr: dateStr,
      dayData: CalendarMarkMerge.applyMark(base, markData),
    );
  }

  /// 「确认如实记录」消标。
  Future<DailyMarkMutationResult?> dismissAnomaly({
    required DateTime selectedDate,
    required Map<String, dynamic> currentData,
    required String punchSignature,
    String? teamNo,
  }) async {
    final resolvedTeamNo = teamNo ?? await _storage.loadTeamNo();
    if (resolvedTeamNo == null) return null;

    final dateStr = DateHelper.formatDate(selectedDate);
    final marks = await _storage.loadCalendarMarks(resolvedTeamNo);
    final markData = CalendarMarkMerge.buildDismissAnomalyMark(
      existingMark: marks[dateStr],
      punchSignature: punchSignature,
    );
    await _storage.saveSingleCalendarMark(resolvedTeamNo, dateStr, markData);

    return DailyMarkMutationResult(
      teamNo: resolvedTeamNo,
      dateStr: dateStr,
      dayData: CalendarMarkMerge.applyMark(currentData, markData),
    );
  }

  /// 仅清除手工工时纠正与消标，恢复原始打卡计算。
  Future<DailyMarkMutationResult?> clearDurationCorrection({
    required DateTime selectedDate,
    required Map<String, dynamic> currentData,
    required Map<String, String> holidayPlan,
    Map<String, dynamic>? attendanceData,
    String? teamNo,
  }) async {
    final resolvedTeamNo = teamNo ?? await _storage.loadTeamNo();
    if (resolvedTeamNo == null) return null;

    final dateStr = DateHelper.formatDate(selectedDate);
    final marks = await _storage.loadCalendarMarks(resolvedTeamNo);
    final stripped = CalendarMarkMerge.stripCorrectionFields(marks[dateStr]);
    if (stripped == null) {
      marks.remove(dateStr);
    } else {
      marks[dateStr] = stripped;
    }
    await _storage.saveCalendarMarks(resolvedTeamNo, marks);

    final defaultType =
        holidayPlan[dateStr] ??
        (selectedDate.weekday <= 5
            ? AppConstants.typeWorkday
            : AppConstants.typeRestDay);
    final restored = CalendarMarkMerge.restoreDefault(
      currentData,
      defaultType,
      attendanceData: attendanceData,
    );
    return DailyMarkMutationResult(
      teamNo: resolvedTeamNo,
      dateStr: dateStr,
      dayData: stripped == null
          ? restored
          : CalendarMarkMerge.applyMark(restored, stripped),
    );
  }

  Future<DailyMarkMutationResult?> saveManualMark({
    required DateTime selectedDate,
    required Map<String, dynamic> markData,
    String? teamNo,
  }) async {
    final resolvedTeamNo = teamNo ?? await _storage.loadTeamNo();
    if (resolvedTeamNo == null) return null;

    final dateStr = DateHelper.formatDate(selectedDate);
    await _storage.saveSingleCalendarMark(resolvedTeamNo, dateStr, markData);

    return DailyMarkMutationResult(
      teamNo: resolvedTeamNo,
      dateStr: dateStr,
      dayData: CalendarMarkMerge.applyMark(const {}, markData),
    );
  }

  Future<DailyMarkMutationResult?> restoreDefaultMark({
    required DateTime selectedDate,
    required Map<String, dynamic> currentData,
    required Map<String, String> holidayPlan,
    Map<String, dynamic>? attendanceData,
    String? teamNo,
  }) async {
    final resolvedTeamNo = teamNo ?? await _storage.loadTeamNo();
    if (resolvedTeamNo == null) return null;

    final dateStr = DateHelper.formatDate(selectedDate);
    final marks = await _storage.loadCalendarMarks(resolvedTeamNo);
    marks.remove(dateStr);
    await _storage.saveCalendarMarks(resolvedTeamNo, marks);

    final defaultType =
        holidayPlan[dateStr] ??
        (selectedDate.weekday <= 5
            ? AppConstants.typeWorkday
            : AppConstants.typeRestDay);

    return DailyMarkMutationResult(
      teamNo: resolvedTeamNo,
      dateStr: dateStr,
      dayData: CalendarMarkMerge.restoreDefault(
        currentData,
        defaultType,
        attendanceData: attendanceData,
      ),
    );
  }

  Future<Map<String, dynamic>> _buildDefaultDayData({
    required DateTime selectedDate,
    required String dateKey,
    required String teamNo,
    required Map<String, String> holidayPlan,
  }) async {
    final defaultType =
        holidayPlan[dateKey] ??
        (selectedDate.weekday <= 5
            ? AppConstants.typeWorkday
            : AppConstants.typeRestDay);
    var dayData = <String, dynamic>{
      'type': defaultType,
      'isManual': false,
      'hours': 0.0,
      SmartDayTypeHelper.dataSourceStatusKey:
          SmartDayTypeHelper.dataSourceStatusUnknown,
    };

    final savedMarks = await _storage.loadCalendarMarks(teamNo);
    final savedMark = savedMarks[dateKey];
    if (savedMark != null) {
      dayData = CalendarMarkMerge.applyMark(dayData, savedMark);
    }

    return dayData;
  }

  Future<Map<String, dynamic>> _applyAttendance({
    required DateTime selectedDate,
    required String dateKey,
    required String teamNo,
    required Map<String, String> holidayPlan,
    required Map<String, dynamic> dayData,
    required AttendanceData attendance,
  }) async {
    final result = Map<String, dynamic>.from(dayData);
    final newNativeType = HolidayUtils.determineNativeType(
      isRestDay: attendance.isRestDay,
      currentType: result['type'] as String? ?? '',
      isManual: result['isManual'] == true,
    );

    if (newNativeType != null) {
      result['type'] = newNativeType;
      await HolidayUtils.saveHolidayUpdate(
        year: selectedDate.year,
        dateKey: dateKey,
        newType: newNativeType,
        holidayPlan: holidayPlan,
        storage: _storage,
      );
    }

    result['checkIn'] = attendance.checkIn;
    result['checkOut'] = attendance.checkOut;
    result['apiHours'] = attendance.hours;
    result['hasCrossDayPunch'] = attendance.hasCrossDayPunch;
    result['crossDayPunchTime'] = attendance.crossDayPunchTime;
    result[SmartDayTypeHelper.dataSourceStatusKey] =
        SmartDayTypeHelper.dataSourceStatusApiConfirmed;

    final savedMarks = await _storage.loadCalendarMarks(teamNo);
    final savedMark = savedMarks[dateKey];

    if (result['isManual'] == true ||
        CalendarMarkMerge.hasPersistentUserMark(savedMark)) {
      if (savedMark != null) {
        return CalendarMarkMerge.applyMark(result, savedMark);
      }
      return result;
    }

    final newType = SmartDayTypeHelper.inferDayType(
      currentType: result['type'] as String?,
      hours: attendance.hours,
      dateStr: dateKey,
      isManual: false,
      hasCheckIn: attendance.hasCheckIn,
      hasCheckOut: attendance.hasCheckOut,
      dataSourceStatus: DayDataSourceStatus.apiConfirmed,
    );

    var changed = false;
    if (newType != null) {
      result['type'] = newType;
      result['hours'] = newType == AppConstants.typeLeave
          ? 0.0
          : attendance.hours;
      changed = true;
    } else {
      result['hours'] = attendance.hours;
    }

    if (changed) {
      await _storage.saveSingleCalendarMark(teamNo, dateKey, {
        'type': result['type'],
        'hours': result['hours'],
        'isManual': false,
        'isOvertime': result['type'] == AppConstants.typeOvertime,
        SmartDayTypeHelper.dataSourceStatusKey:
            SmartDayTypeHelper.dataSourceStatusApiConfirmed,
      });
    }

    return result;
  }

  Future<Map<String, String>> _loadHolidayPlan(DateTime selectedDate) async {
    var holidayPlan = await _storage.getHolidayPlan(selectedDate.year);
    if (holidayPlan.isEmpty) {
      holidayPlan = _storage.generateDefaultPlan(
        selectedDate.year,
        selectedDate.month,
      );
    }
    return holidayPlan;
  }

  Map<String, dynamic> _toAttendanceData(AttendanceData attendance) {
    return {
      'checkInTime': attendance.checkIn,
      'checkOutTime': attendance.checkOut,
      'hours': attendance.hours,
      'checkInPhotoUrl': attendance.checkInPhotoUrl,
      'checkOutPhotoUrl': attendance.checkOutPhotoUrl,
      'hasCrossDayPunch': attendance.hasCrossDayPunch,
      'crossDayPunchTime': attendance.crossDayPunchTime,
      SmartDayTypeHelper.dataSourceStatusKey:
          SmartDayTypeHelper.dataSourceStatusApiConfirmed,
    };
  }

  DailyAttendanceLoadResult _result({
    required DailyAttendanceLoadStatus status,
    required DateTime selectedDate,
    required String dateKey,
    required String? teamNo,
    required Map<String, String> holidayPlan,
    required Map<String, dynamic> dayData,
    required int? pinnedTarget,
    required int baseTarget,
    required int minTarget,
    Map<String, dynamic>? attendanceData,
  }) {
    return DailyAttendanceLoadResult(
      status: status,
      teamNo: teamNo,
      holidayPlan: Map<String, String>.from(holidayPlan),
      dayData: Map<String, dynamic>.from(dayData),
      attendanceData: attendanceData == null
          ? null
          : Map<String, dynamic>.from(attendanceData),
      pinnedTarget: pinnedTarget,
      baseTarget: baseTarget,
      minTarget: minTarget,
    );
  }

  static Future<Map<String, dynamic>?> _defaultLoadDaily(
    String token,
    String date,
    String personNo,
  ) {
    return HikiotApiClient(token: token).getDailyAttendance(date, personNo);
  }
}
