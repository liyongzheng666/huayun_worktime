import 'package:intl/intl.dart';

import '../core/constants/constants.dart';
import '../utils/attendance_parser.dart';
import '../utils/calendar_mark_merge.dart';
import '../utils/date_helper.dart';
import '../utils/smart_day_type_helper.dart';
import 'monthly_attendance_merge_service.dart';
import 'storage_service.dart';

typedef MonthlyAttendanceLoader =
    Future<Map<String, dynamic>?> Function(String month, String personNo);
typedef MonthlyDailyAttendanceLoader =
    Future<Map<String, dynamic>?> Function(String date, String personNo);

enum MonthlyAttendanceLoadSource { memoryCache, persistentCache, api }

class MonthlyAttendanceLoadResult {
  const MonthlyAttendanceLoadResult({
    required this.monthlyData,
    required this.holidayPlan,
    required this.source,
    this.personName,
  });

  final Map<String, Map<String, dynamic>> monthlyData;
  final Map<String, String> holidayPlan;
  final MonthlyAttendanceLoadSource source;
  final String? personName;
}

class MonthlyAttendanceUpdateResult {
  const MonthlyAttendanceUpdateResult({
    required this.monthlyData,
    required this.updatedCount,
    required this.holidayPlan,
  });

  final Map<String, Map<String, dynamic>> monthlyData;
  final int updatedCount;
  final Map<String, String> holidayPlan;
}

class MonthlyAttendanceBackgroundUpdateResult {
  const MonthlyAttendanceBackgroundUpdateResult({
    this.updateResult,
    this.error,
    this.stackTrace,
  });

  final MonthlyAttendanceUpdateResult? updateResult;
  final Object? error;
  final StackTrace? stackTrace;
}

class MonthlyAttendanceRepository {
  MonthlyAttendanceRepository({
    StorageService? storage,
    MonthlyAttendanceMergeService? mergeService,
    required MonthlyAttendanceLoader loadMonthlyAttendance,
    required MonthlyDailyAttendanceLoader loadDailyAttendance,
  }) : _storage = storage ?? StorageService(),
       _mergeService = mergeService ?? MonthlyAttendanceMergeService(),
       _loadMonthlyAttendance = loadMonthlyAttendance,
       _loadDailyAttendance = loadDailyAttendance;

  final StorageService _storage;
  final MonthlyAttendanceMergeService _mergeService;
  final MonthlyAttendanceLoader _loadMonthlyAttendance;
  final MonthlyDailyAttendanceLoader _loadDailyAttendance;
  final Map<String, Map<String, Map<String, dynamic>>> _memoryCache = {};
  final Map<String, Future<AttendanceData>> _photoLoads = {};

  void clearCache() => _memoryCache.clear();

  /// 只由具体照片按钮调用。上下班共用一次日查询，跨窗口点击复用在途请求。
  Future<AttendanceData> loadDayPhotos({
    required String teamNo,
    required String personNo,
    required String date,
    bool forceRefresh = false,
  }) {
    final key = '$teamNo/$personNo/$date';
    return _photoLoads.putIfAbsent(
      key,
      () =>
          _loadDayPhotos(
            teamNo: teamNo,
            personNo: personNo,
            date: date,
            forceRefresh: forceRefresh,
          ).whenComplete(() {
            _photoLoads.remove(key);
          }),
    );
  }

  Future<AttendanceData> _loadDayPhotos({
    required String teamNo,
    required String personNo,
    required String date,
    required bool forceRefresh,
  }) async {
    final monthKey = _cacheKey(teamNo, DateTime.parse(date));
    var row = _memoryCache[monthKey]?[date];
    if (row == null ||
        !row.containsKey('checkInPhotoUrl') ||
        !row.containsKey('checkOutPhotoUrl')) {
      row = (await _storage.loadMonthlyData(
        teamNo,
        date.substring(0, 7),
      ))?[date];
    }
    if (!forceRefresh &&
        row != null &&
        row.containsKey('checkInPhotoUrl') &&
        row.containsKey('checkOutPhotoUrl')) {
      return AttendanceData(
        checkInPhotoUrl: row['checkInPhotoUrl'] as String?,
        checkOutPhotoUrl: row['checkOutPhotoUrl'] as String?,
      );
    }
    final response = await _loadDailyAttendance(date, personNo);
    if (response?['dailyDetail'] is! Map<String, dynamic>) {
      throw StateError('当天照片尚未确认');
    }
    final attendance = AttendanceParser.parseFromResponse(response);
    final current = _memoryCache[monthKey]?[date];
    current?['checkInPhotoUrl'] = attendance.checkInPhotoUrl;
    current?['checkOutPhotoUrl'] = attendance.checkOutPhotoUrl;
    try {
      await _storage.saveMonthlyDayPhotos(
        teamNo,
        date,
        checkInPhotoUrl: attendance.checkInPhotoUrl,
        checkOutPhotoUrl: attendance.checkOutPhotoUrl,
      );
    } catch (_) {
      // 已取得照片仍可查看，磁盘写入失败不伪装成查询失败。
    }
    return attendance;
  }

