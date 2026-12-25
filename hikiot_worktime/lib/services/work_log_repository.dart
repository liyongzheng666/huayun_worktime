import '../models/attendance_anomaly.dart';
import '../utils/attendance_anomaly_detector.dart';
import '../utils/calendar_mark_merge.dart';
import '../utils/date_helper.dart';
import '../utils/smart_day_type_helper.dart';
import '../utils/work_log_csv_parser.dart';
import 'attendance_baseline_service.dart';
import 'daily_attendance_repository.dart';
import 'storage_service.dart';

/// 当日实际工时来源，抽成回调便于测试注入。
typedef WorkHoursLoader = Future<WorkLogHours> Function(DateTime date);

/// 某一天的实际打卡工时（已叠加用户手工纠正层）
class WorkLogHours {
  const WorkLogHours({
    this.hours,
    this.checkIn,
    this.checkOut,
    this.hasManualCorrection = false,
    this.rawCheckIn,
    this.rawCheckOut,
    this.rawHours,
  });

  /// 当日生效工时，null 表示没有取到打卡数据
  final double? hours;
  final String? checkIn;
  final String? checkOut;

  /// 是否已经由用户手工纠正过工时或上下班时间
  final bool hasManualCorrection;
  final String? rawCheckIn;
  final String? rawCheckOut;
  final double? rawHours;

  bool get hasData => hours != null;
}

/// 某一天的填报素材：CSV 条目 + 当日实际工时
///
/// 页面只消费这个对象，不直接拼装 CSV 与考勤两份数据。
class WorkLogDraft {
  const WorkLogDraft({required this.date, required this.hours, this.entry});

  /// yyyy-MM-dd
  final String date;

  /// 该日的 CSV 条目，null 表示 CSV 里没有这一天
  final WorkLogEntry? entry;

  /// 该日实际打卡工时
  final WorkLogHours hours;

  bool get hasEntry => entry != null;
}

/// 纯本地读取得到的某日快照，用于页面 0ms 首帧渲染与判断是否需要远程刷新。
class WorkLogLocalSnapshot {
  const WorkLogLocalSnapshot({
    required this.draft,
    required this.totalCount,
    required this.isConfirmedHistory,
  });

  final WorkLogDraft draft;
  final int totalCount;
  final bool isConfirmedHistory;
}

/// 周条上单日的概览
class WorkLogDaySummary {
  const WorkLogDaySummary({
    required this.date,
    required this.dateStr,
    required this.hasEntry,
    this.hours,
    this.bossHours,
    this.bossSynced = false,
    this.anomaly,
    this.hasManualCorrection = false,
  });

  final DateTime date;

  /// yyyy-MM-dd
  final String dateStr;

  /// CSV 里有没有这天的素材。
  ///
  /// **这不等于「已提交」**——导入 CSV 只是把素材准备好，
  /// 真正提交与否要看 [bossHours]。早期把两者混为一谈，
  /// 导致导入后整月都显示成已完成。
  final bool hasEntry;

  /// 打卡工时。null 表示本地还没有这天的数据，**不等于 0**——
  /// 周条上要能区分「这天没上班」和「还没同步过」。
  final double? hours;

  /// BOSS 里已填报的工时。
  final double? bossHours;

  /// 该日是否已确认 BOSS 工时（单日查询或完整月份同步）。
  ///
  /// 未确认或已过期的 [bossHours] 仅供参考，当前状态为**不知道**，
  /// 不能据此判定未提交——否则从没同步过的月份会整片标成欠账。
  final bool bossSynced;

  /// 当日考勤异常（null 表示正常或已纠正/已消标）。
  final AttendanceAnomaly? anomaly;

  /// 当日是否已由用户手工纠正工时。
  final bool hasManualCorrection;

  bool get hasHours => hours != null && hours! > 0;
  bool get hasAnomaly => anomaly != null;

  /// 是否确实已提交到 BOSS。
  bool get isSubmitted => bossSynced && bossHours != null && bossHours! > 0;
}

