import '../core/constants/constants.dart';
import 'decimal_hours.dart';
import 'smart_day_type_helper.dart';
import 'work_time_calculator.dart';

/// 考勤日数据与用户手工标记/工时纠正的统一合并层（唯一事实源）。
///
/// 职责：
/// 1. 兼容旧版「自定义 / 出差 / 请假 / 非工作日」手工类型标记；
/// 2. 支持保留原日期类型的双模式工时纠正（按上下班时间 / 直接输入工时小时数）；
/// 3. 支持今天单边锁定上班时间、下班自动衔接最新海康真实打卡；
/// 4. 支持「确认如实记录」异常消标与一键恢复原始打卡。
class CalendarMarkMerge {
  CalendarMarkMerge._();

  static const String correctionModeKey = 'correctionMode';
  static const String correctionModeTime = 'time';
  static const String correctionModeHours = 'hours';
  static const String correctedCheckInKey = 'correctedCheckIn';
  static const String correctedCheckOutKey = 'correctedCheckOut';
  static const String correctedHoursKey = 'correctedHours';
  static const String effectiveCheckInKey = 'effectiveCheckIn';
  static const String effectiveCheckOutKey = 'effectiveCheckOut';
  static const String anomalyDismissedKey = 'anomalyDismissed';
  static const String dismissedPunchSignatureKey = 'dismissedPunchSignature';

  /// 构造「修正上下班时间」标记，保留原有手工日期类型（未手动改类型时保持原生类型）。
  static Map<String, dynamic> buildTimeCorrectionMark({
    Map<String, dynamic>? existingMark,
    String? checkIn,
    String? checkOut,
  }) {
    final normalizedIn = normalizePunch(checkIn);
    final normalizedOut = normalizePunch(checkOut);
    if (normalizedIn == null && normalizedOut == null) {
      throw ArgumentError('上班与下班时间不能同时为空');
    }

    final result = _baseMarkPreservingManualType(existingMark);
    result[correctionModeKey] = correctionModeTime;
    if (normalizedIn != null) {
      result[correctedCheckInKey] = normalizedIn;
    } else {
      result.remove(correctedCheckInKey);
    }
    if (normalizedOut != null) {
      result[correctedCheckOutKey] = normalizedOut;
    } else {
      result.remove(correctedCheckOutKey);
    }
    result.remove(correctedHoursKey);
    result.remove(anomalyDismissedKey);
    result.remove(dismissedPunchSignatureKey);
    return result;
  }

  /// 构造「直接输入工时小时数」标记，严格截断两位小数不四舍五入。
  static Map<String, dynamic> buildHoursCorrectionMark({
    Map<String, dynamic>? existingMark,
    required double hours,
  }) {
    final cents = DecimalHours.tryHundredths(hours);
    if (cents == null || cents <= 0 || cents > 2400) {
      throw ArgumentError.value(hours, 'hours', '纠正工时必须在 (0, 24] 范围内');
    }

    final result = _baseMarkPreservingManualType(existingMark);
    result[correctionModeKey] = correctionModeHours;
    result[correctedHoursKey] = cents / 100;
    result.remove(correctedCheckInKey);
    result.remove(correctedCheckOutKey);
    result.remove(anomalyDismissedKey);
    result.remove(dismissedPunchSignatureKey);
    return result;
  }

  /// 构造「确认如实记录」消标标记，不修改原日期类型与工时。
  static Map<String, dynamic> buildDismissAnomalyMark({
    Map<String, dynamic>? existingMark,
    required String punchSignature,
  }) {
    final result = _baseMarkPreservingManualType(existingMark);
    result[anomalyDismissedKey] = true;
    result[dismissedPunchSignatureKey] = punchSignature;
    return result;
  }

  /// 仅清除工时纠正与异常消标；若该日无其他手工类型覆盖则返回 null 以便从存储删除。
  static Map<String, dynamic>? stripCorrectionFields(
    Map<String, dynamic>? existingMark,
  ) {
    if (existingMark == null) return null;
    final hasManualType = existingMark['isManual'] == true;
    if (!hasManualType) return null;

    final copy = Map<String, dynamic>.from(existingMark);
    _removeCorrectionAndDismissalKeys(copy);
    return copy;
  }