  Future<MonthlyAttendanceLoadResult> loadMonth({
    required String teamNo,
    required String personNo,
    required DateTime selectedMonth,
    bool forceRefresh = false,
  }) async {
    final monthStr = _monthStr(selectedMonth);
    final cacheKey = _cacheKey(teamNo, selectedMonth);
    final isCurrentCalculation =
        await _storage.loadMonthlyHoursCalculationVersion(teamNo, monthStr) ==
        StorageService.monthlyHoursCalculationVersion;

    if (!forceRefresh &&
        isCurrentCalculation &&
        _memoryCache.containsKey(cacheKey)) {
      return MonthlyAttendanceLoadResult(
        monthlyData: _copyMonth(_memoryCache[cacheKey]!),
        holidayPlan: await _loadHolidayPlan(selectedMonth),
        source: MonthlyAttendanceLoadSource.memoryCache,
      );
    }

    if (!forceRefresh && isCurrentCalculation) {
      final cachedData = await _storage.loadMonthlyData(teamNo, monthStr);
      if (cachedData != null) {
        SmartDayTypeHelper.applyToMonthlyData(cachedData);
        _memoryCache[cacheKey] = _copyMonth(cachedData);
        return MonthlyAttendanceLoadResult(
          monthlyData: _copyMonth(cachedData),
          holidayPlan: await _loadHolidayPlan(selectedMonth),
          source: MonthlyAttendanceLoadSource.persistentCache,
        );
      }
    }

    return _loadFromApi(
      teamNo: teamNo,
      personNo: personNo,
      selectedMonth: selectedMonth,
    );
  }

  Future<MonthlyAttendanceLoadResult> _loadFromApi({
    required String teamNo,
    required String personNo,
    required DateTime selectedMonth,
  }) async {
    final monthStr = _monthStr(selectedMonth);
    final holidayPlan = await _loadHolidayPlan(selectedMonth);
    final monthlyStats = await _loadMonthlyAttendance(monthStr, personNo);
    if (monthlyStats == null) {
      throw Exception('获取月度数据失败');
    }

    final savedMarks = await _storage.loadCalendarMarks(teamNo);
    final mergeResult = _mergeService.merge(
      selectedMonth: selectedMonth,
      holidayPlan: holidayPlan,
      monthlyStats: monthlyStats,
      savedMarks: savedMarks,
    );

    if (mergeResult.holidayPlanChanged) {
      await _storage.saveHolidayPlan(
        selectedMonth.year,
        mergeResult.holidayPlan,
      );
    }
    if (mergeResult.personName != null) {
      await _storage.saveUserName(mergeResult.personName!);
    }

    final monthData = _copyMonth(mergeResult.monthlyData);
    await _storage.saveMonthlyData(teamNo, monthStr, monthData);
    await _storage.saveMonthlyHoursCalculationVersion(teamNo, monthStr);
    _memoryCache[_cacheKey(teamNo, selectedMonth)] = _copyMonth(monthData);

    return MonthlyAttendanceLoadResult(
      monthlyData: _copyMonth(monthData),
      holidayPlan: Map<String, String>.from(mergeResult.holidayPlan),
      source: MonthlyAttendanceLoadSource.api,
      personName: mergeResult.personName,
    );
  }

  Future<MonthlyAttendanceUpdateResult> forceRefreshMonth({
    required String teamNo,
    required String personNo,
    required DateTime selectedMonth,
  }) async {
    final result = await _loadFromApi(
      teamNo: teamNo,
      personNo: personNo,
      selectedMonth: selectedMonth,
    );
    final updatedCount = result.monthlyData.values
        .where(
          (data) =>
              data[SmartDayTypeHelper.dataSourceStatusKey] ==
              SmartDayTypeHelper.dataSourceStatusApiConfirmed,
        )
        .length;
    return MonthlyAttendanceUpdateResult(
      monthlyData: result.monthlyData,
      updatedCount: updatedCount,
      holidayPlan: result.holidayPlan,
    );
  }