/// 导入结果
class WorkLogImportResult {
  const WorkLogImportResult({
    required this.importedCount,
    required this.firstDate,
    required this.lastDate,
  });

  final int importedCount;
  final String firstDate;
  final String lastDate;
}

/// 工作日志仓储
///
/// 职责单一：管理「导入的 CSV 日志」的解析、落盘与按日期查询，
/// 并在需要时与考勤工时合并成一份填报素材。
/// 不负责任何 UI 与网页填充逻辑。
class WorkLogRepository {
  WorkLogRepository({
    StorageService? storage,
    DailyAttendanceRepository? dailyRepository,
    WorkHoursLoader? loadWorkHours,
  }) : _storage = storage ?? StorageService(),
       _hasCustomWorkHoursLoader = loadWorkHours != null,
       _loadWorkHours =
           loadWorkHours ??
           ((date) {
             final effectiveStorage = storage ?? StorageService();
             return _loadWorkHoursFromRepo(
               dailyRepository ??
                   DailyAttendanceRepository(storage: effectiveStorage),
               effectiveStorage,
               date,
             );
           });

  final StorageService _storage;
  final bool _hasCustomWorkHoursLoader;
  final WorkHoursLoader _loadWorkHours;

  bool get hasCustomWorkHoursLoader => _hasCustomWorkHoursLoader;

  /// 从 CSV 文本导入，整体覆盖此前导入的内容。
  ///
  /// 解析失败时抛 [WorkLogCsvException]，其 message 可直接展示给用户。
  Future<WorkLogImportResult> importFromCsv(
    String csvContent, {
    String? sourceName,
  }) async {
    final parsed = WorkLogCsvParser.parse(csvContent);

    await _storage.saveWorkLogEntries(
      parsed.map((date, entry) => MapEntry(date, entry.toJson())),
      sourceName: sourceName,
    );

    final dates = parsed.keys.toList()..sort();
    return WorkLogImportResult(
      importedCount: parsed.length,
      firstDate: dates.first,
      lastDate: dates.last,
    );
  }

  Future<Map<String, WorkLogEntry>> loadAll() async {
    final raw = await _storage.loadWorkLogEntries();
    return raw.map((date, json) => MapEntry(date, WorkLogEntry.fromJson(json)));
  }

  Future<WorkLogEntry?> loadEntry(String dateStr) async {
    final raw = await _storage.loadWorkLogEntries();
    final json = raw[dateStr];
    return json == null ? null : WorkLogEntry.fromJson(json);
  }

  /// 仅读取本地缓存（CSV 条目、总条数、月度已缓存工时与手工标记），0 次网络请求。
  Future<WorkLogLocalSnapshot> loadLocalSnapshot(DateTime date) async {
    final dateStr = DateHelper.formatDate(date);
    final raw = await _storage.loadWorkLogEntries();
    final entryJson = raw[dateStr];
    final entry = entryJson == null ? null : WorkLogEntry.fromJson(entryJson);

    WorkLogHours hours = const WorkLogHours();
    var isConfirmedHistory = false;
    final teamNo = await _storage.loadTeamNo();
    if (teamNo != null) {
      final monthKey = DateHelper.formatMonth(date);
      final monthlyData = await _storage.loadMonthlyData(teamNo, monthKey);
      var row = monthlyData?[dateStr];
      final marks = await _storage.loadCalendarMarks(teamNo);
      final mark = marks[dateStr];
      if (mark != null) {
        row = CalendarMarkMerge.applyMark(row ?? const {}, mark);
      }
      if (row != null) {
        final hasCorrection = CalendarMarkMerge.hasManualCorrection(row);
        final effHours = CalendarMarkMerge.effectiveHours(row);
        final effCheckIn = CalendarMarkMerge.effectiveCheckIn(row);
        final effCheckOut = CalendarMarkMerge.effectiveCheckOut(row);
        final rawCheckIn = CalendarMarkMerge.normalizePunch(row['checkIn']);
        final rawCheckOut = CalendarMarkMerge.normalizePunch(row['checkOut']);
        final rawHours = (row['apiHours'] as num?)?.toDouble();
        final isManual = row['isManual'] == true;
        final status = SmartDayTypeHelper.parseDataSourceStatus(
          row[SmartDayTypeHelper.dataSourceStatusKey],
        );
        final confirmed =
            isManual ||
            hasCorrection ||
            status == DayDataSourceStatus.apiConfirmed;
        if (confirmed || row['hours'] != null) {
          hours = WorkLogHours(
            hours: effHours,
            checkIn: effCheckIn,
            checkOut: effCheckOut,
            hasManualCorrection: hasCorrection,
            rawCheckIn: rawCheckIn,
            rawCheckOut: rawCheckOut,
            rawHours: rawHours,
          );
        }
        final today = DateHelper.getWorkDate();
        isConfirmedHistory = SmartDayTypeHelper.isFinalizedHistoryRow(
          row,
          dateStr: dateStr,
          todayStr: DateHelper.formatDate(today),
        );
      }
    }

    return WorkLogLocalSnapshot(
      draft: WorkLogDraft(date: dateStr, entry: entry, hours: hours),
      totalCount: raw.length,
      isConfirmedHistory: isConfirmedHistory,
    );
  }

