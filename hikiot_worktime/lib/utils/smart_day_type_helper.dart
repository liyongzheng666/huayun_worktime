import '../core/constants/constants.dart';
import 'calendar_mark_merge.dart';
import 'date_helper.dart';

enum DayDataSourceStatus { unknown, apiConfirmed }

/// 智能日期类型工具类
///
/// 职责单一：处理日期类型的智能识别逻辑
/// - 工作日无工时 → 请假
/// - 非工作日有工时 → 加班日
class SmartDayTypeHelper {
  SmartDayTypeHelper._();

  static const String dataSourceStatusKey = 'dataSourceStatus';
  static const String dataSourceStatusUnknown = 'unknown';
  static const String dataSourceStatusApiConfirmed = 'apiConfirmed';

  /// 当天盘中同步的快照仅对当天有效；跨天成为历史日后需复核一次以覆盖晚间下班打卡或休息日加班。
  static const String intradayOnlyKey = 'intradayOnly';

  static DayDataSourceStatus parseDataSourceStatus(Object? value) {
    if (value is DayDataSourceStatus) return value;
    if (value == dataSourceStatusApiConfirmed) {
      return DayDataSourceStatus.apiConfirmed;
    }
    return DayDataSourceStatus.unknown;
  }

  /// 按目标日期与当前工作日的先后关系写入数据确认状态：
  /// - 未来日期（dateStr > todayStr）：尚未到来，保持 unknown，防止提前锁死周末/未来日为空打卡；
  /// - 当天（dateStr == todayStr）：标记 apiConfirmed 并附带 intradayOnly，跨天后需做一次终态复核；
  /// - 历史日期（dateStr < todayStr）：自然日已结束，标记为最终稳定的 apiConfirmed。
  static void applyDateConfirmationStatus(
    Map<String, dynamic> target, {
    required String dateStr,
    required String todayStr,
  }) {
    if (dateStr.compareTo(todayStr) > 0) {
      target[dataSourceStatusKey] = dataSourceStatusUnknown;
      target.remove(intradayOnlyKey);
      return;
    }
    target[dataSourceStatusKey] = dataSourceStatusApiConfirmed;
    if (dateStr == todayStr) {
      target[intradayOnlyKey] = true;
    } else {
      target.remove(intradayOnlyKey);
    }
  }

  /// 判断某历史日期缓存是否已是“自然日结束后由 API 最终确认”或“用户手工标记”的稳定终态。
  static bool isFinalizedHistoryRow(
    Map<String, dynamic> row, {
    required String dateStr,
    required String todayStr,
  }) {
    if (dateStr.compareTo(todayStr) >= 0) return false;
    if (row['isManual'] == true || CalendarMarkMerge.isFullyCorrected(row)) {
      return true;
    }
    return parseDataSourceStatus(row[dataSourceStatusKey]) ==
            DayDataSourceStatus.apiConfirmed &&
        row[intradayOnlyKey] != true;
  }

  static String serializeDataSourceStatus(DayDataSourceStatus status) {
    return switch (status) {
      DayDataSourceStatus.apiConfirmed => dataSourceStatusApiConfirmed,
      DayDataSourceStatus.unknown => dataSourceStatusUnknown,
    };
  }

  /// 判断类型是否为休息日类型（休息、非工作日、节假日）
  static bool isRestDayType(String? type) {
    return type == '休息' || type == AppConstants.typeRestDay || type == '节假日';
  }

  /// 判断类型是否为工作日类型
  static bool isWorkdayType(String? type) {
    return type == AppConstants.typeWorkday;
  }

  /// 智能推断日期类型
  ///
  /// [currentType] 当前类型
  /// [hours] 当日工时
  /// [dateStr] 日期字符串 (yyyy-MM-dd)
  /// [isManual] 是否手动标记
  /// [hasCheckIn] 是否有任意打卡记录（上班或下班任一有效打卡均视为有打卡）
  /// [hasCheckOut] 是否有下班打卡记录（与 [hasCheckIn] 任一为 true 均阻止误判请假）
  /// [dataSourceStatus] 是否已由 API 成功确认该日数据
  ///
  /// 返回推断后的类型，如果不需要修改则返回 null
  static String? inferDayType({
    required String? currentType,
    required num hours,
    required String dateStr,
    bool isManual = false,
    bool hasCheckIn = false,
    bool hasCheckOut = false,
    DayDataSourceStatus dataSourceStatus = DayDataSourceStatus.unknown,
    DateTime? currentWorkDate,
  }) {
    // 手动标记不做修改
    if (isManual) return null;

    final hasAnyPunch = hasCheckIn || hasCheckOut;
    final today = DateHelper.formatDate(
      currentWorkDate ?? DateHelper.getWorkDate(),
    );

    // 非工作日有工时 OR 有打卡记录 → 加班日
    // 即使只打了一次卡(工时为0),只要是休息日且去打卡了,也应视为加班
    if ((hours > 0 || hasAnyPunch) && isRestDayType(currentType)) {
      return AppConstants.typeOvertime;
    }

    // 工作日无工时且完全无任何打卡记录（既无早卡也无晚卡）且是过去日期 → 请假
    // 只有早卡或只有晚卡均属于异常缺卡，不能误判成请假。
    if (dataSourceStatus == DayDataSourceStatus.apiConfirmed &&
        hours == 0 &&
        !hasAnyPunch &&
        isWorkdayType(currentType) &&
        dateStr.compareTo(today) < 0) {
      return AppConstants.typeLeave;
    }

    return null;
  }

  /// 批量应用智能日期类型
  ///
  /// 遍历月度数据，对所有非手动标记的日期应用智能类型逻辑
  /// 直接修改传入的 Map
  static void applyToMonthlyData(
    Map<String, Map<String, dynamic>> monthlyData,
  ) {
    monthlyData.forEach((dateStr, data) {
      final isManual = data['isManual'] == true;
      final hours = (data['hours'] ?? 0.0) as num;
      final currentType = data['type'] as String?;
      final checkIn = data['checkIn'] as String?;
      final checkOut = data['checkOut'] as String?;
      final hasCheckIn =
          checkIn != null && checkIn.isNotEmpty && checkIn != '-';
      final hasCheckOut =
          checkOut != null && checkOut.isNotEmpty && checkOut != '-';
      final dataSourceStatus = parseDataSourceStatus(data[dataSourceStatusKey]);

      final newType = inferDayType(
        currentType: currentType,
        hours: hours,
        dateStr: dateStr,
        isManual: isManual,
        hasCheckIn: hasCheckIn,
        hasCheckOut: hasCheckOut,
        dataSourceStatus: dataSourceStatus,
      );

      if (newType != null) {
        data['type'] = newType;
      }
    });
  }
}