  /// 是否包含任意形式的用户工时纠正（新双模式或旧版自定义工时）。
  static bool hasManualCorrection(Map<String, dynamic>? row) {
    if (row == null) return false;
    final mode = _normalizeCorrectionMode(row[correctionModeKey]);
    if (_hasValidCorrectionFields(row, mode)) return true;

    final isManual = row['isManual'] == true;
    final type = row['type'] as String?;
    return isManual &&
        (type == AppConstants.typeCustom ||
            (type == AppConstants.typeBusinessTrip &&
                row['isCustomHours'] == true));
  }

  /// 该日工时是否已被用户完整锁定（无需再依赖后续下班卡即可得出最终有效工时）。
  static bool isFullyCorrected(Map<String, dynamic>? row) {
    if (row == null) return false;
    final mode = _normalizeCorrectionMode(row[correctionModeKey]);
    if (mode == correctionModeHours) {
      return _parsePositiveHours(row[correctedHoursKey]) != null;
    }
    if (mode == correctionModeTime) {
      final hasIn = normalizePunch(row[correctedCheckInKey]) != null;
      final hasOut = normalizePunch(row[correctedCheckOutKey]) != null;
      if (hasIn && hasOut) return true;
      // 单边锁定时，若另一侧原始打卡已存在，则当前上下班已齐全；
      // 若另一侧仍为空（如今天白天仅锁早卡等待今晚下班卡），则不算完整锁定。
      final effIn = effectiveCheckIn(row);
      final effOut = effectiveCheckOut(row);
      return effIn != null && effOut != null && hasIn;
    }

    if (row['isManual'] == true) {
      return true;
    }
    return false;
  }

  /// 是否处于「仅锁定上班时间、下班等待跟随最新真实打卡」的单边纠正态。
  static bool needsLiveCheckOutSync(Map<String, dynamic>? row) {
    if (row == null) return false;
    final mode = _normalizeCorrectionMode(row[correctionModeKey]);
    return mode == correctionModeTime &&
        normalizePunch(row[correctedCheckInKey]) != null &&
        normalizePunch(row[correctedCheckOutKey]) == null;
  }

  /// 是否存在任意需要跨越同步保留的用户标记（手工类型、工时纠正或异常消标）。
  static bool hasPersistentUserMark(Map<String, dynamic>? row) {
    if (row == null) return false;
    return row['isManual'] == true ||
        hasManualCorrection(row) ||
        row[anomalyDismissedKey] == true;
  }

  /// 获取生效上班时间（纠正值优先，回退原始打卡）。
  static String? effectiveCheckIn(
    Map<String, dynamic>? row, {
    Map<String, dynamic>? attendanceData,
  }) {
    final mode = _normalizeCorrectionMode(row?[correctionModeKey]);
    if (mode == correctionModeTime) {
      final corrected = normalizePunch(row?[correctedCheckInKey]);
      if (corrected != null) return corrected;
    }
    final type = row?['type'] as String?;
    if (row?['isManual'] == true &&
        (type == AppConstants.typeCustom ||
            (type == AppConstants.typeBusinessTrip &&
                row?['isCustomHours'] == true))) {
      final customIn = normalizePunch(row?['customCheckIn']);
      if (customIn != null) return customIn;
    }
    return normalizePunch(attendanceData?['checkInTime']) ??
        normalizePunch(row?['checkIn']);
  }

  /// 获取生效下班时间（纠正值优先，回退原始打卡）。
  static String? effectiveCheckOut(
    Map<String, dynamic>? row, {
    Map<String, dynamic>? attendanceData,
  }) {
    final mode = _normalizeCorrectionMode(row?[correctionModeKey]);
    if (mode == correctionModeTime) {
      final corrected = normalizePunch(row?[correctedCheckOutKey]);
      if (corrected != null) return corrected;
    }
    final type = row?['type'] as String?;
    if (row?['isManual'] == true &&
        (type == AppConstants.typeCustom ||
            (type == AppConstants.typeBusinessTrip &&
                row?['isCustomHours'] == true))) {
      final customOut = normalizePunch(row?['customCheckOut']);
      if (customOut != null) return customOut;
    }
    return normalizePunch(attendanceData?['checkOutTime']) ??
        normalizePunch(row?['checkOut']);
  }

