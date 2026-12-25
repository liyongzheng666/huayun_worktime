import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import '../core/theme/legacy_theme_colors.dart';
import '../core/constants/constants.dart';
import '../core/theme/theme.dart';
import '../models/attendance_anomaly.dart';
import '../models/boss_report_status.dart';
import '../services/attendance_baseline_service.dart';
import '../services/hikiot_api_client.dart';
import '../services/monthly_attendance_repository.dart';
import '../services/storage_service.dart';
import '../services/team_context_service.dart';
import '../services/token_expired_service.dart';
import '../utils/attendance_anomaly_detector.dart';
import '../utils/calendar_mark_merge.dart';
import '../utils/work_time_calculator.dart';
import '../utils/decimal_hours.dart';
import '../widgets/attendance_anomaly_banner.dart';
import '../widgets/attendance_correction_dialog.dart';
import '../widgets/collapsed_target_goal.dart';
import '../utils/haptic_utils.dart';
import '../utils/date_helper.dart';
import '../widgets/attendance_photos_section.dart';
import '../utils/target_progress_helper.dart';

import '../services/boss_session_runner.dart';
import '../services/boss_login_coordinator.dart';
import '../services/boss_hours_auto_refresh_service.dart';
import 'work_report_webview_screen.dart';
import '../widgets/haptic_refresh_indicator.dart';
import '../widgets/quick_action_capsule.dart';
import '../widgets/team_selection_dialog.dart';

/// 月度统计页面 - 日历视图
class MonthlyCalendarScreen extends StatefulWidget {
  final String token;
  final bool autoInitialize;
  final bool isActive;
  final HikiotApiClient? apiClient;
  final BossHoursAutoRefreshService? bossAutoRefresh;
  final Future<void> Function(
    DateTime date, {
    double? suggestedHours,
    bool openWeb,
  })?
  onOpenWorkLogAlignment;

  const MonthlyCalendarScreen({
    super.key,
    required this.token,
    this.autoInitialize = true,
    this.isActive = true,
    this.apiClient,
    this.bossAutoRefresh,
    this.onOpenWorkLogAlignment,
  });

  @override
  MonthlyCalendarScreenState createState() => MonthlyCalendarScreenState();
}

class MonthlyCalendarScreenState extends State<MonthlyCalendarScreen> {
  late final HikiotApiClient _apiClient;
  final StorageService _storage = StorageService();
  late final BossHoursAutoRefreshService _bossAutoRefresh;
  late final TeamContextService _teamContextService;
  late final MonthlyAttendanceRepository _monthlyRepository;
  late final AttendanceBaselineService _baselineService;
  AttendanceAnomalyContext? _anomalyContext;
  Map<String, AttendanceAnomaly> _monthlyAnomalies = {};
  int _anomalySeq = 0;
  bool _isLoading = true;
  String? _syncStage;
  bool _isUserContextReady = false;
  String? _error;

  // 防止重复弹出团队选择对话框
  static bool _isShowingTeamDialog = false;

  // 用户信息
  String? _personNo;
  String? _userName;
  String? _teamName;
  String? _teamNo; // 当前团队编号，用于区分不同团队的数据

  // 选中的月份
  DateTime _selectedMonth = DateTime.now();

  int _monthRequest = 0;

  // 请求开始时固定月份和人员；切月往返时也以最后一次请求为准。
  bool Function() _beginMonthRequest() {
    final request = ++_monthRequest;
    final month = _selectedMonth;
    final team = _teamNo;
    final person = _personNo;
    return () =>
        mounted &&
        request == _monthRequest &&
        month == _selectedMonth &&
        team == _teamNo &&
        person == _personNo;
  }

  // 月度数据: {日期字符串: {工时, 类型, 是否手动, ...}}
  Map<String, Map<String, dynamic>> _monthlyData = {};

  // 节假日计划
  Map<String, String> _holidayPlan = {};

  // BOSS 已填报工时: {日期字符串: 工时}
  // 由「工作日志 → 日志系统 → 同步本月 BOSS 工时」写入，本页只读展示。
  final _bossHoursState = ValueNotifier<Map<String, double>>({});
  Map<String, double> get _bossHours => _bossHoursState.value;
  Set<String> _confirmedBossDates = {};
  Set<String> _knownBossRecordDates = {};
  int _bossReadSeq = 0;
  String? _bossDisplayMonth;
  String? _bossDisplayScope;

  // 是否包含今日工时数据（适用于第二天上班只打了上班卡想看之前数据的情况）
  bool _includeTodayData = true;

  // 置顶的目标
  int? _pinnedTarget;

  // 基础目标百分比
  int _baseTarget = 120;

  /// 目标进度列表的起点，可在设置里调整
  int _minTarget = AppConstants.defaultMinTarget;
  bool _startupForceMonthRefresh = false;

  @override
  void initState() {
    super.initState();
    _bossAutoRefresh =
        widget.bossAutoRefresh ?? BossHoursAutoRefreshService.shared;
    StorageService.bossHoursChanges.addListener(_onBossHoursChanged);
    _apiClient = widget.apiClient ?? HikiotApiClient();
    _apiClient.setToken(widget.token);
    _teamContextService = TeamContextService(
      storage: _storage,
      loadAccountDetail: _apiClient.getAccountDetail,
      changeTeam: _apiClient.changeTeam,
    );
    _monthlyRepository = MonthlyAttendanceRepository(
      storage: _storage,
      loadMonthlyAttendance: _apiClient.getMonthlyAttendance,
      loadDailyAttendance: _apiClient.getDailyAttendance,
    );
    _baselineService = AttendanceBaselineService(storage: _storage);
    _loadPinnedTarget();
    if (widget.autoInitialize) {
      _initializeUser();
    }
  }

  /// 主框架先建立身份，再独立加载今日与月度，避免今日等整月请求。
  Future<void> initializeUserContext() => _initializeUser(loadMonth: false);

  /// 月度数据来自 API 时已经刷新；缓存来源才补一次智能更新。
  Future<void> refreshStartupMonth() async {
    if (!mounted || !_isUserContextReady) return;
    final source = await _loadMonthlyData(
      forceRefresh: _startupForceMonthRefresh,
      refreshCached: false,
    );
    _startupForceMonthRefresh = false;
    if (!mounted || !_isUserContextReady || source == null) return;
    if (source != MonthlyAttendanceLoadSource.api) await smartUpdate();
  }

  /// 初始化可能已展示错误而正常返回，不能据 Future 完成推断登录有效。
  bool get isUserContextReady => _isUserContextReady;