  /// 按需获取远程最新考勤工时。
  Future<WorkLogHours> loadRemoteHours(DateTime date) => _loadWorkHours(date);

  /// 读取某天的完整填报素材（CSV 内容 + 实际工时）。
  Future<WorkLogDraft> loadDraft(DateTime date) async {
    final dateStr = DateHelper.formatDate(date);
    return WorkLogDraft(
      date: dateStr,
      entry: await loadEntry(dateStr),
      hours: await _loadWorkHours(date),
    );
  }

  /// 读取 [anyDayInWeek] 所在那一周（周一至周日）的概览。
  ///
  /// 工时取自**本地月度缓存**而非逐日调接口：周条一次要七天，
  /// 逐日请求就是七次网络往返，滑动切周时更会成倍放大。
  /// 缓存里没有的日期返回 null 工时，界面显示为「未同步」，
  /// 而不是伪装成 0 小时。
  ///
  /// 一周可能横跨两个月，因此按需读取涉及到的每个月。
  Future<List<WorkLogDaySummary>> loadWeek(DateTime anyDayInWeek) async {
    final revision = StorageService.bossHoursRevision;
    final now = DateTime.now();
    final monday = DateTime(
      anyDayInWeek.year,
      anyDayInWeek.month,
      anyDayInWeek.day,
    ).subtract(Duration(days: anyDayInWeek.weekday - 1));

    final authRevision = await _storage.loadAuthRevision();
    final scope = await _storage.loadBossCredentialScope();
    final entries = await _storage.loadWorkLogEntries();
    final teamNo = await _storage.loadTeamNo();

    final marks = teamNo == null
        ? null
        : await _storage.loadCalendarMarks(teamNo);
    final anomalyContext = await AttendanceBaselineService(
      storage: _storage,
    ).loadContext(teamNo: teamNo, referenceDate: now);

    // BOSS 已填报工时按月存放；同月快照只反序列化一次，避免循环内 7 次重复解码。
    final bossSnapshots = <String, BossMonthSnapshot>{};
    Future<BossMonthSnapshot> bossSnapshot(DateTime date) async {
      final monthKey = DateHelper.formatMonth(date);
      final cached = bossSnapshots[monthKey];
      if (cached != null) return cached;

      final loaded = await _storage.loadBossMonthSnapshot(
        monthKey,
        now: now,
        expectedScope: scope,
      );
      bossSnapshots[monthKey] = loaded;
      return loaded;
    }

    // 同一个月只读一次（跨月的那一周会涉及两个月）
    final monthCache = <String, Map<String, Map<String, dynamic>>?>{};
    Future<Map<String, Map<String, dynamic>>?> monthData(DateTime date) async {
      if (teamNo == null) return null;
      final monthKey = DateHelper.formatMonth(date);
      if (monthCache.containsKey(monthKey)) return monthCache[monthKey];

      final loaded = await _storage.loadMonthlyData(teamNo, monthKey);
      monthCache[monthKey] = loaded;
      return loaded;
    }

    final result = <WorkLogDaySummary>[];
    for (var i = 0; i < 7; i++) {
      final date = monday.add(Duration(days: i));
      final dateStr = DateHelper.formatDate(date);
      final data = await monthData(date);
      final boss = await bossSnapshot(date);
      final owned =
          boss.consistent && boss.isValid && boss.ownedDates.contains(dateStr);
      var row = data?[dateStr];
      final mark = marks?[dateStr];
      if (mark != null) {
        row = CalendarMarkMerge.applyMark(row ?? const {}, mark);
      }
      final anomaly = row == null
          ? null
          : AttendanceAnomalyDetector.detectDay(
              dateStr: dateStr,
              dayData: row,
              baseline: anomalyContext.baseline,
              settings: anomalyContext.settings,
              now: now,
            );

      result.add(
        WorkLogDaySummary(
          date: date,
          dateStr: dateStr,
          hasEntry: entries.containsKey(dateStr),
          hours: row == null ? null : CalendarMarkMerge.effectiveHours(row),
          bossHours: owned ? boss.hours[dateStr] : null,
          bossSynced: owned && boss.confirmedDates.contains(dateStr),
          anomaly: anomaly,
          hasManualCorrection: CalendarMarkMerge.hasManualCorrection(row),
        ),
      );
    }
    // 工时和确认证明分步读取；期间有写入时不能把旧金额配上新证明。
    if (scope != await _storage.loadBossCredentialScope() ||
        authRevision != await _storage.loadAuthRevision() ||
        revision != StorageService.bossHoursRevision) {
      return [
        for (final day in result)
          WorkLogDaySummary(
            date: day.date,
            dateStr: day.dateStr,
            hasEntry: day.hasEntry,
            hours: day.hours,
            bossHours: null,
            bossSynced: false,
            anomaly: day.anomaly,
            hasManualCorrection: day.hasManualCorrection,
          ),
      ];
    }
    return result;
  }