  /// 统一计算某日最终生效工时（所有页面与仓储共享同一口径）。
  static double effectiveHours(
    Map<String, dynamic>? row, {
    Map<String, dynamic>? attendanceData,
  }) {
    final mode = _normalizeCorrectionMode(row?[correctionModeKey]);
    if (mode == correctionModeHours) {
      final corrected = _parsePositiveHours(row?[correctedHoursKey]);
      if (corrected != null) return corrected;
    }
    if (mode == correctionModeTime) {
      final effIn = effectiveCheckIn(row, attendanceData: attendanceData);
      final effOut = effectiveCheckOut(row, attendanceData: attendanceData);
      if (effIn != null && effOut != null) {
        return WorkTimeCalculator.calculateWorkHoursStr(effIn, effOut);
      }
      return 0.0;
    }

    final type = row?['type'] as String? ?? AppConstants.typeWorkday;
    if (type == AppConstants.typeLeave) {
      return 0.0;
    }
    if ((type == AppConstants.typeCustom ||
            (type == AppConstants.typeBusinessTrip &&
                row?['isCustomHours'] == true)) &&
        row != null) {
      final hours = (row['hours'] as num?)?.toDouble();
      if (hours != null && hours.isFinite && hours >= 0) return hours;
      final customIn = normalizePunch(row['customCheckIn']);
      final customOut = normalizePunch(row['customCheckOut']);
      if (customIn != null && customOut != null) {
        return WorkTimeCalculator.calculateWorkHoursStr(customIn, customOut);
      }
      return 0.0;
    }
    if (type == AppConstants.typeBusinessTrip) {
      return AppConstants.businessTripHours;
    }
    if (row?['isManual'] == true && row?['hours'] is num) {
      return (row!['hours'] as num).toDouble();
    }

    if (attendanceData != null) {
      final checkIn = normalizePunch(attendanceData['checkInTime']);
      final checkOut = normalizePunch(attendanceData['checkOutTime']);
      if (checkIn != null && checkOut != null) {
        return WorkTimeCalculator.calculateWorkHoursStr(checkIn, checkOut);
      }
      final liveHours = (attendanceData['hours'] as num?)?.toDouble();
      if (liveHours != null && liveHours.isFinite && liveHours >= 0) {
        return liveHours;
      }
    }

    return (row?['hours'] as num?)?.toDouble() ?? 0.0;
  }

  /// 标准化打卡时刻字符串，非法或占位符返回 null。
  static String? normalizePunch(Object? value) {
    if (value is! String) return null;
    final trimmed = value.trim();
    if (trimmed.isEmpty || trimmed == '-' || trimmed == '--:--') return null;
    return WorkTimeCalculator.parseTimeToMinutes(trimmed) == null
        ? null
        : trimmed;
  }