  Future<MonthlyAttendanceUpdateResult> smartQuickUpdate({
    required String teamNo,
    required String personNo,
    required DateTime selectedMonth,
    required Map<String, Map<String, dynamic>> currentData,
    DateTime? now,
  }) async {
    final monthData = _copyMonth(currentData);
    final savedMarks = await _storage.loadCalendarMarks(teamNo);
    final today = now ?? DateTime.now();
    final todayStr = DateFormat('yyyy-MM-dd').format(today);
    var updatedCount = 0;
    final firstDayOfMonth = DateTime(
      selectedMonth.year,
      selectedMonth.month,
      1,
    );

    for (var i = 0; i <= today.difference(firstDayOfMonth).inDays; i++) {
      final targetDate = today.subtract(Duration(days: i));
      if (targetDate.year != selectedMonth.year ||
          targetDate.month != selectedMonth.month) {
        continue;
      }

      final dateStr = DateFormat('yyyy-MM-dd').format(targetDate);
      final localRow = monthData[dateStr];
      if (localRow == null) continue;
      final savedMark = savedMarks[dateStr];
      // 完全锁定的手工日（且非单边待补下班卡）在智能更新中跳过网络请求；
      // 单边锁早卡或仅消标的日期仍同步最新原始打卡，再重放用户纠正/消标层。
      if ((localRow['isManual'] == true ||
              CalendarMarkMerge.isFullyCorrected(localRow)) &&
          !CalendarMarkMerge.needsLiveCheckOutSync(localRow)) {
        continue;
      }

      final localData = AttendanceData.fromLocal(localRow);
      final apiResponse = await _loadDailyAttendance(dateStr, personNo);
      if (apiResponse?['dailyDetail'] is! Map) {
        throw Exception('$dateStr 的考勤尚未确认，请稍后重试');
      }
      final apiData = AttendanceParser.parseFromResponse(apiResponse);
      final currentType = localRow['type'] as String?;
      final typeCorrection = _resolveTypeAfterApi(
        currentType: currentType,
        attendance: apiData,
        dateStr: dateStr,
        isManual: localRow['isManual'] == true,
      );
      final needsTypeCorrection =
          typeCorrection != null && typeCorrection != currentType;

      final localConfirmed =
          SmartDayTypeHelper.parseDataSourceStatus(
            localRow[SmartDayTypeHelper.dataSourceStatusKey],
          ) ==
          DayDataSourceStatus.apiConfirmed;
      final localApiHours =
          (localRow['apiHours'] as num?)?.toDouble() ?? localData.hours;
      final sameAttendance =
          localData.checkIn == apiData.checkIn &&
          localData.checkOut == apiData.checkOut &&
          localApiHours == apiData.hours &&
          (localRow['isLate'] == true) == apiData.isLate &&
          (localRow['isEarlyLeave'] == true) == apiData.isEarlyLeave &&
          localData.hasCrossDayPunch == apiData.hasCrossDayPunch &&
          localData.crossDayPunchTime == apiData.crossDayPunchTime;
      final photosChanged =
          localRow['checkInPhotoUrl'] != apiData.checkInPhotoUrl ||
          localRow['checkOutPhotoUrl'] != apiData.checkOutPhotoUrl;
      localRow['checkInPhotoUrl'] = apiData.checkInPhotoUrl;
      localRow['checkOutPhotoUrl'] = apiData.checkOutPhotoUrl;
      // 历史休息/请假日的明确空打卡也是有效的稳定边界；未知或仅在当天盘中读过的快照不能当作历史终态。
      // 同时若更早日期仍存在未终态缺口（例如周日切页先同步了周日，但周六仍未同步），必须继续回查补齐。
      final canStopAtCurrentRow = DateHelper.isSameDay(targetDate, today)
          ? (localConfirmed && localData.hasValidData)
          : SmartDayTypeHelper.isFinalizedHistoryRow(
              localRow,
              dateStr: dateStr,
              todayStr: todayStr,
            );
      if (canStopAtCurrentRow &&
          sameAttendance &&
          !needsTypeCorrection &&
          !_hasUnfinalizedEarlierDay(
            monthData,
            beforeDateStr: dateStr,
            todayStr: todayStr,
          )) {
        // 只更新照片时仍在同一个稳定边界停止，不能因此向前重查整月。
        if (photosChanged) updatedCount++;
        break;
      }

      localRow['hours'] = apiData.hours;
      localRow['apiHours'] = apiData.hours;
      localRow['checkIn'] = apiData.checkIn;
      localRow['checkOut'] = apiData.checkOut;
      localRow['isLate'] = apiData.isLate;
      localRow['isEarlyLeave'] = apiData.isEarlyLeave;
      localRow['hasCrossDayPunch'] = apiData.hasCrossDayPunch;
      localRow['crossDayPunchTime'] = apiData.crossDayPunchTime;
      SmartDayTypeHelper.applyDateConfirmationStatus(
        localRow,
        dateStr: dateStr,
        todayStr: todayStr,
      );
      if (needsTypeCorrection) {
        localRow['type'] = typeCorrection;
      }
      if (savedMark != null) {
        monthData[dateStr] = CalendarMarkMerge.applyMark(localRow, savedMark);
      }
      updatedCount++;
    }

    await _persistMonth(teamNo, selectedMonth, monthData);
    return MonthlyAttendanceUpdateResult(
      monthlyData: _copyMonth(monthData),
      updatedCount: updatedCount,
      holidayPlan: await _loadHolidayPlan(selectedMonth),
    );
  }