  /// 返回 (来源文件名, 导入时间)。
  Future<(String?, DateTime?)> loadMeta() => _storage.loadWorkLogMeta();

  Future<void> clear() => _storage.clearWorkLogEntries();

  /// 默认工时来源：复用注入的每日考勤仓储，共享连接池与在途请求合并。
  /// 当历史日期从远程补拉到有效考勤后，同步回写既有月度缓存，保证顶部周条与周报配平口径一致。
  static Future<WorkLogHours> _loadWorkHoursFromRepo(
    DailyAttendanceRepository dailyRepository,
    StorageService storage,
    DateTime date,
  ) async {
    try {
      final result = await dailyRepository.load(date);
      if (result.status != DailyAttendanceLoadStatus.loaded) {
        return const WorkLogHours();
      }

      final mapped = workHoursFrom(
        dayData: result.dayData,
        attendanceData: result.attendanceData,
      );

      final teamNo = result.teamNo;
      final attendanceData = result.attendanceData;
      final dateStr = DateHelper.formatDate(date);
      final todayStr = DateHelper.formatDate(DateHelper.getWorkDate());
      if (teamNo != null &&
          attendanceData != null &&
          dateStr.compareTo(todayStr) < 0) {
        final monthKey = DateHelper.formatMonth(date);
        final monthlyData = await storage.loadMonthlyData(teamNo, monthKey);
        final row = monthlyData?[dateStr];
        final rawIn = CalendarMarkMerge.normalizePunch(
          attendanceData['checkInTime'],
        );
        final rawOut = CalendarMarkMerge.normalizePunch(
          attendanceData['checkOutTime'],
        );
        final rawHours = (attendanceData['hours'] as num?)?.toDouble() ?? 0.0;
        final hasRealPunch = rawIn != null || rawOut != null || rawHours > 0;
        if (monthlyData != null &&
            row != null &&
            row['isManual'] != true &&
            !CalendarMarkMerge.isFullyCorrected(row) &&
            (hasRealPunch ||
                !SmartDayTypeHelper.isFinalizedHistoryRow(
                  row,
                  dateStr: dateStr,
                  todayStr: todayStr,
                ))) {
          final marks = await storage.loadCalendarMarks(teamNo);
          final savedMark = marks[dateStr];
          final updatedMonth = monthlyData.map(
            (k, v) => MapEntry(k, Map<String, dynamic>.from(v)),
          );
          final targetRow = updatedMonth[dateStr]!;
          targetRow['hours'] = rawHours;
          targetRow['apiHours'] = rawHours;
          targetRow['checkIn'] = rawIn;
          targetRow['checkOut'] = rawOut;
          if (result.dayData['type'] is String) {
            targetRow['type'] = result.dayData['type'];
          }
          SmartDayTypeHelper.applyDateConfirmationStatus(
            targetRow,
            dateStr: dateStr,
            todayStr: todayStr,
          );
          if (savedMark != null) {
            updatedMonth[dateStr] = CalendarMarkMerge.applyMark(
              targetRow,
              savedMark,
            );
          }
          await storage.saveMonthlyData(teamNo, monthKey, updatedMonth);
        }
      }

      return mapped;
    } catch (e) {
      // 取不到工时不应阻断日志填报，页面会显示为「未获取到」。
      return const WorkLogHours();
    }
  }