  static Map<String, dynamic> applyMark(
    Map<String, dynamic> dayData,
    Map<String, dynamic> markData,
  ) {
    final result = Map<String, dynamic>.from(dayData);
    final mode = _normalizeCorrectionMode(markData[correctionModeKey]);
    final hasCorrection = _hasValidCorrectionFields(markData, mode);
    final hasDismissal = markData[anomalyDismissedKey] == true;
    final isManual = markData.containsKey('isManual')
        ? markData['isManual'] == true
        : (!hasCorrection && !hasDismissal);

    final rawType = result['type'] as String?;
    final markType = markData['type'] as String?;

    // 纯旧版自动标记：保留原有保护语义，不让旧算法缓存覆盖已确认的新 API 事实。
    if (!isManual && !hasCorrection && !hasDismissal) {
      if (SmartDayTypeHelper.parseDataSourceStatus(
            result[SmartDayTypeHelper.dataSourceStatusKey],
          ) ==
          DayDataSourceStatus.apiConfirmed) {
        result['isManual'] = false;
        return result;
      }

      if (markType == AppConstants.typeLeave && _hasWorkEvidence(result)) {
        result['isManual'] = false;
        return result;
      }
    }

    if (isManual || (!hasCorrection && !hasDismissal)) {
      final type = markType ?? rawType;
      result['type'] = type;
      result['isManual'] = isManual;

      if (markData.containsKey('isOvertime')) {
        result['isOvertime'] = markData['isOvertime'];
      }
      if (markData.containsKey('targets')) {
        result['targets'] = markData['targets'];
      }

      if (type == AppConstants.typeCustom) {
        _applyCustomHours(result, markData);
      } else if (type == AppConstants.typeBusinessTrip) {
        _applyBusinessTripHours(result, markData);
      } else if (type == AppConstants.typeLeave) {
        result['hours'] = 0.0;
      } else if (markData.containsKey('hours')) {
        result['hours'] = (markData['hours'] as num?)?.toDouble() ?? 0.0;
      }
    } else {
      // 保留原生日期类型（如工作日 / 加班日），不强行改为自定义。
      result['isManual'] = false;
      if (rawType == null && markType != null) {
        result['type'] = markType;
      }
      // 若原缓存曾被自动误判为请假但用户已纠正工时，恢复为工作日参与统计。
      if (hasCorrection && result['type'] == AppConstants.typeLeave) {
        result['type'] = AppConstants.typeWorkday;
      }
    }

    // 叠加新双模式工时纠正层（始终保留底层 checkIn / checkOut / apiHours 不被覆盖）。
    if (hasCorrection) {
      if (mode == correctionModeHours) {
        final corrected = _parsePositiveHours(markData[correctedHoursKey])!;
        result[correctionModeKey] = correctionModeHours;
        result[correctedHoursKey] = corrected;
        result.remove(correctedCheckInKey);
        result.remove(correctedCheckOutKey);
        result.remove(effectiveCheckInKey);
        result.remove(effectiveCheckOutKey);
        result['hours'] = corrected;
      } else if (mode == correctionModeTime) {
        final cIn = normalizePunch(markData[correctedCheckInKey]);
        final cOut = normalizePunch(markData[correctedCheckOutKey]);
        final rawIn = normalizePunch(result['checkIn']);
        final rawOut = normalizePunch(result['checkOut']);
        final effIn = cIn ?? rawIn;
        final effOut = cOut ?? rawOut;

        result[correctionModeKey] = correctionModeTime;
        if (cIn != null) {
          result[correctedCheckInKey] = cIn;
        } else {
          result.remove(correctedCheckInKey);
        }
        if (cOut != null) {
          result[correctedCheckOutKey] = cOut;
        } else {
          result.remove(correctedCheckOutKey);
        }
        if (effIn != null) {
          result[effectiveCheckInKey] = effIn;
        } else {
          result.remove(effectiveCheckInKey);
        }
        if (effOut != null) {
          result[effectiveCheckOutKey] = effOut;
        } else {
          result.remove(effectiveCheckOutKey);
        }
        result.remove(correctedHoursKey);
        result['hours'] = (effIn != null && effOut != null)
            ? WorkTimeCalculator.calculateWorkHoursStr(effIn, effOut)
            : 0.0;
      }
      result.remove(anomalyDismissedKey);
      result.remove(dismissedPunchSignatureKey);
    } else {
      result.remove(correctionModeKey);
      result.remove(correctedCheckInKey);
      result.remove(correctedCheckOutKey);
      result.remove(correctedHoursKey);
      result.remove(effectiveCheckInKey);
      result.remove(effectiveCheckOutKey);
      if (hasDismissal) {
        result[anomalyDismissedKey] = true;
        final sig = markData[dismissedPunchSignatureKey];
        if (sig is String && sig.isNotEmpty) {
          result[dismissedPunchSignatureKey] = sig;
        } else {
          result.remove(dismissedPunchSignatureKey);
        }
      } else {
        result.remove(anomalyDismissedKey);
        result.remove(dismissedPunchSignatureKey);
      }
    }

    return result;
  }