  @override
  void didUpdateWidget(covariant MonthlyCalendarScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.isActive && widget.isActive && _isUserContextReady) {
      unawaited(refreshBossHoursSilently(month: _selectedMonth));
    }
  }

  @override
  void dispose() {
    StorageService.bossHoursChanges.removeListener(_onBossHoursChanged);
    _bossHoursState.dispose();
    super.dispose();
  }

  // 日报写入后只复读缓存，不让每个页面另发一次整月查询。
  void _onBossHoursChanged() {
    if (!widget.isActive) return;
    final changedMonth = StorageService.bossHoursChangedMonth;
    if (changedMonth != null &&
        changedMonth != DateHelper.formatMonth(_selectedMonth)) {
      return;
    }
    unawaited(_readBossHoursCache());
  }

  Future<void> _readBossHoursCache() async {
    final seq = ++_bossReadSeq;
    final monthKey = DateHelper.formatMonth(_selectedMonth);
    if (_bossDisplayMonth != monthKey) {
      _bossDisplayMonth = monthKey;
      // 切月时旧月份的值不能留在新月份；同月读取失败才保留旧显示。
      if (_bossHoursState.value.isNotEmpty ||
          _confirmedBossDates.isNotEmpty ||
          _knownBossRecordDates.isNotEmpty) {
        setState(() {
          _confirmedBossDates = {};
          _knownBossRecordDates = {};
          _bossHoursState.value = {};
        });
      }
    }
    try {
      final display = await _storage.loadBossMonthDisplay(monthKey);
      if (!mounted ||
          !display.consistent ||
          seq != _bossReadSeq ||
          monthKey != DateHelper.formatMonth(_selectedMonth)) {
        return;
      }
      final sameScope = _bossDisplayScope == display.scope;
      _bossDisplayScope = display.scope;
      final hours = !display.valid && sameScope
          ? _bossHoursState.value
          : display.hours;
      final recordDates = display.records.keys.toSet();
      if (mapEquals(_bossHoursState.value, hours) &&
          setEquals(_confirmedBossDates, display.confirmed) &&
          setEquals(_knownBossRecordDates, recordDates)) {
        return;
      }
      setState(() {
        _confirmedBossDates = display.confirmed;
        _knownBossRecordDates = recordDates;
        _bossHoursState.value = Map<String, double>.of(hours);
      });
    } catch (_) {
      // 读取失败保留已有显示，不用空表冒充新的填报结果。
    }
  }

  /// 加载置顶目标
  Future<void> _loadPinnedTarget() async {
    final target = await _storage.loadPinnedTarget();
    if (mounted) {
      setState(() {
        _pinnedTarget = target;
      });
    }
  }

  /// 切换置顶目标
  Future<void> _togglePinnedTarget(int target) async {
    final newTarget = WorkTimeCalculator.calculateNewPinnedTarget(
      _pinnedTarget,
      target,
    );
    await _storage.savePinnedTarget(newTarget);
    setState(() {
      _pinnedTarget = newTarget;
    });
  }

  /// 初始化用户信息
  Future<void> _initializeUser({bool loadMonth = true}) async {
    if (!mounted) return;
    ++_monthRequest;
    setState(() {
      _isUserContextReady = false;
      _isLoading = true;
      _error = null;
    });

    try {
      final teamContext = await _teamContextService.initialize(
        chooseTeam: _chooseInitialTeam,
      );
      if (!mounted) return;
      _teamNo = teamContext.teamNo;
      _personNo = teamContext.personNo;
      _teamName = teamContext.teamName;
      _userName =
          teamContext.userName ?? await _storage.loadUserName() ?? '未知用户';

      if (_personNo == null || _personNo!.trim().isEmpty) {
        throw Exception('未找到员工编号');
      }

      _isUserContextReady = true;
      _startupForceMonthRefresh = teamContext.teamChanged;

      // 加载月度数据（只有切换团队时才强制刷新，否则用缓存秒开）
      if (loadMonth) {
        await _loadMonthlyData(forceRefresh: teamContext.teamChanged);
      } else {
        setState(() => _isLoading = false);
      }
    } catch (e) {
      if (!mounted) return;
      _isUserContextReady = false;
      // 检查是否是Token失效导致的错误
      if (TokenExpiredService.isTokenExpiredError(e)) {
        setState(() {
          _error = '初始化失败: $e';
          _isLoading = false;
        });
        await TokenExpiredService.handleTokenExpired(context);
        return;
      }

      setState(() {
        _error = '初始化失败: $e';
        _isLoading = false;
      });
    }
  }

  Future<Map<String, dynamic>?> _chooseInitialTeam(
    List<Map<String, dynamic>> teams,
  ) async {
    if (_isShowingTeamDialog) return null;
    _isShowingTeamDialog = true;
    try {
      return await TeamSelectionDialog.show(
        context,
        barrierDismissible: false,
        teams: teams,
      );
    } finally {
      _isShowingTeamDialog = false;
    }
  }

  /// 依据当前月度缓存与近期历史打卡重新计算本月问题日期（0 次网络请求）。
  Future<void> _refreshMonthlyAnomalies() async {
    final seq = ++_anomalySeq;
    final teamNo = _teamNo;
    final monthData = _monthlyData;
    if (teamNo == null || monthData.isEmpty) {
      if (mounted && _monthlyAnomalies.isNotEmpty) {
        setState(() => _monthlyAnomalies = {});
      }
      return;
    }
    try {
      final context = await _baselineService.loadContext(
        teamNo: teamNo,
        extraMonthRows: monthData,
      );
      if (!mounted || seq != _anomalySeq) return;
      final anomalies = AttendanceAnomalyDetector.detectMonth(
        monthlyData: _monthlyData,
        baseline: context.baseline,
        settings: context.settings,
      );
      setState(() {
        _anomalyContext = context;
        _monthlyAnomalies = anomalies;
      });
    } catch (_) {
      // 异常检测失败不影响月度日历基础展示。
    }
  }

  /// 刷新今日数据（从API获取最新考勤）
  Future<void> refreshTodayData() async {
    if (_isLoading || _personNo == null || _teamNo == null) return;
    final isCurrent = _beginMonthRequest();

    try {
      final result = await _monthlyRepository.refreshToday(
        teamNo: _teamNo!,
        personNo: _personNo!,
        selectedMonth: _selectedMonth,
        currentData: _monthlyData,
      );

      if (isCurrent() && result.updatedCount > 0) {
        setState(() {
          _monthlyData = result.monthlyData;
          _holidayPlan = result.holidayPlan;
        });
        unawaited(_refreshMonthlyAnomalies());
      }
    } catch (e) {
      // 刷新今日数据失败
    }
  }

  /// 将每日页已确认的考勤直接合入月度缓存（0 次网络请求）。
  Future<void> syncConfirmedDayFromDaily(
    DateTime targetDate,
    Map<String, dynamic> attendanceData,
  ) async {
    if (_isLoading ||
        _personNo == null ||
        _teamNo == null ||
        targetDate.year != _selectedMonth.year ||
        targetDate.month != _selectedMonth.month) {
      return;
    }
    final isCurrent = _beginMonthRequest();
    try {
      final result = await _monthlyRepository.applyConfirmedDailyAttendance(
        teamNo: _teamNo!,
        selectedMonth: _selectedMonth,
        targetDate: targetDate,
        currentData: _monthlyData,
        attendanceData: attendanceData,
      );
      if (isCurrent() && result.updatedCount > 0) {
        setState(() {
          _monthlyData = result.monthlyData;
          _holidayPlan = result.holidayPlan;
        });
        unawaited(_refreshMonthlyAnomalies());
      }
    } catch (e) {
      debugPrint('月度同步每日确认快照失败: $e');
    }
  }

  /// 刷新指定日期数据（用于每日页切换到月度页时同步当前日期）
  Future<void> refreshDateData(DateTime targetDate) async {
    if (_isLoading ||
        _personNo == null ||
        _teamNo == null ||
        targetDate.year != _selectedMonth.year ||
        targetDate.month != _selectedMonth.month) {
      return;
    }
    final isCurrent = _beginMonthRequest();

    try {
      final result = await _monthlyRepository.refreshDate(
        teamNo: _teamNo!,
        personNo: _personNo!,
        selectedMonth: _selectedMonth,
        targetDate: targetDate,
        currentData: _monthlyData,
      );

      if (isCurrent() && result.updatedCount > 0) {
        setState(() {
          _monthlyData = result.monthlyData;
          _holidayPlan = result.holidayPlan;
        });
        unawaited(_refreshMonthlyAnomalies());
      }
    } catch (e) {
      // 跨页同步失败不阻断页面切换，用户仍可在月度页手动刷新。
      debugPrint('月度指定日期刷新失败: $e');
    }
  }

  /// 从存储刷新显示数据(不调用API,仅重新应用手动标记)
  /// 用于从其他页面返回时同步显示最新的手动修改
  Future<void> refreshFromStorage() async {
    if (_isLoading) {
      await _readBossHoursCache();
      return;
    }
    final isCurrent = _beginMonthRequest();
    await _readBossHoursCache();
    if (!isCurrent() || _personNo == null || _teamNo == null) return;

    // 重新加载设置，确保目标相关配置是最新的
    final pinned = await _storage.loadPinnedTarget();
    final base = await _storage.loadBaseTarget();
    final min = await _storage.loadMinTarget();
    if (!isCurrent()) return;
    _pinnedTarget = pinned;
    _baseTarget = base;
    _minTarget = min;
    unawaited(refreshBossHoursSilently());

    if (_monthlyData.isEmpty) {
      await _loadMonthlyData();
      return;
    }

    final result = await _monthlyRepository.refreshFromMarks(
      teamNo: _teamNo!,
      selectedMonth: _selectedMonth,
      currentData: _monthlyData,
      holidayPlan: _holidayPlan,
    );

    if (!isCurrent()) return;
    setState(() {
      _monthlyData = result.monthlyData;
      _holidayPlan = result.holidayPlan;
    });
    unawaited(_refreshMonthlyAnomalies());
  }

  /// 缓存过期时在后台刷新当前月 BOSS 工时；无登录态或网络失败时保持静默。
  Future<void> refreshBossHoursSilently({DateTime? month}) async {
    final target = month ?? _selectedMonth;
    final monthKey = DateFormat('yyyy-MM').format(target);
    await _bossAutoRefresh.refreshIfStale(target);
    if (!mounted) return;
    if (DateFormat('yyyy-MM').format(_selectedMonth) != monthKey) return;
    // fresh/失败也可能已有其它页面刚写入的值，始终以最终缓存为准。
    await _readBossHoursCache();
  }

  /// 加载月度数据 (forceRefresh=true时强制刷新)
  Future<MonthlyAttendanceLoadSource?> _loadMonthlyData({
    bool forceRefresh = false,
    bool refreshCached = true,
  }) async {
    if (_personNo == null || _teamNo == null) return null;

    final isCurrent = _beginMonthRequest();

    setState(() {
      _isLoading = true;
      _syncStage = null;
      _error = null;
    });

    // 先用本地缓存秒开；仅页面可见时静默刷新 BOSS 整月，避免启动期后台抢跑 WebView。
    await _readBossHoursCache();
    if (!isCurrent()) return null;
    if (widget.isActive) {
      unawaited(refreshBossHoursSilently(month: _selectedMonth));
    }

    try {
      final result = await _monthlyRepository.loadMonth(
        teamNo: _teamNo!,
        personNo: _personNo!,
        selectedMonth: _selectedMonth,
        forceRefresh: forceRefresh,
      );
      if (!isCurrent()) return null;

      setState(() {
        _monthlyData = result.monthlyData;
        _holidayPlan = result.holidayPlan;
        if (result.personName != null) {
          _userName = result.personName;
        }
        _isLoading = false;
      });
      unawaited(_refreshMonthlyAnomalies());

      if (refreshCached &&
          result.source == MonthlyAttendanceLoadSource.persistentCache) {
        final updateTeamNo = _teamNo!;
        final updatePersonNo = _personNo!;
        _monthlyRepository
            .smartQuickUpdateSafely(
              teamNo: updateTeamNo,
              personNo: updatePersonNo,
              selectedMonth: _selectedMonth,
              currentData: result.monthlyData,
            )
            .then((backgroundResult) {
              if (backgroundResult.error != null) {
                debugPrint('月度后台刷新失败: ${backgroundResult.error}');
                return;
              }
              final updateResult = backgroundResult.updateResult;
              if (updateResult == null) return;
              if (!isCurrent()) return;
              setState(() {
                _monthlyData = updateResult.monthlyData;
                _holidayPlan = updateResult.holidayPlan;
              });
              unawaited(_refreshMonthlyAnomalies());
            });
      }
      return result.source;
    } catch (e) {
      if (!isCurrent()) return null;
      setState(() {
        if (TokenExpiredService.isTokenExpiredError(e)) {
          _isUserContextReady = false;
        }
        _error = '加载数据失败: $e';
        _isLoading = false;
      });
      return null;
    }
  }

  /// 更新工时数据
  /// [forceAll] = true: 全量更新，调用月度API更新所有日期
  /// [forceAll] = false: 智能快速更新，从今天往前查找，直到找到数据一致的日期
  Future<void> _updateAttendance({required bool forceAll}) async {
    if (_isLoading ||
        !widget.isActive ||
        _teamNo == null ||
        _personNo == null) {
      return;
    }
    final targetMonth = _selectedMonth;
    final targetTeam = _teamNo!;
    final targetPerson = _personNo!;
    final isCurrent = _beginMonthRequest();
    setState(() {
      _isLoading = true;
      _syncStage = forceAll ? '正在同步本月考勤…' : '正在检查最近考勤…';
    });

    try {
      final now = DateTime.now();
      final result = forceAll
          ? await _monthlyRepository.forceRefreshMonth(
              teamNo: targetTeam,
              personNo: targetPerson,
              selectedMonth: targetMonth,
            )
          : await _monthlyRepository.smartQuickUpdate(
              teamNo: targetTeam,
              personNo: targetPerson,
              selectedMonth: targetMonth,
              currentData: _monthlyData,
              now: now,
            );

      if (!isCurrent()) return;
      setState(() {
        _monthlyData = result.monthlyData;
        _holidayPlan = result.holidayPlan;
        if (forceAll) _syncStage = '考勤已更新，正在同步华天已填工时…';
      });
      unawaited(_refreshMonthlyAnomalies());
      // 两阶段共用同一个忙碌状态，认证提示也不允许再启动一轮全量同步。
      if (forceAll && !await _syncBossHours(month: targetMonth)) return;
      if (mounted && isCurrent()) {
        ScaffoldMessenger.of(context).hideCurrentSnackBar();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              forceAll
                  ? '考勤与华天同步完成，共更新 ${result.updatedCount} 天考勤'
                  : result.updatedCount > 0
                  ? '智能更新完成，更新了 ${result.updatedCount} 天'
                  : '数据已是最新，无需更新',
            ),
            backgroundColor: AppColors.success,
            duration: const Duration(seconds: 2),
          ),
        );
      }
    } catch (e) {
      if (mounted && isCurrent()) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('更新失败: $e'), backgroundColor: AppColors.error),
        );
      }
    } finally {
      if (isCurrent()) {
        setState(() {
          _isLoading = false;
          _syncStage = null;
        });
      }
    }
  }

  /// 同步当月 BOSS 已填工时。
  ///
  /// 在后台网页会话里跑，**不跳转页面**。BOSS 工时只能在网页会话内取——
  /// 凭据在页面的每个请求体里，不能落到 APP 存储（见 docs/踩坑记录.md 3.12）——
  /// 但那是实现约束，没理由让用户看着页面跳进跳出。
  ///
  /// 只有在完全取不到会话（没登录 / 登录态过期）时，才引导去网页登录。
  Future<bool> _syncBossHours({bool allowLogin = true, DateTime? month}) async {
    final targetMonth = month ?? _selectedMonth;
    final monthKey = DateFormat('yyyy-MM').format(targetMonth);

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('正在后台同步 $monthKey 的 BOSS 工时…'),
          duration: const Duration(seconds: 3),
        ),
      );
    }

    // 手动、下拉和后台刷新共用同月进行中的任务，不再重复开WebView查询31日。
    final result = await _bossAutoRefresh.refreshIfStale(
      targetMonth,
      force: true,
    );

    if (!mounted) return false;

    if (result.failureReason == BossSessionStatus.noSession) {
      if (allowLogin &&
          widget.isActive &&
          ModalRoute.of(context)?.isCurrent == true &&
          await _promptBossLogin() &&
          mounted) {
        return _syncBossHours(allowLogin: false, month: targetMonth);
      } else if (!allowLogin && mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('已登录，但后台会话尚未就绪，请稍后再试')));
      }
      return false;
    }

    if (result.status == BossHoursAutoRefreshStatus.unavailable) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('未能完整确认 BOSS 工时，已保留原记录，请稍后重试')),
      );
      return false;
    }

    final savedHours = await _storage.loadBossHours(monthKey);
    if (!mounted) return false;

    // 查询期间切月或提交时，以对应月份的最终合并缓存为准。
    if (DateFormat('yyyy-MM').format(_selectedMonth) == monthKey) {
      await _readBossHoursCache();
    }
    if (!mounted) return false;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          savedHours.isEmpty
              ? '$monthKey 在 BOSS 中没有填报记录'
              : '已同步 $monthKey：${savedHours.length} 天有填报记录',
        ),
        backgroundColor: AppColors.success,
      ),
    );
    return true;
  }

  Future<bool> _promptBossLogin() => BossLoginCoordinator.prompt(
    context: context,
    openWeb: () async {
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => WorkReportWebViewScreen(
            fillDate: _selectedMonth,
            autoSyncBossMonth: _selectedMonth,
          ),
        ),
      );
      if (!mounted) return;
      await _readBossHoursCache();
    },
  );

  /// 公开方法: 静默触发智能更新（用于应用启动时）
  Future<void> smartUpdate() async {
    if (_isLoading || _personNo == null || _teamNo == null) return;
    final isCurrent = _beginMonthRequest();
    final background = await _monthlyRepository.smartQuickUpdateSafely(
      teamNo: _teamNo!,
      personNo: _personNo!,
      selectedMonth: _selectedMonth,
      currentData: _monthlyData,
    );

    final result = background.updateResult;
    if (!isCurrent() || result == null) return;
    setState(() {
      _monthlyData = result.monthlyData;
      _holidayPlan = result.holidayPlan;
    });
    unawaited(_refreshMonthlyAnomalies());
  }

  /// 选择月份
  Future<void> _selectMonth() async {
    HapticUtils.lightImpact(); // 打开月份选择器时震动
    // 使用年月选择器
    int? selectedYear;
    int? selectedMonth;

    final now = DateTime.now();
    final earliestYear = AppConstants.earliestDate.year;
    final earliestMonth = AppConstants.earliestDate.month;

    await showDialog(
      context: context,
      builder: (BuildContext context) {
        selectedYear = _selectedMonth.year;
        selectedMonth = _selectedMonth.month;

        return StatefulBuilder(
          builder: (context, setState) {
            // 生成可选年份列表（从最早年份到当前年份）
            final years = List.generate(
              now.year - earliestYear + 1,
              (index) => earliestYear + index,
            );

            // 生成可选月份列表（根据年份过滤）
            List<int> getAvailableMonths() {
              if (selectedYear == earliestYear && selectedYear == now.year) {
                // 最早年份也是当前年份
                return List.generate(
                  now.month - earliestMonth + 1,
                  (index) => earliestMonth + index,
                );
              } else if (selectedYear == earliestYear) {
                // 最早年份，从最早月份开始
                return List.generate(
                  12 - earliestMonth + 1,
                  (index) => earliestMonth + index,
                );
              } else if (selectedYear == now.year) {
                // 当前年份，到当前月份为止
                return List.generate(now.month, (index) => index + 1);
              } else {
                // 中间年份，全部月份可选
                return List.generate(12, (index) => index + 1);
              }
            }

            final availableMonths = getAvailableMonths();
            // 确保当前选中的月份在可选范围内
            if (!availableMonths.contains(selectedMonth)) {
              selectedMonth = availableMonths.last;
            }

            return AlertDialog(
              title: const Text('选择年月'),
              content: SizedBox(
                width: 300,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // 年份选择
                    Row(
                      children: [
                        const Text('年份：', style: TextStyle(fontSize: 16)),
                        const SizedBox(width: 16),
                        Expanded(
                          child: DropdownButton<int>(
                            value: selectedYear,
                            isExpanded: true,
                            items: years.map((year) {
                              return DropdownMenuItem(
                                value: year,
                                child: Text('$year年'),
                              );
                            }).toList(),
                            onChanged: (value) {
                              HapticUtils.selectionClick(); // 选择年份时震动
                              setState(() {
                                selectedYear = value;
                                // 重新验证月份
                                final newAvailableMonths = getAvailableMonths();
                                if (!newAvailableMonths.contains(
                                  selectedMonth,
                                )) {
                                  selectedMonth = newAvailableMonths.last;
                                }
                              });
                            },
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    // 月份选择
                    Row(
                      children: [
                        const Text('月份：', style: TextStyle(fontSize: 16)),
                        const SizedBox(width: 16),
                        Expanded(
                          child: DropdownButton<int>(
                            value: selectedMonth,
                            isExpanded: true,
                            items: availableMonths.map((month) {
                              return DropdownMenuItem(
                                value: month,
                                child: Text('$month月'),
                              );
                            }).toList(),
                            onChanged: (value) {
                              HapticUtils.selectionClick(); // 选择月份时震动
                              setState(() {
                                selectedMonth = value;
                              });
                            },
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () {
                    HapticUtils.lightImpact();
                    Navigator.pop(context);
                  },
                  child: const Text('取消'),
                ),
                ElevatedButton(
                  onPressed: () {
                    HapticUtils.mediumImpact();
                    Navigator.pop(context);
                    if (selectedYear != null && selectedMonth != null) {
                      this.setState(() {
                        _selectedMonth = DateTime(
                          selectedYear!,
                          selectedMonth!,
                        );
                      });
                      _loadMonthlyData();
                    }
                  },
                  child: const Text('确定'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  /// 构建错误视图
  /// 当检测到可能是 token 过期时，提供重新登录按钮
  Widget _buildErrorView() {
    // 判断是否可能是 token 过期导致的错误
    final isTokenExpired =
        _error != null &&
        (_error!.contains('无法获取账户信息') ||
            _error!.contains('Token') ||
            _error!.contains('token') ||
            _error!.contains('登录') ||
            _error!.contains('999999'));

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              isTokenExpired ? Icons.lock_clock : Icons.error_outline,
              size: 72,
              color: isTokenExpired ? AppColors.warning : AppColors.error,
            ),
            const SizedBox(height: 20),
            Text(
              isTokenExpired ? '登录状态已过期' : '加载失败',
              style: TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.bold,
                color: isTokenExpired ? AppColors.warningDark : AppColors.error,
              ),
            ),
            const SizedBox(height: 12),
            Text(
              isTokenExpired ? '您的登录凭证已过期，请重新登录以继续使用' : _error ?? '未知错误',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 14,
                color: LegacyThemeColors.muted(
                  context,
                  AppColors.textSecondary,
                ),
              ),
            ),
            const SizedBox(height: 8),
            if (!isTokenExpired)
              Text(
                _error ?? '',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, color: AppColors.error),
              ),
            const SizedBox(height: 24),
            if (isTokenExpired) ...[
              // Token 过期时显示重新登录按钮
              SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  onPressed: _goToLogin,
                  icon: const Icon(Icons.login),
                  label: const Text('重新登录'),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: LegacyThemeColors.primary(
                      context,
                      AppColors.primary,
                    ),
                    foregroundColor: LegacyThemeColors.onPrimary(
                      context,
                      AppColors.onPrimary,
                    ),
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              TextButton(onPressed: _initializeUser, child: const Text('再试一次')),
            ] else ...[
              // 其他错误显示重试按钮
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  ElevatedButton.icon(
                    onPressed: _initializeUser,
                    icon: const Icon(Icons.refresh),
                    label: const Text('重试'),
                  ),
                  const SizedBox(width: 16),
                  OutlinedButton.icon(
                    onPressed: _goToLogin,
                    icon: const Icon(Icons.login),
                    label: const Text('重新登录'),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// 跳转到登录页面（使用统一的Token失效处理服务）
  Future<void> _goToLogin() async {
    // 使用TokenExpiredService执行完整的退出登录流程
    await TokenExpiredService.performLogoutAndNavigate(context);

    // 清除本地缓存
    _monthlyRepository.clearCache();
    _apiClient.setToken('');
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('月度统计'),
        backgroundColor: colors.surface,
        foregroundColor: colors.onSurface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
      ),
      body: _isLoading
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const CircularProgressIndicator(),
                  if (_syncStage != null) ...[
                    const SizedBox(height: 16),
                    Text(_syncStage!),
                  ],
                ],
              ),
            )
          : _error != null
          ? _buildErrorView()
          : HapticRefreshIndicator(
              onRefresh: () => _updateAttendance(forceAll: false),
              child: SingleChildScrollView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _buildUserCard(),
                    const SizedBox(height: 12),
                    _buildMonthSelector(),
                    const SizedBox(height: 12),
                    _buildActionButtons(),
                    const SizedBox(height: 12),
                    _buildCalendarView(),
                    const SizedBox(height: 12),
                    _buildMonthlyStats(),
                  ],
                ),
              ),
            ),
    );
  }

  /// 用户信息卡片
  Widget _buildUserCard() {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Row(
          children: [
            CircleAvatar(
              radius: 20,
              backgroundColor: colors.primary.withValues(
                alpha: dark ? 0.2 : 0.12,
              ),
              child: Icon(
                Icons.person_outline,
                size: 22,
                color: colors.primary,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _userName ?? '未知',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      color: colors.onSurface,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    _teamName ?? '未知',
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 操作按钮区域：复用方案 B 快捷双胶囊，清晰分主次。
  Widget _buildActionButtons() {
    return Row(
      children: [
        Expanded(
          child: QuickActionCapsule(
            icon: Icons.update,
            title: '全量更新工时',
            subtitle: '重刷整月与 BOSS',
            onTap: () {
              unawaited(HapticUtils.lightImpact());
              _updateAttendance(forceAll: true);
            },
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: QuickActionCapsule(
            icon: Icons.refresh_rounded,
            title: '快速更新工时',
            subtitle: '增量同步近期',
            emphasized: true,
            onTap: () {
              unawaited(HapticUtils.lightImpact());
              _updateAttendance(forceAll: false);
            },
          ),
        ),
      ],
    );
  }

  /// 月份选择器
  Widget _buildMonthSelector() {
    final colors = Theme.of(context).colorScheme;
    final monthStr = DateFormat('yyyy年MM月').format(_selectedMonth);
    final now = DateTime.now();
    final isCurrentMonth =
        _selectedMonth.year == now.year && _selectedMonth.month == now.month;

    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        child: Row(
          children: [
            Icon(
              Icons.calendar_month_outlined,
              size: 20,
              color: colors.primary,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: GestureDetector(
                onTap: _selectMonth,
                child: Text(
                  monthStr,
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: colors.onSurface,
                  ),
                ),
              ),
            ),
            if (!isCurrentMonth)
              TextButton.icon(
                onPressed: () async {
                  await HapticUtils.selectionClick();
                  setState(() {
                    _selectedMonth = DateTime(now.year, now.month);
                  });
                  await _loadMonthlyData();
                },
                icon: const Icon(Icons.today, size: 16),
                label: const Text('本月', style: TextStyle(fontSize: 12.5)),
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
              ),
            IconButton(
              icon: const Icon(Icons.arrow_drop_down),
              onPressed: _selectMonth,
            ),
          ],
        ),
      ),
    );
  }

  /// 日历视图 (7列网格)
  Widget _buildCalendarView() {
    // 获取当月天数
    final year = _selectedMonth.year;
    final month = _selectedMonth.month;
    final daysInMonth = DateTime(year, month + 1, 0).day;
    final firstDayOfMonth = DateTime(year, month, 1);
    final weekdayOfFirstDay = firstDayOfMonth.weekday; // 1=周一, 7=周日

    // 今天（工作日）
    final today = DateHelper.getWorkDate();
    final todayStr = DateHelper.formatDate(today);

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  '日历视图',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: Theme.of(context).colorScheme.onSurface,
                  ),
                ),
                if (_monthlyAnomalies.isNotEmpty)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: AppColors.warningLight,
                      borderRadius: BorderRadius.circular(99),
                      border: Border.all(
                        color: AppColors.warning.withValues(alpha: 0.7),
                      ),
                    ),
                    child: Text(
                      '${_monthlyAnomalies.length} 天待核对',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: AppColors.warningDark,
                      ),
                    ),
                  ),
              ],
            ),
            if (_monthlyAnomalies.isNotEmpty) ...[
              const SizedBox(height: 10),
              _buildMonthlyAnomalySummary(),
            ],
            const SizedBox(height: 12),
            // 星期标题
            Row(
              children: ['一', '二', '三', '四', '五', '六', '日']
                  .map(
                    (day) => Expanded(
                      child: Center(
                        child: Text(
                          day,
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            color: LegacyThemeColors.muted(
                              context,
                              AppColors.textSecondary,
                            ),
                          ),
                        ),
                      ),
                    ),
                  )
                  .toList(),
            ),
            const Divider(height: 20),
            // 日历网格
            GridView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 7,
                // 格子内是日期 + 工时 + BOSS 状态条。
                // BOSS 由一行数字压成细条后，不再需要 0.72 那么高。
                childAspectRatio: 0.84,
                crossAxisSpacing: 5,
                mainAxisSpacing: 5,
              ),
              itemCount: weekdayOfFirstDay - 1 + daysInMonth, // 前面的空白 + 实际天数
              itemBuilder: (context, index) {
                // 前面的空白格子
                if (index < weekdayOfFirstDay - 1) {
                  return const SizedBox.shrink();
                }

                // 实际日期
                final day = index - (weekdayOfFirstDay - 1) + 1;
                final dateStr = DateFormat(
                  'yyyy-MM-dd',
                ).format(DateTime(year, month, day));
                final dayData = _monthlyData[dateStr];
                final hours = (dayData?['hours'] as num?)?.toDouble() ?? 0.0;
                final isToday = dateStr == todayStr;

                // 判断日期类型 (过去/今天/未来)
                final date = DateTime(year, month, day);
                final isPast = date.isBefore(
                  DateTime(today.year, today.month, today.day),
                );
                final isFuture = date.isAfter(
                  DateTime(today.year, today.month, today.day),
                );

                return _buildDayCell(day, hours, isToday, isPast, isFuture);
              },
            ),
            const SizedBox(height: 12),
            _buildHoursLegend(),
            const SizedBox(height: 8),
            // 提示信息
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: LegacyThemeColors.panel(context, AppColors.warningLight),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: AppColors.warning.withValues(alpha: 0.5),
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.info_outline,
                    size: 16,
                    color: AppColors.warningDark,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '如某天类型/工时有误，点击该日可手动修改',
                      style: TextStyle(
                        fontSize: 12,
                        color: AppColors.warningDark,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 本月问题日期汇总条，点击日期胶囊直达单日纠偏弹窗。
  Widget _buildMonthlyAnomalySummary() {
    final items = _monthlyAnomalies.values.toList();
    return Container(
      key: const ValueKey('monthly-anomaly-summary'),
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: LegacyThemeColors.panel(context, AppColors.warningLight),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.warning.withValues(alpha: 0.65)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.warning_amber_rounded,
                size: 16,
                color: AppColors.warningDark,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '检测到 ${items.length} 个考勤问题日期，点击可直接纠正工时或确认如实记录：',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: AppColors.warningDark,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: items.map((anomaly) {
              final dayLabel = anomaly.dateStr.substring(5);
              return InkWell(
                key: ValueKey('monthly-anomaly-chip-${anomaly.dateStr}'),
                borderRadius: BorderRadius.circular(99),
                onTap: () {
                  HapticUtils.selectionClick();
                  _showDetailedDayDialog(anomaly.dateStr);
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 9,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: anomaly.isMissingPunch
                        ? AppColors.error.withValues(alpha: 0.12)
                        : AppColors.warning.withValues(alpha: 0.18),
                    borderRadius: BorderRadius.circular(99),
                    border: Border.all(
                      color: anomaly.isMissingPunch
                          ? AppColors.error.withValues(alpha: 0.55)
                          : AppColors.warning.withValues(alpha: 0.7),
                    ),
                  ),
                  child: Text(
                    '$dayLabel ${anomaly.shortReason}',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: anomaly.isMissingPunch
                          ? AppColors.error
                          : AppColors.warningDark,
                    ),
                  ),
                ),
              );
            }).toList(),
          ),
        ],
      ),
    );
  }

  /// 单个日期单元格
  Widget _buildDayCell(
    int day,
    double hours,
    bool isToday,
    bool isPast,
    bool isFuture,
  ) {
    // 获取该日期的数据
    final dateStr = DateFormat(
      'yyyy-MM-dd',
    ).format(DateTime(_selectedMonth.year, _selectedMonth.month, day));
    final dayData = _monthlyData[dateStr];
    final dayType = dayData?['type'] ?? AppConstants.typeWorkday;
    final isManual =
        (dayData?['isManual'] == true) ||
        CalendarMarkMerge.hasManualCorrection(dayData);
    final anomaly = _monthlyAnomalies[dateStr];

    // 根据类型选择背景颜色。
    // 用 shade 而非原色：原色饱和度过高，整月铺满时刺眼且压不住格子内的文字。
    Color bgColor;
    switch (dayType) {
      case '工作日':
        bgColor = Colors.green.shade600;
        break;
      case '加班日':
        bgColor = Colors.deepPurple.shade400;
        break;
      case '出差':
        bgColor = Colors.amber.shade700;
        break;
      case '请假':
        bgColor = Colors.red.shade400;
        break;
      case '自定义':
        bgColor = Colors.blue.shade500;
        break;
      case '非工作日':
      default:
        bgColor = LegacyThemeColors.inset(context, Colors.grey.shade200);
        break;
    }

    // 透明度
    double opacity = 1.0;
    if (isToday) {
      opacity = 1.0;
    } else if (isPast) {
      opacity = 0.6;
    } else if (isFuture) {
      opacity = 0.15;
    }

    // 文字颜色 - 非工作日用深色文字，其他用白色
    final textColor = (dayType == AppConstants.typeRestDay || opacity < 0.5)
        ? LegacyThemeColors.text(context, Colors.grey.shade800)
        : Colors.white;

    final anomalyBorderColor = anomaly == null
        ? null
        : (anomaly.isMissingPunch
              ? const Color(0xFFD32F2F)
              : const Color(0xFFE65100));

    return Container(
      decoration: BoxDecoration(
        color: bgColor.withValues(alpha: opacity),
        // 问题日期用醒目警告描边；今天用加粗橙色描边；其余格子只留极淡的边
        border: anomalyBorderColor != null
            ? Border.all(color: anomalyBorderColor, width: 2)
            : isToday
            ? Border.all(color: Colors.orange.shade800, width: 2)
            : Border.all(color: Colors.black.withValues(alpha: 0.06), width: 1),
        borderRadius: BorderRadius.circular(10),
      ),
      child: InkWell(
        onTap: () {
          HapticUtils.selectionClick(); // 点击日历日期时震动
          _showDetailedDayDialog(dateStr);
        },
        borderRadius: BorderRadius.circular(10),
        child: Stack(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    '$day',
                    style: TextStyle(
                      fontSize: 15,
                      height: 1.1,
                      fontWeight: FontWeight.bold,
                      color: textColor,
                    ),
                  ),
                  const SizedBox(height: 1),
                  _buildCellHours(dateStr, hours, textColor, isPast),
                ],
              ),
            ),
            // 问题日期左上角醒目 ! 角标，与右上角手动点和底部 BOSS 细条视觉分区
            if (anomaly != null)
              Positioned(
                key: ValueKey('calendar-anomaly-badge-$dateStr'),
                top: 2,
                left: 2,
                child: Container(
                  width: 13,
                  height: 13,
                  decoration: BoxDecoration(
                    color: anomalyBorderColor,
                    shape: BoxShape.circle,
                  ),
                  alignment: Alignment.center,
                  child: const Text(
                    '!',
                    style: TextStyle(
                      fontSize: 9,
                      height: 1.0,
                      fontWeight: FontWeight.w900,
                      color: Colors.white,
                    ),
                  ),
                ),
              ),
            // 手动标记/纠正移到右上角
            if (isManual)
              Positioned(
                top: 3,
                right: 3,
                child: Container(
                  width: 5,
                  height: 5,
                  decoration: BoxDecoration(
                    color: textColor.withValues(alpha: 0.9),
                    shape: BoxShape.circle,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// 格子内的工时区。
  ///
  /// **格子里只放一个数字。** 上一版把 BOSS 工时也印成一行数字，结果
  /// 「11.10」这样的五位数在窄格子里横向被切，BOSS 那行还溢出到格子外压住
  /// 下一行日期。格子就这么大，塞两个数字必然崩。
  ///
  /// 因此改为：打卡工时占唯一的数字位（用 FittedBox 保证再宽也能缩进去），
  /// BOSS 的状态全部由下方那条细条的**颜色**表达：
  ///
  /// - 灰白   → 已填报且与打卡一致，最常见的状态，压到最低存在感
  /// - 橙     → 已填但与打卡对不上，点进该日可看具体数值
  /// - 红     → 已过去的日期打了卡却没填日志，这是真正的欠账
  /// - 淡色   → 今天或将来还没填，属正常，不该报警
  Widget _buildCellHours(
    String dateStr,
    double hours,
    Color textColor,
    bool isPast,
  ) {
    final bossHours = _bossHours[dateStr];
    final hasHikiot = hours > 0;
    final hasBoss = bossHours != null && bossHours > 0;

    // 都没有数据时留等高占位，避免同行格子高度参差
    if (!hasHikiot && !hasBoss) return const SizedBox(height: 15);

    final mismatch =
        hasHikiot &&
        hasBoss &&
        !WorkTimeCalculator.isBossHoursConsistent(hours, bossHours);

    // 底色深浅决定「灰白」该偏哪边：白字格子（绿/紫/红等深色底）用近白，
    // 浅灰底的非工作日用中灰，否则近白的横条在浅底上等于隐形。
    final consistentColor = textColor == Colors.white
        ? const Color(0xFFEDEDED)
        : LegacyThemeColors.muted(context, Colors.grey.shade500);

    final Color barColor;
    if (!_confirmedBossDates.contains(dateStr)) {
      // 旧金额或未确认不能冒充当前已填/欠报状态。
      barColor = textColor.withValues(alpha: 0.22);
    } else if (mismatch) {
      barColor = _mismatchColor;
    } else if (hasBoss) {
      barColor = consistentColor;
    } else if (hasHikiot && isPast) {
      // 已过去、打了卡、BOSS 没记录——这天的日志确实欠着
      barColor = _missingColor;
    } else {
      barColor = textColor.withValues(alpha: 0.22);
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // 固定高度 + 缩放：工时最长是「11.10」这样的五位，
        // 窄屏上宁可字变小也不能被切掉
        SizedBox(
          height: 12,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              hasHikiot ? WorkTimeCalculator.formatHours(hours) : '—',
              style: TextStyle(
                fontSize: 11,
                height: 1.0,
                color: textColor,
                fontWeight: FontWeight.w600,
              ),
              maxLines: 1,
              softWrap: false,
            ),
          ),
        ),
        const SizedBox(height: 3),
        Container(
          width: 16,
          height: 3,
          decoration: BoxDecoration(
            color: barColor,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
      ],
    );
  }

  /// 工时对不上时的警示色（橙）。在绿/紫/灰各种格子底色上都能看清。
  static const Color _mismatchColor = Color(0xFFFB8C00);

  /// 已过期却没填报的警示色（红）。比橙更重，因为这是漏填而非精度差异。
  static const Color _missingColor = Color(0xFFE53935);

  /// 日历下方图例。
  ///
  /// 格子里的细条是自造的视觉语言，不解释没人看得懂，因此图例用
  /// 同样的图形把三种状态画出来，而不是只用文字描述。
  Widget _buildHoursLegend() {
    if (_confirmedBossDates.isEmpty) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: LegacyThemeColors.surface(context, Colors.grey.shade100),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          children: [
            Icon(
              Icons.layers_outlined,
              size: 16,
              color: LegacyThemeColors.muted(context, Colors.grey[600]!),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'BOSS 工时未同步，点「全量更新工时」可一并同步',
                style: TextStyle(
                  fontSize: 11,
                  color: LegacyThemeColors.muted(context, Colors.grey[700]!),
                ),
              ),
            ),
          ],
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: LegacyThemeColors.surface(context, Colors.grey.shade100),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '数字为打卡工时，下方细条为 BOSS 填报状态（点某日看具体数值）',
            style: TextStyle(
              fontSize: 11,
              color: LegacyThemeColors.text(context, Colors.grey[800]!),
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 14,
            runSpacing: 6,
            children: [
              _legendItem(
                _legendBar(
                  LegacyThemeColors.border(context, Colors.grey.shade400),
                ),
                '已填报',
              ),
              _legendItem(_legendBar(_missingColor), '已过期未填报'),
              _legendItem(_legendBar(_mismatchColor), '与打卡差超 0.1 小时'),
              _legendItem(
                _legendBar(
                  LegacyThemeColors.text(
                    context,
                    Colors.grey.shade800,
                  ).withValues(alpha: 0.25),
                ),
                '今天/未来未填',
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _legendBar(Color color) {
    return Container(
      width: 16,
      height: 3,
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(2),
      ),
    );
  }

  Widget _legendItem(Widget sample, String label) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(width: 16, child: Center(child: sample)),
        const SizedBox(width: 5),
        Text(
          label,
          style: TextStyle(
            fontSize: 10,
            color: LegacyThemeColors.muted(context, Colors.grey[700]!),
          ),
        ),
      ],
    );
  }

  /// 单日详情里的 BOSS 已填工时行。
  ///
  /// 明确区分未填报、待确认与已填金额；历史记录 ID 仅作为需要核对的线索。
  Widget _buildBossHoursRow(String dateStr, double punchHours) {
    final confirmed = _confirmedBossDates.contains(dateStr);
    final bossHours = _bossHours[dateStr] ?? (confirmed ? 0.0 : null);
    final status = BossReportStatus(
      hours: bossHours,
      confirmed: confirmed,
      hasKnownRecord: _knownBossRecordDates.contains(dateStr),
    );

    final consistent =
        status.state != BossReportState.reported ||
        punchHours <= 0 ||
        WorkTimeCalculator.isBossHoursConsistent(punchHours, bossHours!);
    final needsAttention =
        status.state == BossReportState.recordNeedsReview || !consistent;
    final text = switch (status.state) {
      BossReportState.unknown =>
        status.hasPositiveHours
            ? '上次 BOSS 已填 ${WorkTimeCalculator.formatHours(bossHours!)}h，当前待确认'
            : 'BOSS 填报状态待确认',
      BossReportState.unreported => 'BOSS ${status.statusText}',
      BossReportState.recordNeedsReview => status.statusText,
      BossReportState.reported =>
        consistent
            ? 'BOSS 已填 ${WorkTimeCalculator.formatHours(bossHours!)}h'
            : 'BOSS 已填 ${WorkTimeCalculator.formatHours(bossHours)}h，'
                  '与打卡差 ${WorkTimeCalculator.formatHours((punchHours - bossHours).abs())}h',
    };

    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: !needsAttention
              ? LegacyThemeColors.surface(context, Colors.grey[100]!)
              : LegacyThemeColors.panel(context, AppColors.warningLight),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: !needsAttention
                ? LegacyThemeColors.border(context, Colors.grey[300]!)
                : AppColors.warning,
          ),
        ),
        child: Row(
          children: [
            Icon(
              status.state == BossReportState.unknown
                  ? Icons.schedule
                  : needsAttention
                  ? Icons.error_outline
                  : status.state == BossReportState.reported
                  ? Icons.check_circle_outline
                  : Icons.edit_note,
              size: 18,
              color: needsAttention
                  ? AppColors.warningDark
                  : status.state == BossReportState.reported
                  ? Colors.green[600]
                  : LegacyThemeColors.muted(context, Colors.grey[700]!),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                text,
                style: TextStyle(
                  fontSize: 12,
                  color: !needsAttention
                      ? LegacyThemeColors.muted(context, Colors.grey[700]!)
                      : AppColors.warningDark,
                  fontWeight: needsAttention
                      ? FontWeight.w600
                      : FontWeight.normal,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 显示出差/自定义详细设置对话框
  Future<void> _showDetailedDayDialog(String dateStr) async {
    final dayData = _monthlyData[dateStr];
    if (dayData == null) return;

    String currentType = dayData['type'] ?? AppConstants.typeWorkday;
    bool isOvertime = dayData['isOvertime'] ?? false; // ☀️=正常 🌙=加班
    bool isCustomHours = dayData['isCustomHours'] ?? false; // 是否自定义工时(用于出差)
    String customCheckIn = dayData['customCheckIn'] ?? '09:00';
    String customCheckOut = dayData['customCheckOut'] ?? '18:00';
    final teamNo = _teamNo;
    final personNo = _personNo;

    await showDialog(
      context: context,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            final currentRow = _monthlyData[dateStr] ?? dayData;
            final rawCheckIn = currentRow['checkIn'] as String?;
            final rawCheckOut = currentRow['checkOut'] as String?;
            final checkIn = CalendarMarkMerge.effectiveCheckIn(currentRow);
            final checkOut = CalendarMarkMerge.effectiveCheckOut(currentRow);
            final hours = CalendarMarkMerge.effectiveHours(currentRow);
            final hasCorrection = CalendarMarkMerge.hasManualCorrection(
              currentRow,
            );
            final anomaly = _monthlyAnomalies[dateStr];
            final hasCrossDayPunch = currentRow['hasCrossDayPunch'] == true;

            return AlertDialog(
              title: Text(
                '${dateStr.substring(5)} - $currentType'
                '${hasCorrection ? ' · 已纠正' : ''}',
              ),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (anomaly != null) ...[
                      AttendanceAnomalyBanner(
                        anomaly: anomaly,
                        compact: true,
                        onCorrectDuration: () async {
                          Navigator.of(context).pop();
                          await _openDurationCorrection(dateStr);
                        },
                        onDismissAnomaly: () async {
                          Navigator.of(context).pop();
                          await _dismissDayAnomaly(dateStr);
                        },
                      ),
                      const SizedBox(height: 14),
                    ],
                    // 显示打卡时间（只要有任一打卡或已纠正工时均展示，不再因单边缺卡隐藏）
                    if (hours > 0 ||
                        checkIn != null ||
                        checkOut != null ||
                        hasCorrection) ...[
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: LegacyThemeColors.surface(
                            context,
                            Colors.grey[100]!,
                          ),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: LegacyThemeColors.border(
                              context,
                              Colors.grey[300]!,
                            ),
                          ),
                        ),
                        child: Column(
                          children: [
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceAround,
                              children: [
                                Column(
                                  children: [
                                    Icon(
                                      Icons.login,
                                      color: Colors.green[600],
                                      size: 18,
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      '上班',
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: LegacyThemeColors.muted(
                                          context,
                                          Colors.grey,
                                        ),
                                      ),
                                    ),
                                    Text(
                                      checkIn ?? '--:--',
                                      style: TextStyle(
                                        fontSize: 16,
                                        fontWeight: FontWeight.bold,
                                        color: checkIn != null
                                            ? Colors.green[700]
                                            : LegacyThemeColors.muted(
                                                context,
                                                Colors.grey,
                                              ),
                                      ),
                                    ),
                                  ],
                                ),
                                Container(
                                  width: 1,
                                  height: 40,
                                  color: LegacyThemeColors.border(
                                    context,
                                    Colors.grey[300]!,
                                  ),
                                ),
                                Column(
                                  children: [
                                    Icon(
                                      Icons.logout,
                                      color: Colors.orange[600],
                                      size: 18,
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      '下班',
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: LegacyThemeColors.muted(
                                          context,
                                          Colors.grey,
                                        ),
                                      ),
                                    ),
                                    Text(
                                      checkOut ?? '--:--',
                                      style: TextStyle(
                                        fontSize: 16,
                                        fontWeight: FontWeight.bold,
                                        color: checkOut != null
                                            ? Colors.orange[700]
                                            : LegacyThemeColors.muted(
                                                context,
                                                Colors.grey,
                                              ),
                                      ),
                                    ),
                                  ],
                                ),
                                Container(
                                  width: 1,
                                  height: 40,
                                  color: LegacyThemeColors.border(
                                    context,
                                    Colors.grey[300]!,
                                  ),
                                ),
                                Column(
                                  children: [
                                    Icon(
                                      Icons.schedule,
                                      color: Colors.blue[600],
                                      size: 18,
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      '工时',
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: LegacyThemeColors.muted(
                                          context,
                                          Colors.grey,
                                        ),
                                      ),
                                    ),
                                    Text(
                                      '${WorkTimeCalculator.formatHours(hours)}h',
                                      style: TextStyle(
                                        fontSize: 16,
                                        fontWeight: FontWeight.bold,
                                        color: Colors.blue[700],
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                            if (hasCorrection) ...[
                              const SizedBox(height: 8),
                              Text(
                                '原始海康打卡：上班 ${rawCheckIn ?? '未打卡'} · 下班 ${rawCheckOut ?? '未打卡'}',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: LegacyThemeColors.muted(
                                    context,
                                    Colors.grey,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),
                    ],
                    if (anomaly == null) ...[
                      SizedBox(
                        width: double.infinity,
                        child: OutlinedButton.icon(
                          key: ValueKey('monthly-correct-duration-$dateStr'),
                          onPressed: () async {
                            Navigator.of(context).pop();
                            await _openDurationCorrection(dateStr);
                          },
                          icon: const Icon(
                            Icons.edit_calendar_outlined,
                            size: 16,
                          ),
                          label: Text(
                            hasCorrection ? '修改已纠正的上班时长' : '修改这一天上班时长',
                          ),
                        ),
                      ),
                      const SizedBox(height: 14),
                    ],

                    // BOSS 已填工时。格子里只剩一条状态细条，具体数值放这里，
                    // 否则不一致时用户看得见警示却查不到差在哪。
                    ValueListenableBuilder<Map<String, double>>(
                      valueListenable: _bossHoursState,
                      builder: (context, value, child) =>
                          _buildBossHoursRow(dateStr, hours),
                    ),

                    if (hasCrossDayPunch) ...[
                      _buildCrossDayPunchDialogReminder(dayData),
                      const SizedBox(height: 16),
                    ],

                    // 类型选择
                    const Text(
                      '类型:',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      children: AppConstants.allWorkTypes.map((type) {
                        final isSelected = currentType == type;

                        // 判断是否应该禁用此按钮
                        final isDisabled =
                            (type == AppConstants.typeOvertime ||
                                type == AppConstants.typeLeave) &&
                            dayData['type'] == AppConstants.typeRestDay &&
                            (dayData['hours'] == null ||
                                dayData['hours'] == 0.0);

                        Color typeColor;
                        switch (type) {
                          case '工作日':
                            typeColor = Colors.green;
                            break;
                          case '加班日':
                            typeColor = Colors.purple;
                            break;
                          case '出差':
                            typeColor = Colors.amber;
                            break;
                          case '请假':
                            typeColor = Colors.red;
                            break;
                          case '自定义':
                            typeColor = Colors.blue;
                            break;
                          default:
                            typeColor = LegacyThemeColors.muted(
                              context,
                              Colors.grey,
                            );
                            break;
                        }

                        return ChoiceChip(
                          label: Text(
                            type,
                            style: TextStyle(
                              color: isDisabled
                                  ? LegacyThemeColors.muted(
                                      context,
                                      Colors.grey,
                                    ).withValues(alpha: 0.5)
                                  : (isSelected
                                        ? Colors.white
                                        : LegacyThemeColors.text(
                                            context,
                                            Colors.black,
                                          )),
                            ),
                          ),
                          selected: isSelected,
                          backgroundColor: isDisabled
                              ? LegacyThemeColors.muted(
                                  context,
                                  Colors.grey,
                                ).withValues(alpha: 0.1)
                              : typeColor.withValues(alpha: 0.3),
                          selectedColor: typeColor,
                          disabledColor: LegacyThemeColors.muted(
                            context,
                            Colors.grey,
                          ).withValues(alpha: 0.1),
                          onSelected: isDisabled
                              ? null
                              : (selected) {
                                  if (selected) {
                                    HapticUtils.selectionClick(); // 类型选择震动
                                    setDialogState(() {
                                      final previousType = currentType;
                                      currentType = type;

                                      // 如果从非工作日切换到出差/自定义，默认为加班
                                      if ((type ==
                                                  AppConstants
                                                      .typeBusinessTrip ||
                                              type ==
                                                  AppConstants.typeCustom) &&
                                          (previousType ==
                                                  AppConstants.typeRestDay ||
                                              dayData['type'] ==
                                                  AppConstants.typeRestDay)) {
                                        isOvertime = true;
                                      }
                                    });
                                  }
                                },
                        );
                      }).toList(),
                    ),
                    const SizedBox(height: 16),

                    // 出差/自定义的额外控件
                    if (currentType == AppConstants.typeBusinessTrip ||
                        currentType == AppConstants.typeCustom) ...[
                      Row(
                        children: [
                          const Text(
                            '工时类型:',
                            style: TextStyle(fontWeight: FontWeight.bold),
                          ),
                          const Spacer(),
                          ChoiceChip(
                            label: const Text('☀️ 正常'),
                            selected: !isOvertime,
                            onSelected: (selected) {
                              HapticUtils.selectionClick(); // 正常/加班切换震动
                              setDialogState(() {
                                isOvertime = !selected;
                              });
                            },
                          ),
                          const SizedBox(width: 8),
                          ChoiceChip(
                            label: const Text('🌙 加班'),
                            selected: isOvertime,
                            onSelected: (selected) {
                              HapticUtils.selectionClick(); // 正常/加班切换震动
                              setDialogState(() {
                                isOvertime = selected;
                              });
                            },
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),

                      // 出差类型的 工时模式选择 (默认8h / 自定义)
                      if (currentType == AppConstants.typeBusinessTrip) ...[
                        Row(
                          children: [
                            const Text(
                              '工时设置:',
                              style: TextStyle(fontWeight: FontWeight.bold),
                            ),
                            const Spacer(),
                            ChoiceChip(
                              label: const Text('默认 8h'),
                              selected: !isCustomHours,
                              onSelected: (selected) {
                                HapticUtils.selectionClick();
                                setDialogState(() {
                                  isCustomHours = !selected;
                                });
                              },
                            ),
                            const SizedBox(width: 8),
                            ChoiceChip(
                              label: const Text('自定义'),
                              selected: isCustomHours,
                              onSelected: (selected) {
                                HapticUtils.selectionClick();
                                setDialogState(() {
                                  isCustomHours = selected;
                                });
                              },
                            ),
                          ],
                        ),
                        const SizedBox(height: 16),
                      ],
                    ],

                    // 自定义类型 或 (出差且开启自定义) 的时间输入
                    if (currentType == AppConstants.typeCustom ||
                        (currentType == AppConstants.typeBusinessTrip &&
                            isCustomHours)) ...[
                      const Text(
                        '自定义时间:',
                        style: TextStyle(fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 8),
                      TextFormField(
                        decoration: const InputDecoration(
                          labelText: '上班时间',
                          hintText: '08:50 或 0850',
                          border: OutlineInputBorder(),
                        ),
                        initialValue: customCheckIn,
                        onChanged: (value) {
                          customCheckIn = _parseTimeInput(value);
                        },
                      ),
                      const SizedBox(height: 8),
                      TextFormField(
                        decoration: const InputDecoration(
                          labelText: '下班时间',
                          hintText: '18:00 或 1800',
                          border: OutlineInputBorder(),
                        ),
                        initialValue: customCheckOut,
                        onChanged: (value) {
                          customCheckOut = _parseTimeInput(value);
                        },
                      ),
                      const SizedBox(height: 8),
                      Text(
                        '支持格式: 0850, 850, 08:50, 08-50',
                        style: TextStyle(
                          fontSize: 12,
                          color: LegacyThemeColors.muted(context, Colors.grey),
                        ),
                      ),
                    ],

                    AttendancePhotosSection(
                      key: ValueKey('photos-$teamNo-$dateStr'),
                      date: dateStr,
                      dayData: dayData,
                      loadPhotos: (forceRefresh) async {
                        if (personNo == null || teamNo == null) {
                          throw StateError('员工信息尚未就绪');
                        }
                        final attendance = await _monthlyRepository
                            .loadDayPhotos(
                              teamNo: teamNo,
                              personNo: personNo,
                              date: dateStr,
                              forceRefresh: forceRefresh,
                            );
                        // 迟到响应只补同一身份、同一天的照片，不覆盖工时或手动设置。
                        if (mounted &&
                            _teamNo == teamNo &&
                            _personNo == personNo) {
                          final row = _monthlyData[dateStr];
                          row?['checkInPhotoUrl'] = attendance.checkInPhotoUrl;
                          row?['checkOutPhotoUrl'] =
                              attendance.checkOutPhotoUrl;
                        }
                        return attendance;
                      },
                    ),
                  ],
                ),
              ),
              actions: [
                // 取消修改按钮（恢复默认）
                if (CalendarMarkMerge.hasPersistentUserMark(dayData))
                  TextButton.icon(
                    icon: const Icon(Icons.restore, color: Colors.red),
                    label: const Text(
                      '恢复默认',
                      style: TextStyle(color: Colors.red),
                    ),
                    onPressed: () async {
                      HapticUtils.mediumImpact(); // 恢复默认震动
                      await _restoreDefaultType(dateStr);
                      if (!context.mounted) return;
                      Navigator.of(context).pop();
                    },
                  ),
                TextButton(
                  onPressed: () {
                    HapticUtils.lightImpact(); // 取消按钮震动
                    Navigator.of(context).pop();
                  },
                  child: const Text('取消'),
                ),
                ElevatedButton(
                  onPressed: () async {
                    HapticUtils.mediumImpact(); // 保存按钮震动
                    await _saveDaySettings(
                      dateStr,
                      currentType,
                      isOvertime,
                      isCustomHours,
                      customCheckIn,
                      customCheckOut,
                    );
                    if (!context.mounted) return;
                    Navigator.of(context).pop();
                  },
                  child: const Text('保存'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Widget _buildCrossDayPunchDialogReminder(Map<String, dynamic> dayData) {
    final punchTime = dayData['crossDayPunchTime'] as String? ?? '凌晨';
    final cutoffTime = DateHelper.getCrossDayTimeString();

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: LegacyThemeColors.panel(context, Colors.amber[50]!),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.amber[200]!),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.nights_stay, size: 18, color: Colors.amber[800]),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '检测到 $punchTime 的打卡记录，位于 00:00-$cutoffTime 提醒窗口内。海康接口按自然日返回，请手动设置本日工时。',
              style: TextStyle(
                fontSize: 12,
                height: 1.35,
                color: Colors.amber[900],
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 智能解析时间输入 (支持 0850, 850, 08:50, 08-50)
  String _parseTimeInput(String input) {
    // 移除所有非数字字符
    final digits = input.replaceAll(RegExp(r'[^\d]'), '');

    if (digits.isEmpty) return '00:00';

    // 补齐到4位
    String padded = digits.padLeft(4, '0');
    if (padded.length > 4) {
      padded = padded.substring(padded.length - 4);
    }

    // 格式化为 HH:MM
    // 格式化为 HH:MM
    String hourStr = padded.substring(0, 2);
    String minuteStr = padded.substring(2, 4);

    // 严格限制：小时 00-23，分钟 00-59
    int hour = int.parse(hourStr);
    int minute = int.parse(minuteStr);

    if (hour < 0 || hour > 23 || minute < 0 || minute > 59) {
      return ''; // Invalid time, return empty string
    }

    return '${hour.toString().padLeft(2, '0')}:${minute.toString().padLeft(2, '0')}';
  }

  /// 打开指定日期的双模式工时纠正弹层，并在保存后检查华天已填工时是否需要对齐。
  Future<void> _openDurationCorrection(String dateStr) async {
    final teamNo = _teamNo;
    final dayData = _monthlyData[dateStr];
    if (teamNo == null || dayData == null) return;
    final date = DateTime.parse(dateStr);
    final anomalyContext =
        _anomalyContext ??
        await _baselineService.loadContext(
          teamNo: teamNo,
          extraMonthRows: _monthlyData,
        );
    if (!mounted) return;

    final selected = await AttendanceCorrectionDialog.show(
      context: context,
      date: date,
      dayData: dayData,
      anomaly: _monthlyAnomalies[dateStr],
      baseline: anomalyContext.baseline,
    );
    if (selected == null || !mounted) return;

    final MonthlyAttendanceUpdateResult result;
    if (selected.restoreOriginal) {
      result = await _monthlyRepository.clearDurationCorrection(
        teamNo: teamNo,
        selectedMonth: _selectedMonth,
        currentData: _monthlyData,
        holidayPlan: _holidayPlan,
        dateStr: dateStr,
      );
    } else {
      result = await _monthlyRepository.saveDurationCorrection(
        teamNo: teamNo,
        selectedMonth: _selectedMonth,
        currentData: _monthlyData,
        dateStr: dateStr,
        checkIn: selected.checkIn,
        checkOut: selected.checkOut,
        directHours: selected.directHours,
      );
    }
    if (!mounted) return;
    setState(() {
      _monthlyData = result.monthlyData;
      _holidayPlan = result.holidayPlan;
    });
    await _refreshMonthlyAnomalies();
    if (!mounted) return;

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          selected.restoreOriginal ? '已恢复 $dateStr 原始海康打卡' : '已保存 $dateStr 纠正工时',
        ),
      ),
    );

    final updatedRow = _monthlyData[dateStr];
    final newHours = CalendarMarkMerge.effectiveHours(updatedRow);
    if (newHours > 0) {
      final mismatch = await AttendanceCorrectionDialog.checkBossMismatch(
        dateStr: dateStr,
        correctedHours: newHours,
        storage: _storage,
      );
      if (mismatch == null || !mounted) return;
      final action = await AttendanceCorrectionDialog.promptBossAlignment(
        context: context,
        dateStr: dateStr,
        correctedHours: newHours,
        bossHours: mismatch.bossHours,
        canEditRecord: mismatch.canEditRecord,
      );
      if (!mounted || action == null || action == BossAlignmentAction.later) {
        return;
      }
      await widget.onOpenWorkLogAlignment?.call(
        date,
        suggestedHours: newHours,
        openWeb: action == BossAlignmentAction.openBossWeb,
      );
    }
  }

  /// 「确认如实记录」消标。
  Future<void> _dismissDayAnomaly(String dateStr) async {
    final teamNo = _teamNo;
    final dayData = _monthlyData[dateStr];
    if (teamNo == null || dayData == null) return;
    final signature = AttendanceAnomalyDetector.punchSignatureFromRow(dayData);
    final result = await _monthlyRepository.dismissAnomaly(
      teamNo: teamNo,
      selectedMonth: _selectedMonth,
      currentData: _monthlyData,
      dateStr: dateStr,
      punchSignature: signature,
    );
    if (!mounted) return;
    setState(() {
      _monthlyData = result.monthlyData;
      _holidayPlan = result.holidayPlan;
    });
    await _refreshMonthlyAnomalies();
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('已确认 $dateStr 如实记录')));
  }

  /// 保存日期设置
  Future<void> _saveDaySettings(
    String dateStr,
    String type,
    bool isOvertime,
    bool isCustomHours,
    String customCheckIn,
    String customCheckOut,
  ) async {
    final result = await _monthlyRepository.saveDaySettings(
      teamNo: _teamNo!,
      selectedMonth: _selectedMonth,
      currentData: _monthlyData,
      dateStr: dateStr,
      type: type,
      isOvertime: isOvertime,
      isCustomHours: isCustomHours,
      customCheckIn: customCheckIn,
      customCheckOut: customCheckOut,
    );
    if (!mounted) return;
    setState(() {
      _monthlyData = result.monthlyData;
      _holidayPlan = result.holidayPlan;
    });
    unawaited(_refreshMonthlyAnomalies());
  }

  /// 恢复默认类型（从节假日计划）
  Future<void> _restoreDefaultType(String dateStr) async {
    final result = await _monthlyRepository.restoreDefaultType(
      teamNo: _teamNo!,
      selectedMonth: _selectedMonth,
      currentData: _monthlyData,
      holidayPlan: _holidayPlan,
      dateStr: dateStr,
    );
    if (!mounted) return;
    setState(() {
      _monthlyData = result.monthlyData;
      _holidayPlan = result.holidayPlan;
    });
    unawaited(_refreshMonthlyAnomalies());
  }

  /// 月度统计汇总
  Widget _buildMonthlyStats() {
    // 第一部分：6类统计(包含未来)
    int workDayCountAll = 0, overtimeDayCountAll = 0, tripDayCountAll = 0;
    int leaveDayCountAll = 0, customDayCountAll = 0, restDayCountAll = 0;
    double workDayHoursAll = 0.0,
        overtimeDayHoursAll = 0.0,
        tripDayHoursAll = 0.0;
    double leaveDayHoursAll = 0.0, customDayHoursAll = 0.0;

    // 第一部分：6类统计(仅到今天)
    int workDayCount = 0, overtimeDayCount = 0;
    int leaveDayCount = 0, restDayCount = 0;
    double workDayHours = 0.0, overtimeDayHours = 0.0, tripDayHours = 0.0;
    double leaveDayHours = 0.0, customDayHours = 0.0;

    // 第二部分：分类统计
    int customNormalCount = 0, customOvertimeCount = 0;
    int tripNormalCount = 0, tripOvertimeCount = 0;
    double customNormalHours = 0.0, customOvertimeHours = 0.0;
    double tripNormalHours = 0.0, tripOvertimeHours = 0.0;

    final today = DateHelper.getWorkDate();
    final currentMonthKey = DateHelper.formatMonth(_selectedMonth);
    final todayKey = DateHelper.formatMonth(today);
    final isCurrentMonth = currentMonthKey == todayKey;

    _monthlyData.forEach((dateStr, data) {
      final date = DateTime.parse(dateStr);
      final type = data['type'] as String;
      final hours = (data['hours'] as num?)?.toDouble() ?? 0.0;
      final isOvertime = (data['isOvertime'] ?? false) as bool;

      final isFuture = isCurrentMonth && date.isAfter(today);

      // 统计所有(含未来)
      switch (type) {
        case '工作日':
          workDayCountAll++;
          workDayHoursAll = DecimalHours.add(workDayHoursAll, hours);
          break;
        case '加班日':
          overtimeDayCountAll++;
          overtimeDayHoursAll = DecimalHours.add(overtimeDayHoursAll, hours);
          break;
        case '出差':
          tripDayCountAll++;
          tripDayHoursAll = DecimalHours.add(tripDayHoursAll, hours);
          break;
        case '请假':
          leaveDayCountAll++;
          leaveDayHoursAll = DecimalHours.add(leaveDayHoursAll, hours);
          break;
        case '自定义':
          customDayCountAll++;
          customDayHoursAll = DecimalHours.add(customDayHoursAll, hours);
          break;
        case '非工作日':
          restDayCountAll++;
          break;
      }

      // 只统计到今天为止（注意：这里始终包含今日，不受_includeTodayData开关影响）
      // _includeTodayData开关只影响目标进度部分的计算
      if (isFuture) {
        return;
      }

      switch (type) {
        case '工作日':
          workDayCount++;
          workDayHours = DecimalHours.add(workDayHours, hours);
          break;
        case '加班日':
          overtimeDayCount++;
          overtimeDayHours = DecimalHours.add(overtimeDayHours, hours);
          break;
        case '出差':
          tripDayHours = DecimalHours.add(tripDayHours, hours);
          if (isOvertime) {
            tripOvertimeCount++;
            tripOvertimeHours = DecimalHours.add(tripOvertimeHours, hours);
          } else {
            tripNormalCount++;
            tripNormalHours = DecimalHours.add(tripNormalHours, hours);
          }
          break;
        case '请假':
          leaveDayCount++;
          leaveDayHours = DecimalHours.add(leaveDayHours, hours);
          break;
        case '自定义':
          customDayHours = DecimalHours.add(customDayHours, hours);
          if (isOvertime) {
            customOvertimeCount++;
            customOvertimeHours = DecimalHours.add(customOvertimeHours, hours);
          } else {
            customNormalCount++;
            customNormalHours = DecimalHours.add(customNormalHours, hours);
          }
          break;
        case '非工作日':
          restDayCount++;
          break;
      }
    });

    // 第二部分计算
    final totalWorkDays =
        workDayCount + customNormalCount + tripNormalCount + leaveDayCount;
    final totalOvertimeDays =
        overtimeDayCount + customOvertimeCount + tripOvertimeCount;
    final totalRestDays = restDayCount;
    final totalWorkHours = DecimalHours.sum([
      workDayHours,
      customNormalHours,
      tripNormalHours,
    ]);
    final totalOvertimeHours = DecimalHours.sum([
      overtimeDayHours,
      customOvertimeHours,
      tripOvertimeHours,
    ]);

    // 计算整月的总天数(含未来)
    int totalWorkDaysAll = 0;
    int totalOvertimeDaysAll = 0;
    int totalRestDaysAll = 0;

    _monthlyData.forEach((dateStr, data) {
      final type = data['type'] as String;
      final isOvertime = (data['isOvertime'] ?? false) as bool;

      if (type == AppConstants.typeWorkday ||
          type == AppConstants.typeLeave ||
          (type == AppConstants.typeCustom && !isOvertime) ||
          (type == AppConstants.typeBusinessTrip && !isOvertime)) {
        totalWorkDaysAll++;
      } else if (type == AppConstants.typeOvertime ||
          (type == AppConstants.typeCustom && isOvertime) ||
          (type == AppConstants.typeBusinessTrip && isOvertime)) {
        totalOvertimeDaysAll++;
      } else if (type == AppConstants.typeRestDay) {
        totalRestDaysAll++;
      }
    });

    final totalHours = DecimalHours.sum([
      workDayHours,
      overtimeDayHours,
      tripDayHours,
      leaveDayHours,
      customDayHours,
    ]);
    final avgHours = totalWorkDays > 0
        ? DecimalHours.add(totalWorkHours, totalOvertimeHours) / totalWorkDays
        : 0.0;

    // 计算包含今天的统计
    final totalHoursWithToday = DecimalHours.add(
      totalWorkHours,
      totalOvertimeHours,
    );
    final percentageWithToday = totalWorkDays > 0
        ? (totalHoursWithToday / (totalWorkDays * 8.0)) * 100
        : 0.0;

    // 计算排除今天的统计（只在当前月份有效）
    double totalHoursExcludingToday = totalHoursWithToday;
    int totalWorkDaysExcludingToday = totalWorkDays;
    if (isCurrentMonth) {
      final todayStr = DateHelper.formatDate(today);
      final todayData = _monthlyData[todayStr];
      if (todayData != null) {
        final todayType = todayData['type'] as String;
        final todayHours = (todayData['hours'] as num?)?.toDouble() ?? 0.0;
        final todayIsOvertime = (todayData['isOvertime'] ?? false) as bool;

        // 从总工时中减去今天的工时
        if (todayType == AppConstants.typeWorkday ||
            todayType == AppConstants.typeLeave) {
          totalHoursExcludingToday = DecimalHours.add(
            totalHoursExcludingToday,
            -todayHours,
          );
          totalWorkDaysExcludingToday -= 1;
        } else if (todayType == AppConstants.typeOvertime) {
          totalHoursExcludingToday = DecimalHours.add(
            totalHoursExcludingToday,
            -todayHours,
          );
        } else if (todayType == AppConstants.typeCustom && !todayIsOvertime) {
          totalHoursExcludingToday = DecimalHours.add(
            totalHoursExcludingToday,
            -todayHours,
          );
          totalWorkDaysExcludingToday -= 1;
        } else if (todayType == AppConstants.typeCustom && todayIsOvertime) {
          totalHoursExcludingToday = DecimalHours.add(
            totalHoursExcludingToday,
            -todayHours,
          );
        } else if (todayType == AppConstants.typeBusinessTrip &&
            !todayIsOvertime) {
          totalHoursExcludingToday = DecimalHours.add(
            totalHoursExcludingToday,
            -todayHours,
          );
          totalWorkDaysExcludingToday -= 1;
        } else if (todayType == AppConstants.typeBusinessTrip &&
            todayIsOvertime) {
          totalHoursExcludingToday = DecimalHours.add(
            totalHoursExcludingToday,
            -todayHours,
          );
        }
      }
    }
    final percentageExcludingToday = totalWorkDaysExcludingToday > 0
        ? (totalHoursExcludingToday / (totalWorkDaysExcludingToday * 8.0)) * 100
        : 0.0;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '月度统计',
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w600,
                color: Theme.of(context).colorScheme.onSurface,
              ),
            ),
            const Divider(height: 24),

            // 第一部分：6类统计
            const Text(
              '按类型统计',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              children: [
                _buildTypeChip(
                  AppConstants.typeWorkday,
                  workDayCountAll,
                  workDayHoursAll,
                  Colors.green,
                ),
                _buildTypeChip(
                  AppConstants.typeOvertime,
                  overtimeDayCountAll,
                  overtimeDayHoursAll,
                  Colors.purple,
                ),
                _buildTypeChip(
                  AppConstants.typeBusinessTrip,
                  tripDayCountAll,
                  tripDayHoursAll,
                  Colors.amber,
                ),
                _buildTypeChip(
                  AppConstants.typeLeave,
                  leaveDayCountAll,
                  leaveDayHoursAll,
                  Colors.red,
                ),
                _buildTypeChip(
                  AppConstants.typeCustom,
                  customDayCountAll,
                  customDayHoursAll,
                  Colors.blue,
                ),
                _buildTypeChip(
                  '休息',
                  restDayCountAll,
                  0.0,
                  LegacyThemeColors.muted(context, Colors.grey),
                ),
              ],
            ),

            const Divider(height: 24),

            // 第二部分:详细分类
            Row(
              children: [
                const Text(
                  '详细统计',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
                ),
                const SizedBox(width: 8),
                GestureDetector(
                  onTap: () {
                    HapticUtils.lightImpact(); // 帮助图标点击震动
                    showDialog(
                      context: context,
                      builder: (context) => AlertDialog(
                        title: const Text('统计规则说明'),
                        content: const Text(
                          '总工作日包含:\n'
                          '• 工作日\n'
                          '• 自定义-正常\n'
                          '• 出差-正常\n'
                          '• 请假\n\n'
                          '注意:请假虽然是休息日，但在工时计算属于上了0小时的一天，不属于休息日，因此计入工作日天数。\n\n'
                          '总加班日包含:\n'
                          '• 加班日\n'
                          '• 自定义-加班\n'
                          '• 出差-加班',
                        ),
                        actions: [
                          TextButton(
                            onPressed: () {
                              HapticUtils.lightImpact();
                              Navigator.pop(context);
                            },
                            child: const Text('知道了'),
                          ),
                        ],
                      ),
                    );
                  },
                  child: Icon(
                    Icons.help_outline,
                    size: 16,
                    color: LegacyThemeColors.muted(context, Colors.grey[600]!),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                _buildStatColumn(
                  '总工作日',
                  '$totalWorkDays天/$totalWorkDaysAll天\n${WorkTimeCalculator.formatHours(totalWorkHours)}h',
                  Colors.green,
                ),
                _buildStatColumn(
                  '总加班日',
                  '$totalOvertimeDays天/$totalOvertimeDaysAll天\n${WorkTimeCalculator.formatHours(totalOvertimeHours)}h',
                  Colors.purple,
                ),
                _buildStatColumn(
                  '总休息日',
                  '$totalRestDays天/$totalRestDaysAll天',
                  LegacyThemeColors.muted(context, Colors.grey),
                ),
              ],
            ),

            const Divider(height: 24),

            // 汇总统计
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                _buildStatItem(
                  '总工时',
                  WorkTimeCalculator.formatHours(totalHours),
                  '小时',
                  Colors.blue,
                ),
                _buildStatItem(
                  '日均工时',
                  WorkTimeCalculator.formatHours(avgHours),
                  '小时/天',
                  Colors.orange,
                ),
              ],
            ),

            const Divider(height: 32),

            // 第三部分：工时百分比和进度条
            const Text(
              '工时完成度',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 12),

            // 包含今天和排除今天的百分比
            Row(
              children: [
                _buildPercentageCard(
                  isCurrentMonth ? '本月完成率' : '当月完成率',
                  percentageWithToday,
                  isCurrentMonth ? '含今日' : '',
                  totalWorkDays,
                  totalHoursWithToday,
                ),
                if (isCurrentMonth && totalWorkDaysExcludingToday > 0) ...[
                  const SizedBox(width: 10),
                  _buildPercentageCard(
                    '截至昨日',
                    percentageExcludingToday,
                    '不含今日',
                    totalWorkDaysExcludingToday,
                    totalHoursExcludingToday,
                  ),
                ],
              ],
            ),

            // 当月显示：截至今日需完成的目标时长
            if (isCurrentMonth && totalWorkDays > 0)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  '达成$_baseTarget%目标，今日需 ${WorkTimeCalculator.formatHours(totalWorkDays * 8.0 * _baseTarget / 100)}h，截至昨日需 ${WorkTimeCalculator.formatHours(totalWorkDaysExcludingToday * 8.0 * _baseTarget / 100)}h',
                  style: TextStyle(
                    fontSize: 11,
                    color: LegacyThemeColors.muted(context, Colors.grey[600]!),
                  ),
                  textAlign: TextAlign.center,
                ),
              ),

            const SizedBox(height: 16),

            // 多档位进度条
            _buildProgressGoals(
              totalWorkDays,
              totalHoursWithToday,
              isCurrentMonth,
              _monthlyData, // 传入完整数据用于计算总工作日
            ),
          ],
        ),
      ),
    );
  }

  /// 百分比卡片
  Widget _buildPercentageCard(
    String title,
    double percentage,
    String subtitle,
    int days,
    double hours,
  ) {
    final colors = Theme.of(context).colorScheme;
    final targetHours = days * 8; // 100%目标工时
    final achieved = percentage >= _baseTarget;

    return Expanded(
      child: Container(
        decoration: BoxDecoration(
          color: achieved
              ? LegacyThemeColors.panel(context, Colors.green[50]!)
              : LegacyThemeColors.panel(context, Colors.orange[50]!),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: colors.outlineVariant),
        ),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: colors.onSurface,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '${WorkTimeCalculator.formatHours(percentage)}%',
                style: TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.bold,
                  color: achieved ? Colors.green : Colors.orange,
                ),
              ),
              if (subtitle.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  subtitle,
                  style: TextStyle(
                    fontSize: 10,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ],
              const SizedBox(height: 8),
              Text(
                '${WorkTimeCalculator.formatHours(hours)}h / ${WorkTimeCalculator.formatHours(targetHours)}h',
                style: TextStyle(fontSize: 11, color: colors.onSurfaceVariant),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 多档位进度目标
  Widget _buildProgressGoals(
    int totalWorkDaysUpToToday,
    double totalHours,
    bool isCurrentMonth,
    Map<String, dynamic> monthlyData,
  ) {
    // 历史月份不显示目标进度
    if (!isCurrentMonth) {
      return const SizedBox.shrink();
    }

    if (totalWorkDaysUpToToday == 0) {
      return const SizedBox.shrink();
    }

    final today = DateTime.now();
    final todayDateStr = DateFormat('yyyy-MM-dd').format(today);

    // 根据"含今日"开关重新计算工时和工作日数
    double adjustedTotalHours = totalHours;
    int adjustedTotalWorkDays = totalWorkDaysUpToToday;
    bool todayIsWorkDay = false; // 记录今天是否是工作日

    if (isCurrentMonth) {
      final todayData = monthlyData[todayDateStr];
      if (todayData != null) {
        final type = todayData['type'] as String;
        final hours = (todayData['hours'] as num?)?.toDouble() ?? 0.0;
        todayIsWorkDay =
            type == AppConstants.typeWorkday ||
            type == AppConstants.typeLeave ||
            (type == AppConstants.typeCustom &&
                !(todayData['isOvertime'] ?? false)) ||
            (type == AppConstants.typeBusinessTrip &&
                !(todayData['isOvertime'] ?? false));

        // 如果开关关闭，需要排除今日数据
        if (!_includeTodayData && todayIsWorkDay) {
          adjustedTotalHours = DecimalHours.add(adjustedTotalHours, -hours);
          adjustedTotalWorkDays -= 1;
        }
      }
    }

    // 计算整月的总工作日(包括未来)
    int totalWorkDaysInMonth = 0;
    int remainingWorkDays = 0; // 剩余工作日（根据开关决定是否包含今天）

    if (isCurrentMonth) {
      final lastDay = DateTime(
        _selectedMonth.year,
        _selectedMonth.month + 1,
        0,
      );
      for (int day = 1; day <= lastDay.day; day++) {
        final date = DateTime(_selectedMonth.year, _selectedMonth.month, day);
        final dateStr = DateFormat('yyyy-MM-dd').format(date);
        final dayData = monthlyData[dateStr];
        if (dayData != null) {
          final type = dayData['type'] as String;
          final isWorkDay =
              type == AppConstants.typeWorkday ||
              type == AppConstants.typeLeave ||
              (type == AppConstants.typeCustom &&
                  !(dayData['isOvertime'] ?? false)) ||
              (type == AppConstants.typeBusinessTrip &&
                  !(dayData['isOvertime'] ?? false));

          if (isWorkDay) {
            totalWorkDaysInMonth++;
            // 计算剩余工作日（用于计算每日需工作多少小时来达成目标）
            if (_includeTodayData) {
              // 含今日：今日工时已计入，所以剩余工作日=明天及以后
              if (date.day > today.day) {
                remainingWorkDays++;
              }
            } else {
              // 不含今日：今日工时未计入，所以剩余工作日=今天及以后
              if (date.day >= today.day) {
                remainingWorkDays++;
              }
            }
          }
        }
      }
    } else {
      // 历史月份,使用已统计的天数
      totalWorkDaysInMonth = adjustedTotalWorkDays;
      remainingWorkDays = 0;
    }

    final baseHours = totalWorkDaysInMonth * 8;

    // 计算日均工时（使用调整后的数据）
    final avgHoursPerDay = adjustedTotalWorkDays > 0
        ? adjustedTotalHours / adjustedTotalWorkDays
        : 0.0;
    final targetProgress = TargetProgressHelper.buildMonthlyProgress(
      adjustedTotalHours: adjustedTotalHours,
      baseHours: baseHours.toDouble(),
      avgHoursPerDay: avgHoursPerDay,
      remainingWorkDays: remainingWorkDays,
      baseTarget: _baseTarget,
      minTarget: _minTarget,
      pinnedTarget: _pinnedTarget,
    );
    final sortedTargetData = targetProgress.sortedTargetData;
    final highestAchievedTarget = targetProgress.highestAchievedTarget;
    final nextToAchieveTarget = targetProgress.nextToAchieveTarget;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Text(
              '目标进度',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
            ),
            const SizedBox(width: 4),
            // 字体放大时先让这句说明省略，也不能把右侧开关挤出屏幕
            Flexible(
              child: Text(
                '(长按置顶)',
                style: TextStyle(
                  fontSize: 11,
                  color: LegacyThemeColors.muted(context, Colors.grey[500]!),
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const Spacer(),
            // 今日数据开关
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '含今日',
                  style: TextStyle(
                    fontSize: 12,
                    color: LegacyThemeColors.muted(context, Colors.grey[600]!),
                  ),
                ),
                Transform.scale(
                  scale: 0.8,
                  child: Switch(
                    value: _includeTodayData,
                    onChanged: (value) async {
                      await HapticUtils.selectionClick();
                      setState(() {
                        _includeTodayData = value;
                      });
                    },
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 8),
        ...sortedTargetData.map((data) {
          final target = data['target'] as int;
          final targetHours = data['targetHours'] as double;
          final isCompleted = data['isCompleted'] as bool;
          final avgCompleted = data['avgCompleted'] as bool;
          final gapHours = data['gapHours'] as double;
          final dailyNeed = data['dailyNeed'] as double;
          final avgHoursPerDay = data['avgHoursPerDay'] as double;
          final targetAvgHours = data['targetAvgHours'] as double;
          final avgProgress = data['avgProgress'] as double;

          // 判断是否是特殊标记的目标
          final isHighestAchieved = target == highestAchievedTarget;
          final isNextToAchieve = target == nextToAchieveTarget;

          // 基础目标（可配置，默认120%）
          final isBaseTarget = target == _baseTarget;

          // 日均+总进度都完成的折叠显示
          if (isCompleted && avgCompleted) {
            return _buildCollapsedGoal(
              target,
              adjustedTotalHours,
              targetHours,
              isBaseTarget: isBaseTarget,
            );
          }

          // 未完成的展开显示（包括基础目标）
          return _buildExpandedGoal(
            target,
            adjustedTotalHours,
            targetHours,
            gapHours,
            dailyNeed,
            remainingWorkDays,
            isCompleted,
            isBaseTarget,
            avgHoursPerDay,
            targetAvgHours,
            avgProgress,
            adjustedTotalWorkDays,
            isHighestAchieved: isHighestAchieved,
            isNextToAchieve: isNextToAchieve,
          );
        }),
      ],
    );
  }

  /// 折叠的目标显示
  ///
  /// 卡片本体在 [CollapsedTargetGoal]：每日与月度两页要求完全一致，
  /// 各抄一份的结果是同一个渲染 BUG 犯两次。
  Widget _buildCollapsedGoal(
    int target,
    double currentHours,
    double targetHours, {
    bool isBaseTarget = false,
  }) {
    return CollapsedTargetGoal(
      target: target,
      currentHours: currentHours,
      targetHours: targetHours,
      isBaseTarget: isBaseTarget,
      isPinned: _pinnedTarget == target,
      onPinToggle: () => _togglePinnedTarget(target),
    );
  }

  /// 展开的目标显示
  Widget _buildExpandedGoal(
    int target,
    double currentHours,
    double targetHours,
    double gapHours,
    double dailyNeed,
    int remainingDays,
    bool isCompleted,
    bool isBaseTarget,
    double avgHoursPerDay,
    double targetAvgHours,
    double avgProgress,
    int totalWorkDaysUpToToday, {
    bool isHighestAchieved = false,
    bool isNextToAchieve = false,
  }) {
    final progress = currentHours / targetHours;
    final progressPercentage = (progress * 100).clamp(0.0, 100.0);
    final avgProgressPercentage = (avgProgress * 100).clamp(0.0, 100.0);

    Color getProgressColor() {
      if (isCompleted) return Colors.green;
      if (isBaseTarget) return Colors.orange;
      return Colors.blue;
    }

    Color getAvgProgressColor() {
      if (avgProgress >= 1.0) return Colors.green;
      if (isBaseTarget) return Colors.orange;
      return Colors.purple;
    }

    // 特殊标记的边框颜色
    Color? getBorderColor() {
      if (isHighestAchieved) return Colors.green; // 绿色 - 最高达成
      if (isNextToAchieve) return Colors.blue[700]; // 深蓝 - 即将达成
      return null;
    }

    // 特殊标记的标签
    Widget? getSpecialBadge() {
      if (isHighestAchieved) {
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          decoration: BoxDecoration(
            color: Colors.green,
            borderRadius: BorderRadius.circular(99),
          ),
          child: const Text(
            '最高达成',
            style: TextStyle(
              fontSize: 10,
              color: Colors.white,
              fontWeight: FontWeight.bold,
            ),
          ),
        );
      }
      if (isNextToAchieve) {
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          decoration: BoxDecoration(
            color: Colors.blue[700],
            borderRadius: BorderRadius.circular(99),
          ),
          child: const Text(
            '即将达成',
            style: TextStyle(
              fontSize: 10,
              color: Colors.white,
              fontWeight: FontWeight.bold,
            ),
          ),
        );
      }
      return null;
    }

    final isPinned = _pinnedTarget == target;
    final colors = Theme.of(context).colorScheme;

    // 边框颜色优先级：置顶 > 最高达成 > 即将达成
    Color? actualBorderColor() {
      if (isPinned) return Colors.amber;
      return getBorderColor();
    }

    return GestureDetector(
      onLongPress: () async {
        await HapticFeedback.mediumImpact();
        _togglePinnedTarget(target);
      },
      child: Card(
        color: isBaseTarget && !isCompleted
            ? LegacyThemeColors.panel(context, Colors.orange[50]!)
            : LegacyThemeColors.surface(context, Colors.white),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(
            color: actualBorderColor() ?? colors.outlineVariant,
            width: actualBorderColor() != null ? 1.5 : 1,
          ),
        ),
        margin: const EdgeInsets.only(bottom: 8),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // 用 Wrap 而不是 Row + Spacer：
              // 目标名、徽章、工时三者宽度都会随系统字体放大而增长，
              // Row 放不下时会直接溢出把数字切掉（实测 168.00h 被切成 168.0(）。
              // Wrap 在放不下时自动换行，任何字号下都不会崩。
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 8,
                runSpacing: 6,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        isCompleted
                            ? Icons.check_circle
                            : Icons.radio_button_unchecked,
                        color: getProgressColor(),
                        size: 20,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        '$target% 目标',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.bold,
                          color: getProgressColor(),
                        ),
                      ),
                    ],
                  ),
                  // 置顶标签优先显示
                  if (isPinned)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.amber,
                        borderRadius: BorderRadius.circular(99),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: const [
                          Icon(Icons.push_pin, size: 10, color: Colors.white),
                          SizedBox(width: 2),
                          Text(
                            '置顶',
                            style: TextStyle(
                              fontSize: 10,
                              color: Colors.white,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ],
                      ),
                    ),
                  // 特殊标记标签(置顶时不显示)
                  if (!isPinned && getSpecialBadge() != null)
                    getSpecialBadge()!,
                  if (!isPinned && isBaseTarget && getSpecialBadge() == null)
                    Container(
                      margin: const EdgeInsets.only(left: 0),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.orange,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: const Text(
                        '完成率基准',
                        style: TextStyle(fontSize: 10, color: Colors.white),
                      ),
                    ),
                  Text(
                    '${WorkTimeCalculator.formatHours(currentHours)} / ${WorkTimeCalculator.formatHours(targetHours)}h',
                    style: TextStyle(
                      fontSize: 12,
                      color: LegacyThemeColors.muted(
                        context,
                        Colors.grey[700]!,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),

              // 总进度条
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Text(
                        '总进度',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(width: 8),
                      // 字体放大时让数值换行而不是撑爆整行
                      Flexible(
                        child: Text(
                          '${WorkTimeCalculator.formatHours(progressPercentage)}%',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                            color: getProgressColor(),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  LinearProgressIndicator(
                    value: progress.clamp(0.0, 1.0),
                    backgroundColor: LegacyThemeColors.inset(
                      context,
                      Colors.grey[200]!,
                    ),
                    valueColor: AlwaysStoppedAnimation<Color>(
                      getProgressColor(),
                    ),
                    minHeight: 6,
                  ),
                ],
              ),

              const SizedBox(height: 8),

              // 平均进度条
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Text(
                        '日均进度',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(width: 8),
                      // 这行最长（含百分比和每天小时数），字体放大时最先撑爆
                      Flexible(
                        child: Text(
                          '${WorkTimeCalculator.formatHours(avgProgressPercentage)}% (${WorkTimeCalculator.formatHours(avgHoursPerDay)}h/天)',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                            color: getAvgProgressColor(),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  LinearProgressIndicator(
                    value: avgProgress.clamp(0.0, 1.0),
                    backgroundColor: LegacyThemeColors.inset(
                      context,
                      Colors.grey[200]!,
                    ),
                    valueColor: AlwaysStoppedAnimation<Color>(
                      getAvgProgressColor(),
                    ),
                    minHeight: 6,
                  ),
                ],
              ),

              const SizedBox(height: 8),

              // 提示信息
              Text(
                remainingDays > 0
                    ? '还需 ${WorkTimeCalculator.formatHours(gapHours)}h，每天需上 ${WorkTimeCalculator.formatHours(dailyNeed)}h'
                    : '还需 ${WorkTimeCalculator.formatHours(gapHours)}h (本月已无工作日)',
                style: TextStyle(
                  fontSize: 11,
                  color: LegacyThemeColors.muted(context, Colors.grey[600]!),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 类型芯片
  Widget _buildTypeChip(String label, int count, double hours, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: color.withValues(alpha: 0.3)),
      ),
      child: Text(
        '$label: $count天 ${hours > 0 ? "${WorkTimeCalculator.formatHours(hours)}h" : ""}',
        style: TextStyle(fontSize: 12, color: color.withValues(alpha: 0.9)),
      ),
    );
  }

  /// 统计列
  Widget _buildStatColumn(String label, String value, Color color) {
    return Column(
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: 12,
            color: LegacyThemeColors.muted(context, Colors.grey[600]!),
          ),
        ),
        const SizedBox(height: 4),
        Text(
          value,
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.bold,
            color: color,
          ),
          textAlign: TextAlign.center,
        ),
      ],
    );
  }

  /// 统计项
  Widget _buildStatItem(String label, String value, String unit, Color color) {
    return Column(
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: 12,
            color: LegacyThemeColors.muted(context, Colors.grey[600]!),
          ),
        ),
        const SizedBox(height: 8),
        // 这些统计项并排放在 spaceAround 的行里，各自宽度有限，
        // 字体放大时数值会顶出去，整体缩放比裁切好
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                value,
                style: TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.bold,
                  color: color,
                ),
              ),
              const SizedBox(width: 4),
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: Text(
                  unit,
                  style: TextStyle(
                    fontSize: 12,
                    color: LegacyThemeColors.muted(context, Colors.grey[600]!),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