  /// 把考勤仓储返回的两份 map 映射成填报要用的工时。
  ///
  /// **工时和打卡时刻不在同一个 map 里，这是必须记住的一点**：
  /// `dayData` 里是日期类型与工时（`hours`），打卡时刻在 `attendanceData`，
  /// 而且键名是 **`checkInTime` / `checkOutTime`**，不是 `checkIn` / `checkOut`。
  ///
  /// 早先这里照着字段名想当然写了 `dayData['checkIn']`，结果两个打卡时刻
  /// **在真机上恒为 null**：凑整提示里「打卡到 20:36 后下拉刷新」那一行从来
  /// 没出现过，后来加的「按当前时间算工时」开关也永远不显示。单元测试全绿，
  /// 因为测试直接把 checkIn/checkOut 塞进了 `WorkLogHours`——**喂了真实链路
  /// 根本不产出的数据**。抽成这个纯函数就是为了让映射本身能被测到。
  static WorkLogHours workHoursFrom({
    required Map<String, dynamic> dayData,
    Map<String, dynamic>? attendanceData,
  }) {
    final hasCorrection = CalendarMarkMerge.hasManualCorrection(dayData);
    final rawCheckIn =
        CalendarMarkMerge.normalizePunch(attendanceData?['checkInTime']) ??
        CalendarMarkMerge.normalizePunch(dayData['checkIn']);
    final rawCheckOut =
        CalendarMarkMerge.normalizePunch(attendanceData?['checkOutTime']) ??
        CalendarMarkMerge.normalizePunch(dayData['checkOut']);
    final rawHours =
        (attendanceData?['hours'] as num?)?.toDouble() ??
        (dayData['apiHours'] as num?)?.toDouble();
    final hasKnownHours =
        hasCorrection || dayData['hours'] is num || attendanceData != null;

    return WorkLogHours(
      hours: hasKnownHours
          ? CalendarMarkMerge.effectiveHours(
              dayData,
              attendanceData: attendanceData,
            )
          : null,
      checkIn: CalendarMarkMerge.effectiveCheckIn(
        dayData,
        attendanceData: attendanceData,
      ),
      checkOut: CalendarMarkMerge.effectiveCheckOut(
        dayData,
        attendanceData: attendanceData,
      ),
      hasManualCorrection: hasCorrection,
      rawCheckIn: rawCheckIn,
      rawCheckOut: rawCheckOut,
      rawHours: rawHours,
    );
  }
}