  static Map<String, dynamic> restoreDefault(
    Map<String, dynamic> currentData,
    String defaultType, {
    Map<String, dynamic>? attendanceData,
  }) {
    final result = Map<String, dynamic>.from(currentData);
    result['type'] = defaultType;
    result['isManual'] = false;

    final liveHours = (attendanceData?['hours'] as num?)?.toDouble();
    final apiHours = (result['apiHours'] as num?)?.toDouble();
    final checkIn = attendanceData?['checkInTime'] ?? result['checkIn'];
    final checkOut = attendanceData?['checkOutTime'] ?? result['checkOut'];
    if (checkIn != null) result['checkIn'] = checkIn;
    if (checkOut != null) result['checkOut'] = checkOut;

    if (liveHours != null) {
      result['hours'] = liveHours;
    } else if (apiHours != null) {
      result['hours'] = apiHours;
    } else {
      final rawIn = normalizePunch(result['checkIn']);
      final rawOut = normalizePunch(result['checkOut']);
      result['hours'] = (rawIn != null && rawOut != null)
          ? WorkTimeCalculator.calculateWorkHoursStr(rawIn, rawOut)
          : 0.0;
    }

    result.remove('isOvertime');
    result.remove('isCustomHours');
    result.remove('customCheckIn');
    result.remove('customCheckOut');
    _removeCorrectionAndDismissalKeys(result);

    return result;
  }

  static Map<String, dynamic> _baseMarkPreservingManualType(
    Map<String, dynamic>? existingMark,
  ) {
    if (existingMark != null && existingMark['isManual'] == true) {
      return Map<String, dynamic>.from(existingMark);
    }
    return <String, dynamic>{'isManual': false};
  }

  static void _removeCorrectionAndDismissalKeys(Map<String, dynamic> map) {
    map.remove(correctionModeKey);
    map.remove(correctedCheckInKey);
    map.remove(correctedCheckOutKey);
    map.remove(correctedHoursKey);
    map.remove(effectiveCheckInKey);
    map.remove(effectiveCheckOutKey);
    map.remove(anomalyDismissedKey);
    map.remove(dismissedPunchSignatureKey);
  }

  static String? _normalizeCorrectionMode(Object? raw) {
    if (raw == correctionModeTime) return correctionModeTime;
    if (raw == correctionModeHours) return correctionModeHours;
    return null;
  }

  static bool _hasValidCorrectionFields(
    Map<String, dynamic> data,
    String? mode,
  ) {
    if (mode == correctionModeHours) {
      return _parsePositiveHours(data[correctedHoursKey]) != null;
    }
    if (mode == correctionModeTime) {
      return normalizePunch(data[correctedCheckInKey]) != null ||
          normalizePunch(data[correctedCheckOutKey]) != null;
    }
    return false;
  }

  static double? _parsePositiveHours(Object? raw) {
    if (raw is! num || !raw.isFinite || raw <= 0 || raw > 24) return null;
    final cents = DecimalHours.tryHundredths(raw);
    if (cents == null || cents <= 0 || cents > 2400) return null;
    return cents / 100;
  }

  static void _applyCustomHours(
    Map<String, dynamic> result,
    Map<String, dynamic> markData,
  ) {
    final checkIn = markData['customCheckIn'] as String? ?? '09:00';
    final checkOut = markData['customCheckOut'] as String? ?? '18:00';
    result['customCheckIn'] = checkIn;
    result['customCheckOut'] = checkOut;
    result['hours'] = WorkTimeCalculator.calculateWorkHoursStr(
      checkIn,
      checkOut,
    );
  }

  static void _applyBusinessTripHours(
    Map<String, dynamic> result,
    Map<String, dynamic> markData,
  ) {
    final isCustomHours = markData['isCustomHours'] == true;
    result['isCustomHours'] = isCustomHours;

    if (isCustomHours) {
      _applyCustomHours(result, markData);
    } else {
      result['hours'] = AppConstants.businessTripHours;
    }
  }

  static bool _hasWorkEvidence(Map<String, dynamic> dayData) {
    final hours = (dayData['apiHours'] as num?) ?? (dayData['hours'] as num?);
    if (hours != null && hours > 0) return true;

    final checkIn = dayData['checkIn'] as String?;
    final checkOut = dayData['checkOut'] as String?;
    return _hasPunch(checkIn) || _hasPunch(checkOut);
  }

  static bool _hasPunch(String? value) {
    return value != null && value.isNotEmpty && value != '-';
  }
}