  Future<MonthlyAttendanceBackgroundUpdateResult> smartQuickUpdateSafely({
    required String teamNo,
    required String personNo,
    required DateTime selectedMonth,
    required Map<String, Map<String, dynamic>> currentData,
    DateTime? now,
  }) async {
    try {
      return MonthlyAttendanceBackgroundUpdateResult(
        updateResult: await smartQuickUpdate(
          teamNo: teamNo,
          personNo: personNo,
          selectedMonth: selectedMonth,
          currentData: currentData,
          now: now,
        ),
      );
    } catch (error, stackTrace) {
      return MonthlyAttendanceBackgroundUpdateResult(
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<MonthlyAttendanceUpdateResult> refreshToday({
    required String teamNo,
    required String personNo,
    required DateTime selectedMonth,
    required Map<String, Map<String, dynamic>> currentData,
    DateTime? workDate,
  }) async {
    return refreshDate(
      teamNo: teamNo,
      personNo: personNo,
      selectedMonth: selectedMonth,
      targetDate: workDate ?? DateHelper.getWorkDate(),
      currentData: currentData,
    );
  }

  Future<MonthlyAttendanceUpdateResult> refreshDate({
    required String teamNo,
    required String personNo,
    required DateTime selectedMonth,
    required DateTime targetDate,
    required Map<String, Map<String, dynamic>> currentData,
  }) async {
    if (selectedMonth.year != targetDate.year ||
        selectedMonth.month != targetDate.month) {
      return MonthlyAttendanceUpdateResult(
        monthlyData: _copyMonth(currentData),
        updatedCount: 0,
        holidayPlan: await _loadHolidayPlan(selectedMonth),
      );
    }

    final dateStr = DateHelper.formatDate(targetDate);
    final monthData = _copyMonth(currentData);
    final row = monthData[dateStr];
    if (row == null) {
      return MonthlyAttendanceUpdateResult(
        monthlyData: monthData,
        updatedCount: 0,
        holidayPlan: await _loadHolidayPlan(selectedMonth),
      );
    }
    final savedMarks = await _storage.loadCalendarMarks(teamNo);
    final savedMark = savedMarks[dateStr];
    if ((row['isManual'] == true || CalendarMarkMerge.isFullyCorrected(row)) &&
        !CalendarMarkMerge.needsLiveCheckOutSync(row)) {
      return MonthlyAttendanceUpdateResult(
        monthlyData: monthData,
        updatedCount: 0,
        holidayPlan: await _loadHolidayPlan(selectedMonth),
      );
    }

    final apiResponse = await _loadDailyAttendance(dateStr, personNo);
    if (apiResponse?['dailyDetail'] is! Map<String, dynamic>) {
      return MonthlyAttendanceUpdateResult(
        monthlyData: monthData,
        updatedCount: 0,
        holidayPlan: await _loadHolidayPlan(selectedMonth),
      );
    }
    final attendance = AttendanceParser.parseFromResponse(apiResponse);
    row['isLate'] = attendance.isLate;
    row['isEarlyLeave'] = attendance.isEarlyLeave;
    row['hours'] = attendance.hours;
    row['apiHours'] = attendance.hours;
    row['checkIn'] = attendance.checkIn;
    row['checkOut'] = attendance.checkOut;
    row['checkInPhotoUrl'] = attendance.checkInPhotoUrl;
    row['checkOutPhotoUrl'] = attendance.checkOutPhotoUrl;
    row['hasCrossDayPunch'] = attendance.hasCrossDayPunch;
    row['crossDayPunchTime'] = attendance.crossDayPunchTime;
    SmartDayTypeHelper.applyDateConfirmationStatus(
      row,
      dateStr: dateStr,
      todayStr: DateHelper.formatDate(DateHelper.getWorkDate()),
    );

    final newType = _resolveTypeAfterApi(
      currentType: row['type'] as String?,
      attendance: attendance,
      dateStr: dateStr,
      isManual: row['isManual'] == true,
    );
    if (newType != null) {
      row['type'] = newType;
    }
    if (savedMark != null) {
      monthData[dateStr] = CalendarMarkMerge.applyMark(row, savedMark);
    }

    await _persistMonth(teamNo, selectedMonth, monthData);
    return MonthlyAttendanceUpdateResult(
      monthlyData: monthData,
      updatedCount: 1,
      holidayPlan: await _loadHolidayPlan(selectedMonth),
    );
  }

  /// 将每日页已确认的考勤直接合入月度缓存（0 次网络请求；无变更时不写盘）。
  Future<MonthlyAttendanceUpdateResult> applyConfirmedDailyAttendance({
    required String teamNo,
    required DateTime selectedMonth,
    required DateTime targetDate,
    required Map<String, Map<String, dynamic>> currentData,
    required Map<String, dynamic> attendanceData,
  }) async {
    if (selectedMonth.year != targetDate.year ||
        selectedMonth.month != targetDate.month) {
      return MonthlyAttendanceUpdateResult(
        monthlyData: _copyMonth(currentData),
        updatedCount: 0,
        holidayPlan: await _loadHolidayPlan(selectedMonth),
      );
    }

    final dateStr = DateHelper.formatDate(targetDate);
    final monthData = _copyMonth(currentData);
    final row = monthData[dateStr];
    if (row == null) {
      return MonthlyAttendanceUpdateResult(
        monthlyData: monthData,
        updatedCount: 0,
        holidayPlan: await _loadHolidayPlan(selectedMonth),
      );
    }
    final savedMarks = await _storage.loadCalendarMarks(teamNo);
    final savedMark = savedMarks[dateStr];
    if ((row['isManual'] == true || CalendarMarkMerge.isFullyCorrected(row)) &&
        !CalendarMarkMerge.needsLiveCheckOutSync(row)) {
      return MonthlyAttendanceUpdateResult(
        monthlyData: monthData,
        updatedCount: 0,
        holidayPlan: await _loadHolidayPlan(selectedMonth),
      );
    }

    final checkIn = attendanceData.containsKey('checkInTime')
        ? attendanceData['checkInTime'] as String?
        : row['checkIn'] as String?;
    final checkOut = attendanceData.containsKey('checkOutTime')
        ? attendanceData['checkOutTime'] as String?
        : row['checkOut'] as String?;
    final hours =
        (attendanceData['hours'] as num?)?.toDouble() ??
        (row['hours'] as num?)?.toDouble() ??
        0.0;
    final checkInPhotoUrl = attendanceData.containsKey('checkInPhotoUrl')
        ? attendanceData['checkInPhotoUrl'] as String?
        : row['checkInPhotoUrl'] as String?;
    final checkOutPhotoUrl = attendanceData.containsKey('checkOutPhotoUrl')
        ? attendanceData['checkOutPhotoUrl'] as String?
        : row['checkOutPhotoUrl'] as String?;
    final hasCrossDayPunch = attendanceData.containsKey('hasCrossDayPunch')
        ? attendanceData['hasCrossDayPunch'] == true
        : row['hasCrossDayPunch'] == true;
    final crossDayPunchTime = attendanceData.containsKey('crossDayPunchTime')
        ? attendanceData['crossDayPunchTime'] as String?
        : row['crossDayPunchTime'] as String?;

    final todayStr = DateHelper.formatDate(DateHelper.getWorkDate());
    final expectIntraday = dateStr == todayStr;
    final expectConfirmed = dateStr.compareTo(todayStr) <= 0;
    final unchanged =
        (row['hours'] as num?)?.toDouble() == hours &&
        row['checkIn'] == checkIn &&
        row['checkOut'] == checkOut &&
        row['checkInPhotoUrl'] == checkInPhotoUrl &&
        row['checkOutPhotoUrl'] == checkOutPhotoUrl &&
        (row['hasCrossDayPunch'] == true) == hasCrossDayPunch &&
        row['crossDayPunchTime'] == crossDayPunchTime &&
        row[SmartDayTypeHelper.dataSourceStatusKey] ==
            (expectConfirmed
                ? SmartDayTypeHelper.dataSourceStatusApiConfirmed
                : SmartDayTypeHelper.dataSourceStatusUnknown) &&
        (row[SmartDayTypeHelper.intradayOnlyKey] == true) == expectIntraday;
    if (unchanged) {
      return MonthlyAttendanceUpdateResult(
        monthlyData: monthData,
        updatedCount: 0,
        holidayPlan: await _loadHolidayPlan(selectedMonth),
      );
    }

    row['hours'] = hours;
    row['apiHours'] = hours;
    row['checkIn'] = checkIn;
    row['checkOut'] = checkOut;
    row['checkInPhotoUrl'] = checkInPhotoUrl;
    row['checkOutPhotoUrl'] = checkOutPhotoUrl;
    row['hasCrossDayPunch'] = hasCrossDayPunch;
    row['crossDayPunchTime'] = crossDayPunchTime;
    SmartDayTypeHelper.applyDateConfirmationStatus(
      row,
      dateStr: dateStr,
      todayStr: todayStr,
    );

    final holidayPlan = await _loadHolidayPlan(selectedMonth);
    final isRestDay =
        holidayPlan[dateStr] == AppConstants.typeRestDay ||
        (holidayPlan[dateStr] == null && targetDate.weekday > 5);
    final attendance = AttendanceData(
      checkIn: checkIn,
      checkOut: checkOut,
      hours: hours,
      isRestDay: isRestDay,
      checkInPhotoUrl: checkInPhotoUrl,
      checkOutPhotoUrl: checkOutPhotoUrl,
      hasCrossDayPunch: hasCrossDayPunch,
      crossDayPunchTime: crossDayPunchTime,
    );
    final newType = _resolveTypeAfterApi(
      currentType: row['type'] as String?,
      attendance: attendance,
      dateStr: dateStr,
      isManual: row['isManual'] == true,
    );
    if (newType != null) {
      row['type'] = newType;
    }
    if (savedMark != null) {
      monthData[dateStr] = CalendarMarkMerge.applyMark(row, savedMark);
    }

    await _persistMonth(teamNo, selectedMonth, monthData);
    return MonthlyAttendanceUpdateResult(
      monthlyData: monthData,
      updatedCount: 1,
      holidayPlan: holidayPlan,
    );
  }

  Future<MonthlyAttendanceUpdateResult> refreshFromMarks({
    required String teamNo,
    required DateTime selectedMonth,
    required Map<String, Map<String, dynamic>> currentData,
    required Map<String, String> holidayPlan,
  }) async {
    final savedMarks = await _storage.loadCalendarMarks(teamNo);
    final monthData = _copyMonth(currentData);

    savedMarks.forEach((dateStr, markData) {
      final row = monthData[dateStr];
      if (row != null) {
        monthData[dateStr] = CalendarMarkMerge.applyMark(row, markData);
      }
    });

    monthData.forEach((dateStr, data) {
      if (CalendarMarkMerge.hasPersistentUserMark(data) &&
          !savedMarks.containsKey(dateStr)) {
        final date = DateTime.parse(dateStr);
        final defaultType =
            holidayPlan[dateStr] ??
            (date.weekday <= 5
                ? AppConstants.typeWorkday
                : AppConstants.typeRestDay);
        monthData[dateStr] = CalendarMarkMerge.restoreDefault(
          data,
          defaultType,
        );
      }
    });

    await _persistMonth(teamNo, selectedMonth, monthData);
    return MonthlyAttendanceUpdateResult(
      monthlyData: monthData,
      updatedCount: 0,
      holidayPlan: Map<String, String>.from(holidayPlan),
    );
  }

  /// 保存双模式工时纠正（保留原日期类型，不覆盖海康原始打卡快照）。
  Future<MonthlyAttendanceUpdateResult> saveDurationCorrection({
    required String teamNo,
    required DateTime selectedMonth,
    required Map<String, Map<String, dynamic>> currentData,
    required String dateStr,
    String? checkIn,
    String? checkOut,
    double? directHours,
  }) async {
    final monthData = _copyMonth(currentData);
    final marks = await _storage.loadCalendarMarks(teamNo);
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

    await _storage.saveSingleCalendarMark(teamNo, dateStr, markData);
    final row = monthData[dateStr];
    if (row != null) {
      monthData[dateStr] = CalendarMarkMerge.applyMark(row, markData);
    }

    await _persistMonth(teamNo, selectedMonth, monthData);
    return MonthlyAttendanceUpdateResult(
      monthlyData: _copyMonth(monthData),
      updatedCount: 0,
      holidayPlan: await _loadHolidayPlan(selectedMonth),
    );
  }

  /// 「确认如实记录」消标，保留原打卡与类型，同步不变时不重置。
  Future<MonthlyAttendanceUpdateResult> dismissAnomaly({
    required String teamNo,
    required DateTime selectedMonth,
    required Map<String, Map<String, dynamic>> currentData,
    required String dateStr,
    required String punchSignature,
  }) async {
    final monthData = _copyMonth(currentData);
    final marks = await _storage.loadCalendarMarks(teamNo);
    final markData = CalendarMarkMerge.buildDismissAnomalyMark(
      existingMark: marks[dateStr],
      punchSignature: punchSignature,
    );

    await _storage.saveSingleCalendarMark(teamNo, dateStr, markData);
    final row = monthData[dateStr];
    if (row != null) {
      monthData[dateStr] = CalendarMarkMerge.applyMark(row, markData);
    }

    await _persistMonth(teamNo, selectedMonth, monthData);
    return MonthlyAttendanceUpdateResult(
      monthlyData: _copyMonth(monthData),
      updatedCount: 0,
      holidayPlan: await _loadHolidayPlan(selectedMonth),
    );
  }

  /// 仅清除手工工时纠正与消标，恢复按原始海康打卡计算（如无手工类型则一并清理）。
  Future<MonthlyAttendanceUpdateResult> clearDurationCorrection({
    required String teamNo,
    required DateTime selectedMonth,
    required Map<String, Map<String, dynamic>> currentData,
    required Map<String, String> holidayPlan,
    required String dateStr,
  }) async {
    final monthData = _copyMonth(currentData);
    final marks = await _storage.loadCalendarMarks(teamNo);
    final stripped = CalendarMarkMerge.stripCorrectionFields(marks[dateStr]);
    if (stripped == null) {
      marks.remove(dateStr);
    } else {
      marks[dateStr] = stripped;
    }
    await _storage.saveCalendarMarks(teamNo, marks);

    final row = monthData[dateStr];
    if (row != null) {
      final date = DateTime.parse(dateStr);
      final defaultType =
          holidayPlan[dateStr] ??
          (date.weekday <= 5
              ? AppConstants.typeWorkday
              : AppConstants.typeRestDay);
      final restored = CalendarMarkMerge.restoreDefault(row, defaultType);
      monthData[dateStr] = stripped == null
          ? restored
          : CalendarMarkMerge.applyMark(restored, stripped);
    }

    await _persistMonth(teamNo, selectedMonth, monthData);
    return MonthlyAttendanceUpdateResult(
      monthlyData: _copyMonth(monthData),
      updatedCount: 0,
      holidayPlan: Map<String, String>.from(holidayPlan),
    );
  }

  Future<MonthlyAttendanceUpdateResult> saveDaySettings({
    required String teamNo,
    required DateTime selectedMonth,
    required Map<String, Map<String, dynamic>> currentData,
    required String dateStr,
    required String type,
    required bool isOvertime,
    required bool isCustomHours,
    required String customCheckIn,
    required String customCheckOut,
  }) async {
    final monthData = _copyMonth(currentData);
    final markData = <String, dynamic>{
      'type': type,
      'isManual': true,
      'isOvertime': isOvertime,
      'isCustomHours': isCustomHours,
      if (type == AppConstants.typeCustom ||
          (type == AppConstants.typeBusinessTrip && isCustomHours)) ...{
        'customCheckIn': customCheckIn,
        'customCheckOut': customCheckOut,
      },
    };

    await _storage.saveSingleCalendarMark(teamNo, dateStr, markData);
    final row = monthData[dateStr];
    if (row != null) {
      monthData[dateStr] = CalendarMarkMerge.applyMark(row, markData);
    }

    await _persistMonth(teamNo, selectedMonth, monthData);
    return MonthlyAttendanceUpdateResult(
      monthlyData: _copyMonth(monthData),
      updatedCount: 0,
      holidayPlan: await _loadHolidayPlan(selectedMonth),
    );
  }

  Future<MonthlyAttendanceUpdateResult> restoreDefaultType({
    required String teamNo,
    required DateTime selectedMonth,
    required Map<String, Map<String, dynamic>> currentData,
    required Map<String, String> holidayPlan,
    required String dateStr,
  }) async {
    final monthData = _copyMonth(currentData);
    final marks = await _storage.loadCalendarMarks(teamNo);
    marks.remove(dateStr);
    await _storage.saveCalendarMarks(teamNo, marks);

    final row = monthData[dateStr];
    if (row != null) {
      final date = DateTime.parse(dateStr);
      final defaultType =
          holidayPlan[dateStr] ??
          (date.weekday <= 5
              ? AppConstants.typeWorkday
              : AppConstants.typeRestDay);
      monthData[dateStr] = CalendarMarkMerge.restoreDefault(row, defaultType);
    }

    await _persistMonth(teamNo, selectedMonth, monthData);
    return MonthlyAttendanceUpdateResult(
      monthlyData: _copyMonth(monthData),
      updatedCount: 0,
      holidayPlan: Map<String, String>.from(holidayPlan),
    );
  }

  Future<void> _persistMonth(
    String teamNo,
    DateTime selectedMonth,
    Map<String, Map<String, dynamic>> monthData,
  ) async {
    final copy = _copyMonth(monthData);
    _memoryCache[_cacheKey(teamNo, selectedMonth)] = copy;
    await _storage.saveMonthlyData(teamNo, _monthStr(selectedMonth), copy);
  }

  Future<Map<String, String>> _loadHolidayPlan(DateTime selectedMonth) async {
    final yearPlan = await _storage.getHolidayPlan(selectedMonth.year);
    if (yearPlan.isNotEmpty) {
      return Map<String, String>.from(yearPlan);
    }
    return _storage.generateDefaultPlan(
      selectedMonth.year,
      selectedMonth.month,
    );
  }

  String _monthStr(DateTime selectedMonth) {
    return DateFormat('yyyy-MM').format(selectedMonth);
  }

  String _cacheKey(String teamNo, DateTime selectedMonth) {
    return '${teamNo}_${_monthStr(selectedMonth)}';
  }

  Map<String, Map<String, dynamic>> _copyMonth(
    Map<String, Map<String, dynamic>> data,
  ) {
    return data.map(
      (date, row) => MapEntry(date, Map<String, dynamic>.from(row)),
    );
  }

  bool _hasUnfinalizedEarlierDay(
    Map<String, Map<String, dynamic>> monthData, {
    required String beforeDateStr,
    required String todayStr,
  }) {
    for (final entry in monthData.entries) {
      if (entry.key.compareTo(beforeDateStr) >= 0) continue;
      if (!SmartDayTypeHelper.isFinalizedHistoryRow(
        entry.value,
        dateStr: entry.key,
        todayStr: todayStr,
      )) {
        return true;
      }
    }
    return false;
  }

  String? _resolveTypeAfterApi({
    required String? currentType,
    required AttendanceData attendance,
    required String dateStr,
    required bool isManual,
  }) {
    final inferred = SmartDayTypeHelper.inferDayType(
      currentType: currentType,
      hours: attendance.hours,
      dateStr: dateStr,
      isManual: isManual,
      hasCheckIn: attendance.hasCheckIn,
      hasCheckOut: attendance.hasCheckOut,
      dataSourceStatus: DayDataSourceStatus.apiConfirmed,
    );
    if (inferred != null && inferred != currentType) {
      return inferred;
    }

    // 自动请假是基于“当时 API 确认无打卡”的临时结论。
    // 后续 API 一旦确认有工时或打卡，就必须恢复到 API 事实对应的日期类型。
    if (!isManual &&
        currentType == AppConstants.typeLeave &&
        (attendance.hours > 0 || attendance.hasValidData)) {
      return attendance.isRestDay
          ? AppConstants.typeOvertime
          : AppConstants.typeWorkday;
    }

    return null;
  }
}
