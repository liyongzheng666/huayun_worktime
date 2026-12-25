import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:intl/date_symbol_data_local.dart';
import '../core/constants/constants.dart';
import '../core/theme/legacy_theme_colors.dart';
import '../models/attendance_anomaly.dart';
import '../services/attendance_baseline_service.dart';
import '../services/daily_attendance_repository.dart';
import '../services/platform_capabilities.dart';
import '../services/today_wrap_up_service.dart';
import '../models/today_wrap_up.dart';
import '../utils/attendance_anomaly_detector.dart';
import '../widgets/attendance_anomaly_banner.dart';
import '../widgets/attendance_correction_dialog.dart';
import '../widgets/ios_workbench.dart';
import '../utils/workbench_month_hours.dart';
import '../services/storage_service.dart';
import '../services/token_expired_service.dart';
import '../utils/work_time_calculator.dart';
import '../widgets/collapsed_target_goal.dart';
import '../utils/haptic_utils.dart';
import '../utils/calendar_mark_merge.dart';
import '../utils/date_helper.dart';
import '../utils/smart_day_type_helper.dart';
import '../utils/target_progress_helper.dart';
import '../widgets/home_button.dart';
import '../widgets/percentage_pill.dart';
import '../widgets/haptic_refresh_indicator.dart';
import '../widgets/pull_refresh_guide.dart';
import 'feature_guide_page.dart';
import '../widgets/attendance_photo_dialog.dart';

class DailyHoursScreen extends StatefulWidget {
  final bool autoLoad;
  final bool isActive;
  final DailyAttendanceRepository? dailyRepository;
  final TodayWrapUpService? todayWrapUpService;
  final DateTime Function()? wrapUpClock;
  final Future<void> Function(TodayWrapUpAction action, DateTime date)?
  onWrapUpAction;
  final Future<void> Function(
    DateTime date, {
    double? suggestedHours,
    bool openWeb,
  })?
  onOpenWorkLogAlignment;

  const DailyHoursScreen({
    super.key,
    this.autoLoad = true,
    this.isActive = true,
    this.dailyRepository,
    this.todayWrapUpService,
    this.wrapUpClock,
    this.onWrapUpAction,
    this.onOpenWorkLogAlignment,
  });

  @override
  DailyHoursScreenState createState() => DailyHoursScreenState();
}

class DailyHoursScreenState extends State<DailyHoursScreen>
    with WidgetsBindingObserver {
  final StorageService _storage = StorageService();
  late final DailyAttendanceRepository _dailyRepository;
  late final TodayWrapUpService _wrapUpService;
  late final AttendanceBaselineService _baselineService;
  TodayWrapUpData? _wrapUpData;
  AttendanceAnomalyContext? _anomalyContext;
  double? _monthHours;
  bool _wrapUpLoading = false;
  bool _wrapUpError = false;
  bool _wrapUpActionRunning = false;
  bool _attendanceFailed = false;
  int _dailyLoadSeq = 0;
  int _wrapUpLoadSeq = 0;
  Timer? _wrapUpExpiryTimer;

  DateTime get _wrapUpNow => widget.wrapUpClock?.call() ?? DateTime.now();
  bool _isWrapUpToday(DateTime date) =>
      DateHelper.isWorkToday(date, now: _wrapUpNow);
  DateTime _selectedDate = DateHelper.getWorkDate();
  Map<String, dynamic>? _dayData;
  Map<String, dynamic>? _attendanceData;
  bool _isLoading = false;
  String? _teamNo;
  Map<String, String> _holidayPlan = {}; // 节假日计划
  bool _useCheckInTime = true; // 默认使用打卡时间计算
  int? _pinnedTarget; // 置顶的目标
  int _baseTarget = 120; // 基础目标百分比
  /// 目标进度列表的起点，可在设置里调整
  int _minTarget = AppConstants.defaultMinTarget;
  bool _showOnboarding = false; // 是否显示新手引导
  bool _completingOnboarding = false;
  int _onboardingCheckSeq = 0;

  @override
  void initState() {
    super.initState();
    _dailyRepository =
        widget.dailyRepository ?? DailyAttendanceRepository(storage: _storage);
    _wrapUpService = widget.todayWrapUpService ?? TodayWrapUpService();
    _baselineService = AttendanceBaselineService(storage: _storage);
    WidgetsBinding.instance.addObserver(this);
    initializeDateFormatting('zh_CN', null);
    _loadPinnedTarget();
    if (widget.autoLoad) {
      _loadDailyData();
    } else {
      unawaited(_warmUpFromLocalCache());
    }
    _checkAndShowOnboarding(); // 检查新手引导
  }

  /// 冷启动预热：只读本地缓存先渲染首帧，绝不触发网络或影响正式启动流程。
  Future<void> _warmUpFromLocalCache() async {
    if (_dailyLoadSeq > 0 || _dayData != null || _attendanceData != null) {
      return;
    }
    final date = _selectedDate;
    try {
      final teamNo = await _storage.loadTeamNo();
      if (!mounted ||
          teamNo == null ||
          _dailyLoadSeq > 0 ||
          _dayData != null ||
          _attendanceData != null) {
        return;
      }
      final monthKey = DateHelper.formatMonth(date);
      final dateKey = DateHelper.formatDate(date);
      final monthlyData = await _storage.loadMonthlyData(teamNo, monthKey);
      if (monthlyData == null) return;
      final marks = await _storage.loadCalendarMarks(teamNo);
      var row = monthlyData[dateKey];
      final mark = marks[dateKey];
      if (mark != null) {
        row = CalendarMarkMerge.applyMark(row ?? const {}, mark);
      }
      if (row == null) return;

      final monthHours = WorkbenchMonthHours.calculate(
        date: date,
        cached: monthlyData,
        marks: marks,
      );
      final cachedWrapUp =
          PlatformCapabilities.supportsTodayWrapUp && _isWrapUpToday(date)
          ? await _wrapUpService.loadCached(date)
          : null;
      if (!mounted ||
          _dailyLoadSeq > 0 ||
          _dayData != null ||
          _attendanceData != null ||
          !DateHelper.isSameDay(date, _selectedDate)) {
        return;
      }
      final cachedHours = (row['hours'] as num?)?.toDouble();
      final status = SmartDayTypeHelper.parseDataSourceStatus(
        row[SmartDayTypeHelper.dataSourceStatusKey],
      );
      final confirmed =
          row['isManual'] == true ||
          CalendarMarkMerge.hasManualCorrection(row) ||
          status == DayDataSourceStatus.apiConfirmed;
      if (!confirmed && cachedHours == null) return;
      final anomalyContext = await _baselineService.loadContext(
        teamNo: teamNo,
        referenceDate: _wrapUpNow,
      );
      if (!mounted ||
          _dailyLoadSeq > 0 ||
          _dayData != null ||
          _attendanceData != null ||
          !DateHelper.isSameDay(date, _selectedDate)) {
        return;
      }

      setState(() {
        _teamNo = teamNo;
        _anomalyContext = anomalyContext;
        _dayData = Map<String, dynamic>.from(row!);
        _attendanceData = {
          'checkInTime': row['checkIn'],
          'checkOutTime': row['checkOut'],
          'hours': cachedHours ?? 0.0,
          'checkInPhotoUrl': row['checkInPhotoUrl'],
          'checkOutPhotoUrl': row['checkOutPhotoUrl'],
          'hasCrossDayPunch': row['hasCrossDayPunch'] == true,
          'crossDayPunchTime': row['crossDayPunchTime'],
        };
        _attendanceFailed = false;
        if (monthHours != null) _monthHours = monthHours;
        if (cachedWrapUp != null && _wrapUpData == null) {
          _wrapUpData = cachedWrapUp;
        }
      });
    } catch (_) {
      // 预热失败不影响后续正式启动刷新。
    }
  }

  @override
  void dispose() {
    _wrapUpExpiryTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant DailyHoursScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isActive && !oldWidget.isActive) {
      unawaited(_checkAndShowOnboarding());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && widget.isActive) {
      _loadDailyData();
    }
  }

  /// 检查并显示新手引导
  Future<void> _checkAndShowOnboarding() async {
    final seq = ++_onboardingCheckSeq;
    final completed = await _storage.loadOnboardingCompleted();
    if (!mounted || seq != _onboardingCheckSeq) return;
    if (completed) {
      setState(() => _showOnboarding = false);
    } else {
      // 延迟显示，让用户先看到页面内容
      await Future.delayed(const Duration(milliseconds: 500));
      if (mounted && seq == _onboardingCheckSeq) {
        setState(() {
          _showOnboarding = true;
        });
      }
    }
  }

  /// 显示新手引导(供外部调用)
  void showOnboarding() {
    if (!mounted || _completingOnboarding) return;
    ++_onboardingCheckSeq;
    setState(() {
      _showOnboarding = true;
    });
  }

  /// 完成新手引导
  Future<void> _completeOnboarding({bool showCongratulations = false}) async {
    if (!_showOnboarding || _completingOnboarding || !widget.isActive) return;
    _completingOnboarding = true;
    ++_onboardingCheckSeq;
    setState(() {
      _showOnboarding = false;
    });
    try {
      await _storage.saveOnboardingCompleted(true);
      // 跳过只收起提示；庆祝只属于本次成功的主动下拉，不覆盖其它页面或弹窗。
      if (!mounted ||
          !showCongratulations ||
          !widget.isActive ||
          ModalRoute.of(context)?.isCurrent != true) {
        return;
      }
      final showFeatures = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => _CongratulationsDialog(
          onContinue: () => Navigator.of(dialogContext).pop(true),
        ),
      );
      if (!mounted ||
          !widget.isActive ||
          showFeatures != true ||
          ModalRoute.of(context)?.isCurrent != true) {
        return;
      }
      await Navigator.of(
        context,
      ).push<void>(MaterialPageRoute(builder: (_) => const FeatureGuidePage()));
    } catch (_) {
      if (mounted) {
        setState(() => _showOnboarding = true);
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('引导状态保存失败，请重试')));
      }
    } finally {
      _completingOnboarding = false;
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

  /// 公开方法:从其他页面切换回来时刷新数据
  Future<void> refreshData() async {
    // 重新加载所有数据（包括手动标记），确保与月度页面的修改同步
    await _loadDailyData();
  }

  DateTime get selectedDate => _selectedDate;

  /// 返回已确认的当前日期考勤快照，供月度页切页时零网络同步。
  ({DateTime date, Map<String, dynamic> attendanceData})?
  get confirmedDaySnapshot {
    final attendance = _attendanceData;
    if (_attendanceFailed || attendance == null) return null;
    return (
      date: _selectedDate,
      attendanceData: Map<String, dynamic>.from(attendance),
    );
  }

  /// 加载每日数据
  Future<void> _loadDailyData({bool fromPullRefresh = false}) async {
    final completeOnRefresh = fromPullRefresh && _showOnboarding;
    final onboardingSeq = _onboardingCheckSeq;
    final date = _selectedDate;
    final seq = ++_dailyLoadSeq;
    ++_wrapUpLoadSeq;
    _wrapUpExpiryTimer?.cancel();
    _scheduleWrapUpExpiry();
    setState(() => _isLoading = true);

    try {
      final result = await _dailyRepository.load(date);
      if (!mounted || seq != _dailyLoadSeq) return;

      _pinnedTarget = result.pinnedTarget;
      _baseTarget = result.baseTarget;
      _minTarget = result.minTarget;
      _teamNo = result.teamNo;
      _holidayPlan = result.holidayPlan;
      _dayData = result.dayData.isEmpty ? null : result.dayData;
      _attendanceData = result.attendanceData;
      _attendanceFailed = result.attendanceData == null;
      _anomalyContext = await _baselineService.loadContext(
        teamNo: _teamNo,
        referenceDate: _wrapUpNow,
      );
      if (!mounted || seq != _dailyLoadSeq) return;

      if (result.status == DailyAttendanceLoadStatus.missingToken) {
        await TokenExpiredService.handleTokenExpired(context);
        return;
      }

      // 如果正在显示引导且是用户主动下拉刷新，完成引导
      if (completeOnRefresh &&
          onboardingSeq == _onboardingCheckSeq &&
          _showOnboarding &&
          widget.isActive &&
          ModalRoute.of(context)?.isCurrent == true &&
          result.status == DailyAttendanceLoadStatus.loaded &&
          result.attendanceData != null) {
        unawaited(_completeOnboarding(showCongratulations: true));
      }
    } catch (e) {
      if (!mounted || seq != _dailyLoadSeq) return;
      _attendanceFailed = true;
      if (mounted && TokenExpiredService.isTokenExpiredError(e)) {
        await TokenExpiredService.handleTokenExpired(context);
      } else if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '刷新失败: ${e.toString().replaceAll('Exception: ', '')}',
            ),
          ),
        );
      }
    } finally {
      if (mounted && seq == _dailyLoadSeq) {
        setState(() => _isLoading = false);
        if (PlatformCapabilities.supportsTodayWrapUp && _isWrapUpToday(date)) {
          unawaited(_refreshWrapUp(date));
          unawaited(refreshMonthCache());
        }
      }
    }
  }

  /// 月度页完成刷新后只复读缓存，不另发整月网络查询。
  Future<void> refreshMonthCache() async {
    if (!PlatformCapabilities.supportsTodayWrapUp) return;
    final date = _selectedDate;
    final team = _teamNo;
    double? hours;
    try {
      if (team != null) {
        hours = WorkbenchMonthHours.calculate(
          date: date,
          cached: await _storage.loadMonthlyData(
            team,
            DateHelper.formatMonth(date),
          ),
          marks: await _storage.loadCalendarMarks(team),
        );
      }
    } catch (_) {
      // 缓存尚不可用时显示破折号，不拿零冒充累计值。
    }
    if (!mounted ||
        !DateHelper.isSameDay(date, _selectedDate) ||
        team != _teamNo) {
      return;
    }
    final anomalyContext = await _baselineService.loadContext(
      teamNo: team,
      referenceDate: _wrapUpNow,
    );
    if (!mounted ||
        !DateHelper.isSameDay(date, _selectedDate) ||
        team != _teamNo) {
      return;
    }
    setState(() {
      _monthHours = hours;
      _anomalyContext = anomalyContext;
    });
  }

  Future<void> _selectWorkbenchDate(DateTime date) async {
    if (_wrapUpActionRunning ||
        DateHelper.isSameDay(date, _selectedDate) ||
        DateHelper.getWorkDate(
          now: date,
        ).isAfter(DateHelper.getWorkDate(now: _wrapUpNow))) {
      return;
    }
    setState(() {
      _selectedDate = date;
      _dayData = null;
      _attendanceData = null;
      _monthHours = null;
    });
    await _loadDailyData();
  }

  /// 先展示本地素材，再单独核对当天 BOSS；不让网页查询阻塞工时页面。
  Future<void> _refreshWrapUp(DateTime date) async {
    final seq = ++_wrapUpLoadSeq;
    bool isCurrent() =>
        mounted &&
        seq == _wrapUpLoadSeq &&
        DateHelper.isSameDay(date, _selectedDate) &&
        _isWrapUpToday(date);
    if (!isCurrent()) return;
    setState(() {
      _wrapUpLoading = true;
      _wrapUpError = false;
    });
    try {
      final cached = await _wrapUpService.loadCached(date);
      if (!isCurrent()) return;
      setState(() => _wrapUpData = cached);
      final current = await _wrapUpService.load(date);
      if (!isCurrent()) return;
      setState(() => _wrapUpData = current);
      _scheduleWrapUpExpiry();
    } catch (_) {
      if (isCurrent()) {
        setState(() {
          _wrapUpData = null;
          _wrapUpError = true;
        });
      }
    } finally {
      if (isCurrent()) setState(() => _wrapUpLoading = false);
    }
  }

  /// 到期后主动显示待确认；跨午夜隐藏昨日卡片，保留用户正在查看的日期。
  void _scheduleWrapUpExpiry() {
    _wrapUpExpiryTimer?.cancel();
    if (!mounted ||
        !PlatformCapabilities.supportsTodayWrapUp ||
        !_isWrapUpToday(_selectedDate)) {
      return;
    }
    final now = _wrapUpNow;
    var deadline = DateTime(now.year, now.month, now.day + 1);
    final checkedAt = _wrapUpData?.checkedAt;
    if (checkedAt != null) {
      final expiry = checkedAt.add(TodayWrapUpData.freshness);
      if (expiry.isAfter(now) && expiry.isBefore(deadline)) deadline = expiry;
    }
    _wrapUpExpiryTimer = Timer(deadline.difference(now), () {
      if (!mounted) return;
      setState(() {});
      _scheduleWrapUpExpiry();
    });
  }

  Future<void> _handleWrapUpAction(TodayWrapUpAction action) async {
    if (_wrapUpActionRunning || _wrapUpLoading) return;
    final date = _selectedDate;
    if (!_isWrapUpToday(date)) return;
    setState(() => _wrapUpActionRunning = true);
    try {
      switch (action) {
        case TodayWrapUpAction.refresh:
          await _loadDailyData();
        case TodayWrapUpAction.checkAttendance:
          await _showEditDialog();
        case TodayWrapUpAction.importCsv:
        case TodayWrapUpAction.loginBoss:
        case TodayWrapUpAction.reviewLog:
        case TodayWrapUpAction.viewLog:
          await widget.onWrapUpAction?.call(action, date);
          if (mounted) await _loadDailyData();
      }
    } finally {
      if (mounted) setState(() => _wrapUpActionRunning = false);
    }
  }

  /// 计算工时（统一委托给 CalendarMarkMerge，确保与月度/日志口径一致）
  double _calculateHours() {
    return CalendarMarkMerge.effectiveHours(
      _dayData,
      attendanceData: _attendanceData,
    );
  }

  AttendanceAnomaly? get _currentAnomaly {
    final context = _anomalyContext;
    final dayData = _dayData;
    if (context == null || dayData == null) return null;
    return AttendanceAnomalyDetector.detectDay(
      dateStr: DateHelper.formatDate(_selectedDate),
      dayData: dayData,
      attendanceData: _attendanceData,
      baseline: context.baseline,
      settings: context.settings,
      now: _wrapUpNow,
    );
  }

  /// 打开双模式「修改上班时长」弹层，并在保存后检查华天已填工时是否需要对齐。
  Future<void> _showDurationCorrectionDialog() async {
    final anomalyContext =
        _anomalyContext ??
        await _baselineService.loadContext(
          teamNo: _teamNo,
          referenceDate: _wrapUpNow,
        );
    if (!mounted) return;
    final selected = await AttendanceCorrectionDialog.show(
      context: context,
      date: _selectedDate,
      dayData: _dayData,
      attendanceData: _attendanceData,
      anomaly: _currentAnomaly,
      baseline: anomalyContext.baseline,
      now: _wrapUpNow,
    );
    if (selected == null || !mounted) return;

    DailyMarkMutationResult? mutation;
    if (selected.restoreOriginal) {
      mutation = await _dailyRepository.clearDurationCorrection(
        selectedDate: _selectedDate,
        currentData: _dayData ?? <String, dynamic>{},
        holidayPlan: _holidayPlan,
        attendanceData: _attendanceData,
        teamNo: _teamNo,
      );
    } else {
      mutation = await _dailyRepository.saveDurationCorrection(
        selectedDate: _selectedDate,
        currentData: _dayData ?? <String, dynamic>{},
        attendanceData: _attendanceData,
        checkIn: selected.checkIn,
        checkOut: selected.checkOut,
        directHours: selected.directHours,
        teamNo: _teamNo,
      );
    }
    if (mutation == null || !mounted) return;

    setState(() {
      _teamNo = mutation!.teamNo;
      _dayData = mutation.dayData;
      _anomalyContext = anomalyContext;
    });
    await refreshMonthCache();
    if (!mounted) return;

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(selected.restoreOriginal ? '已恢复按原始海康打卡计算' : '已保存纠正工时'),
      ),
    );

    final newHours = _calculateHours();
    if (newHours > 0) {
      await _promptBossAlignmentIfNeeded(_selectedDate, newHours);
    }
  }

  /// 「确认如实记录」消标。
  Future<void> _dismissCurrentAnomaly() async {
    final dayData = _dayData;
    if (dayData == null) return;
    final signature = AttendanceAnomalyDetector.punchSignatureFromRow(
      dayData,
      attendanceData: _attendanceData,
    );
    final mutation = await _dailyRepository.dismissAnomaly(
      selectedDate: _selectedDate,
      currentData: dayData,
      punchSignature: signature,
      teamNo: _teamNo,
    );
    if (mutation == null || !mounted) return;
    setState(() {
      _teamNo = mutation.teamNo;
      _dayData = mutation.dayData;
    });
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('已确认如实记录，取消问题标记')));
  }

  Future<void> _promptBossAlignmentIfNeeded(
    DateTime date,
    double correctedHours,
  ) async {
    final dateStr = DateHelper.formatDate(date);
    final mismatch = await AttendanceCorrectionDialog.checkBossMismatch(
      dateStr: dateStr,
      correctedHours: correctedHours,
      storage: _storage,
    );
    if (mismatch == null || !mounted) return;
    final action = await AttendanceCorrectionDialog.promptBossAlignment(
      context: context,
      dateStr: dateStr,
      correctedHours: correctedHours,
      bossHours: mismatch.bossHours,
      canEditRecord: mismatch.canEditRecord,
    );
    if (!mounted || action == null || action == BossAlignmentAction.later) {
      return;
    }
    await widget.onOpenWorkLogAlignment?.call(
      date,
      suggestedHours: correctedHours,
      openWeb: action == BossAlignmentAction.openBossWeb,
    );
  }

  /// 根据当前手机时间计算工时(用于目标进度开关关闭时)
  double _calculateCurrentHoursFromNow(String checkIn) {
    // 提交日报的确认框也要按当前时间算工时，两处必须算得一样，
    // 因此逻辑收在 WorkTimeCalculator 里，这里只做「取不到当 0」的收尾
    return WorkTimeCalculator.hoursFromCheckInToNow(checkIn) ?? 0.0;
  }

  /// 选择日期
  Future<void> _selectDate() async {
    HapticUtils.lightImpact(); // 打开日期选择器时震动
    final picked = await showDatePicker(
      context: context,
      initialDate: _selectedDate,
      firstDate: AppConstants.earliestDate,
      lastDate: DateTime.now(),
      locale: const Locale('zh', 'CN'),
    );

    if (picked != null && picked != _selectedDate) {
      HapticUtils.selectionClick(); // 选择了新日期时震动
      setState(() {
        _selectedDate = picked;
        _dayData = null;
        _attendanceData = null;
      });
      await _loadDailyData();
    }
  }

  /// 修改类型/工时
  Future<void> _showEditDialog() async {
    final type = _dayData?['type'] ?? AppConstants.typeWorkday;

    // 没有打卡的休息日不能改为请假/加班/工作
    final hasAttendance = _attendanceData?['checkInTime'] != null;
    final isRest = type == AppConstants.typeRestDay || type == '休息';
    final isManual = _dayData?['isManual'] ?? false;

    await showDialog(
      context: context,
      builder: (_) => _EditDayDialog(
        date: _selectedDate,
        initialData: _dayData,
        attendanceData: _attendanceData,
        canModify: !(isRest && !hasAttendance),
        onSave: (newData) async {
          final result = await _dailyRepository.saveManualMark(
            selectedDate: _selectedDate,
            markData: newData,
            teamNo: _teamNo,
          );
          if (result == null || !mounted) return;

          setState(() {
            _teamNo = result.teamNo;
            _dayData = result.dayData;
          });
          await refreshMonthCache();
          if (!mounted) return;

          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('保存成功')));
        },
        onRestore: isManual
            ? () async {
                final result = await _dailyRepository.restoreDefaultMark(
                  selectedDate: _selectedDate,
                  currentData: _dayData ?? <String, dynamic>{},
                  holidayPlan: _holidayPlan,
                  attendanceData: _attendanceData,
                  teamNo: _teamNo,
                );
                if (result == null || !mounted) return;

                setState(() {
                  _teamNo = result.teamNo;
                  _dayData = result.dayData;
                });
                await refreshMonthCache();
                if (!mounted) return;

                final defaultType = result.dayData['type'] as String? ?? '';
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('已恢复为默认类型: $defaultType')),
                );
              }
            : null,
      ),
    );
  }

  /// 只展示入口，不同时下载两张缩略图；与月度页共用按需弹层和缓存。
  void _showPhotoDialog() {
    final checkInPhotoUrl = _attendanceData?['checkInPhotoUrl'] as String?;
    final checkOutPhotoUrl = _attendanceData?['checkOutPhotoUrl'] as String?;
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('打卡照片'),
        content: Row(
          children: [
            if (checkInPhotoUrl != null)
              Expanded(child: _buildPhotoWidget(checkInPhotoUrl, 'checkIn')),
            if (checkOutPhotoUrl != null)
              Expanded(child: _buildPhotoWidget(checkOutPhotoUrl, 'checkOut')),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Widget _buildPhotoWidget(String photoUrl, String label) {
    final title = label == 'checkIn' ? '上班照片' : '下班照片';
    return TextButton(
      style: TextButton.styleFrom(textStyle: const TextStyle(fontSize: 12)),
      onPressed: () => showDialog<void>(
        context: context,
        builder: (_) => AttendancePhotoDialog(photoUrl: photoUrl, title: title),
      ),
      child: Text(title),
    );
  }

  @override
  Widget build(BuildContext context) {
    final hours = _calculateHours();
    final type = _dayData?['type'] ?? AppConstants.typeWorkday;
    final effCheckIn = CalendarMarkMerge.effectiveCheckIn(
      _dayData,
      attendanceData: _attendanceData,
    );
    final effCheckOut = CalendarMarkMerge.effectiveCheckOut(
      _dayData,
      attendanceData: _attendanceData,
    );
    final hasCorrection = CalendarMarkMerge.hasManualCorrection(_dayData);
    final anomaly = _currentAnomaly;
    final useWorkbench =
        PlatformCapabilities.supportsTodayWrapUp &&
        _isWrapUpToday(_selectedDate);
    final currentWrapUp =
        _wrapUpData != null &&
            DateHelper.isSameDay(_wrapUpData!.date, _selectedDate)
        ? _wrapUpData
        : null;
    final summary = currentWrapUp == null
        ? null
        : TodayWrapUpSummary.compose(
            date: _selectedDate,
            data: currentWrapUp,
            attendanceData: _attendanceData,
            dayType: type,
            effectiveHours: hours,
            attendanceFailed: _attendanceFailed,
            now: _wrapUpNow,
            anomaly: anomaly,
            hasManualCorrection: hasCorrection,
          );

    return Stack(
      children: [
        Scaffold(
          appBar: useWorkbench
              ? null
              : AppBar(
                  title: const Text('每日工时'),
                  actions: [
                    IconButton(
                      icon: const Icon(Icons.refresh),
                      onPressed: _isLoading
                          ? null
                          : () async {
                              await HapticUtils.lightImpact();
                              _loadDailyData();
                            },
                      tooltip: '刷新',
                    ),
                  ],
                ),
          body: useWorkbench
              ? HapticRefreshIndicator(
                  onRefresh: () => _loadDailyData(fromPullRefresh: true),
                  child: IosWorkbench(
                    selectedDate: _selectedDate,
                    clock: widget.wrapUpClock,
                    hours: hours,
                    monthHours: _monthHours,
                    attendanceData: _attendanceData,
                    effectiveCheckIn: effCheckIn,
                    effectiveCheckOut: effCheckOut,
                    hasManualCorrection: hasCorrection,
                    anomaly: anomaly,
                    attendanceFailed: _attendanceFailed,
                    dayType: type,
                    summary: summary,
                    entry: currentWrapUp?.entry,
                    isRefreshing:
                        _isLoading || _wrapUpLoading || _wrapUpActionRunning,
                    loadFailed: _wrapUpError,
                    updatedAt: currentWrapUp?.checkedAt,
                    onRefresh: _loadDailyData,
                    onSelectDate: _selectWorkbenchDate,
                    onAction: _handleWrapUpAction,
                    onEditAttendance: _showEditDialog,
                    onCorrectDuration: _showDurationCorrectionDialog,
                    onDismissAnomaly: _dismissCurrentAnomaly,
                  ),
                )
              : HapticRefreshIndicator(
                  onRefresh: () => _loadDailyData(fromPullRefresh: true),
                  child: SingleChildScrollView(
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (_isLoading) const LinearProgressIndicator(),
                        _buildDateSelector(),
                        const SizedBox(height: 12),
                        _buildTypeWarning(type),
                        const SizedBox(height: 12),
                        if (anomaly != null) ...[
                          AttendanceAnomalyBanner(
                            anomaly: anomaly,
                            onCorrectDuration: _showDurationCorrectionDialog,
                            onDismissAnomaly: _dismissCurrentAnomaly,
                          ),
                          const SizedBox(height: 12),
                        ],
                        if (_hasCrossDayPunch) ...[
                          _buildCrossDayPunchReminder(),
                          const SizedBox(height: 12),
                        ],
                        _buildActionButtons(),
                        const SizedBox(height: 12),
                        _buildHoursCard(hours, type),
                        const SizedBox(height: 12),
                        _buildTargetProgress(hours),
                      ],
                    ),
                  ),
                ),
        ),
        // 新手引导覆盖层
        if (_showOnboarding && widget.isActive)
          PullRefreshGuide(onCompleted: () => _completeOnboarding()),
      ],
    );
  }

  bool get _hasCrossDayPunch =>
      _attendanceData?['hasCrossDayPunch'] == true ||
      _dayData?['hasCrossDayPunch'] == true;

  String? get _crossDayPunchTime =>
      _attendanceData?['crossDayPunchTime'] as String? ??
      _dayData?['crossDayPunchTime'] as String?;

  Widget _buildDateSelector() {
    final isToday = _isToday();

    return Card(
      elevation: 2,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          children: [
            Icon(
              Icons.calendar_today,
              color: LegacyThemeColors.primary(context, Colors.blue[700]!),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: GestureDetector(
                onTap: () async {
                  await HapticUtils.selectionClick();
                  _selectDate();
                },
                child: Text(
                  DateFormat('yyyy年MM月dd日 EEEE', 'zh_CN').format(_selectedDate),
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    color: LegacyThemeColors.text(context, Colors.grey[800]!),
                  ),
                ),
              ),
            ),
            if (!isToday)
              TextButton.icon(
                onPressed: () async {
                  await HapticUtils.selectionClick();
                  setState(() {
                    _selectedDate = DateHelper.getWorkDate();
                    _dayData = null;
                    _attendanceData = null;
                  });
                  await _loadDailyData();
                },
                icon: const Icon(Icons.today, size: 18),
                label: const Text('今日'),
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
              ),
            IconButton(
              icon: Icon(
                Icons.arrow_drop_down,
                color: LegacyThemeColors.primary(context, Colors.blue[700]!),
              ),
              onPressed: () async {
                await HapticUtils.selectionClick();
                _selectDate();
              },
            ),
          ],
        ),
      ),
    );
  }

  /// 类型提示警告（放在顶部）
  Widget _buildTypeWarning(String type) {
    final isManual =
        (_dayData?['isManual'] == true) ||
        CalendarMarkMerge.hasManualCorrection(_dayData);
    final hasCorrection = CalendarMarkMerge.hasManualCorrection(_dayData);

    // 获取类型颜色
    Color typeColor;
    IconData typeIcon;
    String? warningText;

    switch (type) {
      case '工作日':
        typeColor = Colors.green;
        typeIcon = Icons.work;
        break;
      case '加班日':
        typeColor = Colors.purple;
        typeIcon = Icons.more_time;
        break;
      case '出差':
        typeColor = Colors.amber;
        typeIcon = Icons.flight_takeoff;
        warningText = '出差固定计 8 小时工时';
        break;
      case '请假':
        typeColor = Colors.red;
        typeIcon = Icons.event_busy;
        warningText = '请假统计工时为 0，如需统计请改为 工作日 或 自定义 类型';
        break;
      case '自定义':
        typeColor = Colors.blue;
        typeIcon = Icons.tune;
        break;
      case '非工作日':
        typeColor = Colors.grey;
        typeIcon = Icons.weekend;
        break;
      default:
        typeColor = Colors.grey;
        typeIcon = Icons.help_outline;
    }

    // 检查是否有照片
    final hasPhoto =
        _attendanceData?['checkInPhotoUrl'] != null ||
        _attendanceData?['checkOutPhotoUrl'] != null;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: warningText != null
            ? typeColor.withValues(alpha: 0.1)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(8),
        border: warningText != null
            ? Border.all(color: typeColor.withValues(alpha: 0.3))
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(typeIcon, color: typeColor, size: 20),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 4,
                ),
                decoration: BoxDecoration(
                  color: typeColor.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  type,
                  style: TextStyle(
                    color: typeColor,
                    fontWeight: FontWeight.bold,
                    fontSize: 13,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: isManual
                      ? LegacyThemeColors.panel(context, Colors.orange[50]!)
                      : LegacyThemeColors.panel(context, Colors.green[50]!),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  hasCorrection ? '已纠正' : (isManual ? '手动' : '自动'),
                  style: TextStyle(
                    fontSize: 10,
                    color: isManual ? Colors.orange[700] : Colors.green[700],
                  ),
                ),
              ),
              const Spacer(),
              // 查看照片按钮
              if (hasPhoto)
                GestureDetector(
                  onTap: () => _showPhotoDialog(),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: LegacyThemeColors.primaryContainer(
                        context,
                        Colors.blue[50]!,
                      ),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.photo_camera,
                          size: 14,
                          color: LegacyThemeColors.primary(
                            context,
                            Colors.blue[700]!,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Text(
                          '查看打卡照片',
                          style: TextStyle(
                            fontSize: 11,
                            color: LegacyThemeColors.primary(
                              context,
                              Colors.blue[700]!,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
          if (warningText != null) ...[
            const SizedBox(height: 6),
            Text(
              warningText,
              style: TextStyle(
                fontSize: 11,
                color: typeColor.withValues(alpha: 0.8),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildCrossDayPunchReminder() {
    final punchTime = _crossDayPunchTime ?? '凌晨';
    final cutoffTime = DateHelper.getCrossDayTimeString();

    return Card(
      elevation: 2,
      color: LegacyThemeColors.panel(context, Colors.amber[50]!),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: Colors.amber[200]!),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.nights_stay, color: Colors.amber[800], size: 22),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '检测到跨天打卡',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.bold,
                      color: Colors.amber[900],
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '检测到 $punchTime 的打卡记录，位于 00:00-$cutoffTime 提醒窗口内。海康接口按自然日返回，无法自动并入上一日工时，请手动设置对应日期工时。',
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.4,
                      color: Colors.amber[900],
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

  Widget _buildHoursCard(double hours, String type) {
    return Column(
      children: [
        Card(
          elevation: 3,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          child: Container(
            padding: const EdgeInsets.all(24),
            child: Column(
              children: [
                Text(
                  '今日打卡工时',
                  style: TextStyle(
                    fontSize: 14,
                    color: LegacyThemeColors.muted(context, Colors.grey[600]!),
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 16),
                // 56pt 的大数字加单位，字体一放大就会超出卡片宽度，
                // 用 FittedBox 整体缩放而不是让它被裁掉
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: [
                      Text(
                        WorkTimeCalculator.formatHours(hours),
                        style: TextStyle(
                          fontSize: 56,
                          fontWeight: FontWeight.bold,
                          color: LegacyThemeColors.primary(
                            context,
                            Colors.blue[700]!,
                          ),
                          height: 1,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        '小时',
                        style: TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w500,
                          color: LegacyThemeColors.primary(
                            context,
                            Colors.blue[600]!,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                // 只有非加班、非休息日才显示工时百分比
                if (type != AppConstants.typeOvertime &&
                    type != AppConstants.typeRestDay &&
                    type != '休息') ...[
                  const SizedBox(height: 8),
                  Text(
                    '已完成 ${WorkTimeCalculator.formatHours(hours / 8 * 100)}%',
                    style: TextStyle(
                      fontSize: 16,
                      color: LegacyThemeColors.muted(
                        context,
                        Colors.grey[600]!,
                      ),
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        _buildCheckInOutCard(),
        // 自定义类型显示设置的时间
        if (type == AppConstants.typeCustom) ...[
          const SizedBox(height: 12),
          Card(
            elevation: 2,
            color: LegacyThemeColors.primaryContainer(
              context,
              Colors.blue[50]!,
            ),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  Icon(
                    Icons.edit_calendar,
                    color: LegacyThemeColors.primary(
                      context,
                      Colors.blue[700]!,
                    ),
                    size: 24,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '自定义工时时间',
                          style: TextStyle(
                            fontSize: 12,
                            color: LegacyThemeColors.primary(
                              context,
                              Colors.blue[600]!,
                            ),
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '${_dayData?['customCheckIn'] ?? '09:00'} - ${_dayData?['customCheckOut'] ?? '18:00'}',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.bold,
                            color: LegacyThemeColors.primary(
                              context,
                              Colors.blue[700]!,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }

  /// 上下班打卡时间卡片（修复仅打下班卡时整张卡片隐藏的问题，并展示纠正后生效时间）
  Widget _buildCheckInOutCard() {
    final checkIn = CalendarMarkMerge.effectiveCheckIn(
      _dayData,
      attendanceData: _attendanceData,
    );
    final checkOut = CalendarMarkMerge.effectiveCheckOut(
      _dayData,
      attendanceData: _attendanceData,
    );
    final hasCorrection = CalendarMarkMerge.hasManualCorrection(_dayData);

    if (checkIn == null && checkOut == null && !hasCorrection) {
      return const SizedBox.shrink();
    }

    // 判断是否是今天
    final isToday = _isToday();

    return Column(
      children: [
        Card(
          elevation: 2,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceAround,
                  children: [
                    Expanded(
                      child: Column(
                        children: [
                          Icon(
                            Icons.login,
                            color: checkIn != null
                                ? Colors.green[600]
                                : LegacyThemeColors.border(
                                    context,
                                    Colors.grey[400]!,
                                  ),
                            size: 20,
                          ),
                          const SizedBox(height: 8),
                          Text(
                            '上班打卡',
                            style: TextStyle(
                              fontSize: 12,
                              color: LegacyThemeColors.muted(
                                context,
                                Colors.grey,
                              ),
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            checkIn ?? '未打卡',
                            style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.bold,
                              color: checkIn != null
                                  ? Colors.green[700]
                                  : LegacyThemeColors.border(
                                      context,
                                      Colors.grey[400]!,
                                    ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Container(
                      width: 1,
                      height: 50,
                      color: LegacyThemeColors.border(
                        context,
                        Colors.grey[300]!,
                      ),
                    ),
                    Expanded(
                      child: Column(
                        children: [
                          Icon(
                            Icons.logout,
                            color: checkOut != null
                                ? Colors.orange[600]
                                : LegacyThemeColors.border(
                                    context,
                                    Colors.grey[400]!,
                                  ),
                            size: 20,
                          ),
                          const SizedBox(height: 8),
                          Text(
                            '下班打卡',
                            style: TextStyle(
                              fontSize: 12,
                              color: LegacyThemeColors.muted(
                                context,
                                Colors.grey,
                              ),
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            checkOut ?? '未打卡',
                            style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.bold,
                              color: checkOut != null
                                  ? Colors.orange[700]
                                  : LegacyThemeColors.border(
                                      context,
                                      Colors.grey[400]!,
                                    ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                if (hasCorrection) ...[
                  const SizedBox(height: 10),
                  Text(
                    '原始海康打卡：上班 ${_attendanceData?['checkInTime'] ?? '未打卡'} · '
                    '下班 ${_attendanceData?['checkOutTime'] ?? '未打卡'}',
                    style: TextStyle(
                      fontSize: 11,
                      color: LegacyThemeColors.muted(context, Colors.grey),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        // 仅今日且有上班时间时显示实时工时信息
        if (isToday && checkIn != null) ...[
          const SizedBox(height: 12),
          _buildRealtimeHoursInfo(checkIn, checkOut),
        ],
      ],
    );
  }

  /// 构建实时工时信息(仅今日)
  Widget _buildRealtimeHoursInfo(String checkIn, String? checkOut) {
    final checkInMinutes = WorkTimeCalculator.parseTimeToMinutes(checkIn);
    if (checkInMinutes == null) return const SizedBox.shrink();

    // 信息1: 按照实际打卡时间计算当前工时
    double actualHours = 0.0;
    if (checkOut != null && checkOut.isNotEmpty) {
      actualHours = WorkTimeCalculator.calculateWorkHoursStr(checkIn, checkOut);
    }

    // 信息2: 如果现在下班的预估工时
    final now = DateTime.now();
    final currentMinutes = now.hour * 60 + now.minute;
    final estimatedHours = WorkTimeCalculator.calculateWorkHours(
      checkInMinutes,
      currentMinutes,
    );

    // 截断到2位小数(不四舍五入)
    // 使用 formatHours 统一处理

    final actualPercentageRaw = (actualHours / 8 * 100).toDouble().clamp(
      0.0,
      200.0,
    );

    final estimatedPercentageRaw = (estimatedHours / 8 * 100).toDouble().clamp(
      0.0,
      200.0,
    );

    return Card(
      elevation: 2,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            // 信息1: 实际打卡工时
            _buildEstimateRow(
              icon: Icons.fact_check,
              iconColor: LegacyThemeColors.primary(context, Colors.blue[700]!),
              label: '按照打卡时间',
              hours: actualHours,
              percentage: actualPercentageRaw,
            ),
            const Divider(height: 20),
            // 信息2: 现在下班的预估工时
            _buildEstimateRow(
              icon: Icons.trending_up,
              iconColor: Colors.purple[700]!,
              label: '如果现在下班',
              hours: estimatedHours,
              percentage: estimatedPercentageRaw,
            ),
          ],
        ),
      ),
    );
  }

  /// 工时预估行：标签在上，数字在下。
  ///
  /// 原先是「图标 + 标签 + 工时 + 百分比」挤在一行，四个定宽子项，
  /// 系统字体一放大就把百分比顶出屏幕（实测 53.12% 被切成 53.12）。
  ///
  /// 改成两行之后，数字独占一行、字号反而可以放大——既不会溢出，也更醒目。
  /// 百分比做成彩色胶囊：橙＝没干够、绿＝正常、红闪＝已明显超时。
  Widget _buildEstimateRow({
    required IconData icon,
    required Color iconColor,
    required String label,
    required double hours,
    required double percentage,
  }) {
    // 数字与胶囊必须同色，因此都从同一个函数取，不再由调用方传入
    final color = PercentagePill.colorFor(percentage);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(icon, size: 18, color: iconColor),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  color: LegacyThemeColors.muted(context, Colors.grey[700]!),
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Padding(
          padding: const EdgeInsets.only(left: 24),
          // Wrap 而非 Row：字号再大也只会换行，不会把内容顶出去
          child: Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 10,
            runSpacing: 4,
            children: [
              Text(
                '${WorkTimeCalculator.formatHours(hours)}h',
                style: TextStyle(
                  fontSize: 24,
                  height: 1.1,
                  fontWeight: FontWeight.bold,
                  color: color,
                ),
              ),
              PercentagePill(percentage: percentage),
            ],
          ),
        ),
      ],
    );
  }

  /// 构建历史统计信息(用于过去的日期)
  Widget _buildHistoricalStats(double hours, String type) {
    final checkIn = _attendanceData?['checkInTime'] as String?;
    final checkOut = _attendanceData?['checkOutTime'] as String?;

    // 计算工时完成率 - 截断到2位小数
    final completionRaw = (hours / 8 * 100).clamp(0.0, 200.0);

    // 计算上班时长(如果有打卡记录)
    String workDuration = '--';
    if (checkIn != null && checkOut != null) {
      try {
        final inParts = checkIn.split(':');
        final outParts = checkOut.split(':');
        final inMinutes = int.parse(inParts[0]) * 60 + int.parse(inParts[1]);
        final outMinutes = int.parse(outParts[0]) * 60 + int.parse(outParts[1]);
        final totalMinutes = outMinutes - inMinutes;
        final totalHours = totalMinutes / 60;
        // 截断到2位小数
        workDuration = '${WorkTimeCalculator.formatHours(totalHours)}小时';
      } catch (e) {
        workDuration = '--';
      }
    }

    Color getCompletionColor() {
      if (completionRaw >= 100) return Colors.green;
      if (completionRaw >= 80) return Colors.orange;
      return Colors.red;
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(
              Icons.assessment,
              color: LegacyThemeColors.primary(context, Colors.blue[700]!),
              size: 20,
            ),
            const SizedBox(width: 8),
            const Text(
              '当日统计',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Card(
          elevation: 2,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                // 工时完成率
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      '工时完成率',
                      style: TextStyle(
                        fontSize: 13,
                        color: LegacyThemeColors.muted(context, Colors.grey),
                      ),
                    ),
                    Text(
                      '${WorkTimeCalculator.formatHours(completionRaw)}%',
                      style: TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.bold,
                        color: getCompletionColor(),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                LinearProgressIndicator(
                  value: (completionRaw / 100).clamp(0.0, 1.0),
                  backgroundColor: LegacyThemeColors.inset(
                    context,
                    Colors.grey[200]!,
                  ),
                  valueColor: AlwaysStoppedAnimation<Color>(
                    getCompletionColor(),
                  ),
                  minHeight: 8,
                ),
                const SizedBox(height: 16),
                const Divider(),
                const SizedBox(height: 16),

                // 详细统计
                Row(
                  children: [
                    Expanded(
                      child: _buildStatItem(
                        '实际工时',
                        '${WorkTimeCalculator.formatHours(hours)}h',
                        Icons.access_time,
                        Colors.blue,
                      ),
                    ),
                    Container(
                      width: 1,
                      height: 50,
                      color: LegacyThemeColors.border(
                        context,
                        Colors.grey[300]!,
                      ),
                    ),
                    Expanded(
                      child: _buildStatItem(
                        '上班时长',
                        workDuration,
                        Icons.timer,
                        Colors.purple,
                      ),
                    ),
                  ],
                ),
                if (type == AppConstants.typeBusinessTrip) ...[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: LegacyThemeColors.panel(
                        context,
                        Colors.amber[50]!,
                      ),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.flight_takeoff,
                          size: 16,
                          color: Colors.amber[700],
                        ),
                        const SizedBox(width: 8),
                        Text(
                          '出差类型(固定8小时)',
                          style: TextStyle(
                            fontSize: 12,
                            color: Colors.amber[700],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                if (type == AppConstants.typeCustom) ...[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: LegacyThemeColors.primaryContainer(
                        context,
                        Colors.blue[50]!,
                      ),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.edit,
                          size: 16,
                          color: LegacyThemeColors.primary(
                            context,
                            Colors.blue[700]!,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '自定义: ${_dayData?['customCheckIn'] ?? '09:00'} - ${_dayData?['customCheckOut'] ?? '18:00'}',
                            style: TextStyle(
                              fontSize: 12,
                              color: LegacyThemeColors.primary(
                                context,
                                Colors.blue[700]!,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// 构建统计项
  Widget _buildStatItem(
    String label,
    String value,
    IconData icon,
    Color color,
  ) {
    return Column(
      children: [
        Icon(icon, color: color, size: 24),
        const SizedBox(height: 8),
        Text(
          label,
          style: TextStyle(
            fontSize: 11,
            color: LegacyThemeColors.muted(context, Colors.grey),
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
        ),
      ],
    );
  }

  /// 目标进度(仿照每月样式) 或 历史统计
  Widget _buildTargetProgress(double hours) {
    final type = _dayData?['type'] ?? AppConstants.typeWorkday;

    // 加班日、非工作日、请假、出差 不显示目标进度
    // 出差固定8小时无需显示目标进度
    if (type == AppConstants.typeOvertime ||
        type == AppConstants.typeRestDay ||
        type == '休息' ||
        type == AppConstants.typeLeave ||
        type == AppConstants.typeBusinessTrip) {
      return const SizedBox.shrink();
    }

    // 判断是否是今天
    final isToday = _isToday();

    // 如果不是今天,显示历史统计信息
    if (!isToday) {
      return _buildHistoricalStats(hours, type);
    }

    // 今天显示目标进度
    // 根据开关状态选择使用的工时
    double displayHours = hours;
    if (!_useCheckInTime) {
      // 使用当前手机时间计算
      final checkIn = _attendanceData?['checkInTime'] as String?;
      if (checkIn != null) {
        displayHours = _calculateCurrentHoursFromNow(checkIn);
      }
    }

    final targetProgress = TargetProgressHelper.buildDailyProgress(
      displayHours: displayHours,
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
            Icon(
              Icons.flag,
              color: LegacyThemeColors.primary(context, Colors.blue[700]!),
              size: 20,
            ),
            const SizedBox(width: 8),
            const Text(
              '目标进度',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
            ),
            const SizedBox(width: 4),
            Text(
              '(长按置顶)',
              style: TextStyle(
                fontSize: 11,
                color: LegacyThemeColors.muted(context, Colors.grey[500]!),
              ),
            ),
            const Spacer(),
            // 时间计算方式开关
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  _useCheckInTime ? '打卡时间' : '当前时间',
                  style: TextStyle(
                    fontSize: 12,
                    color: _useCheckInTime
                        ? LegacyThemeColors.primary(context, Colors.blue[700]!)
                        : Colors.orange[700],
                    fontWeight: FontWeight.bold,
                  ),
                ),
                Transform.scale(
                  scale: 0.8,
                  child: Switch(
                    value: _useCheckInTime,
                    onChanged: (value) async {
                      await HapticUtils.selectionClick();
                      setState(() {
                        _useCheckInTime = value;
                      });
                    },
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 12),
        ...sortedTargetData.map((data) {
          final target = data['target'] as int;
          final targetHours = data['targetHours'] as double;
          final isCompleted = data['isCompleted'] as bool;

          // 判断是否是特殊标记的目标
          final isHighestAchieved = target == highestAchievedTarget;
          final isNextToAchieve = target == nextToAchieveTarget;

          // 基础目标（可配置，默认120%）
          final isBaseTarget = target == _baseTarget;

          // 已完成的折叠显示(除了最高达成)
          if (isCompleted && !isHighestAchieved) {
            return _buildCollapsedGoal(
              target,
              displayHours,
              targetHours,
              isBaseTarget: isBaseTarget,
            );
          }

          // 未完成的展开显示
          return _buildExpandedGoal(
            target,
            displayHours,
            targetHours,
            isCompleted,
            isBaseTarget,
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
    bool isCompleted,
    bool isBaseTarget, {
    bool isHighestAchieved = false,
    bool isNextToAchieve = false,
  }) {
    final progress = currentHours / targetHours;
    final progressPercentageRaw = (progress * 100).clamp(0.0, 100.0);

    Color getProgressColor() {
      if (isCompleted) return Colors.green;
      if (isBaseTarget) return Colors.orange;
      return Colors.blue;
    }

    // 特殊标记的边框颜色
    Color? getBorderColor() {
      if (isHighestAchieved) return Colors.green;
      if (isNextToAchieve) return Colors.blue[700];
      return null;
    }

    // 特殊标记的标签
    Widget? getSpecialBadge() {
      if (isHighestAchieved) {
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: Colors.green,
            borderRadius: BorderRadius.circular(4),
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
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: Colors.blue[700],
            borderRadius: BorderRadius.circular(4),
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
        shape: actualBorderColor() != null
            ? RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
                side: BorderSide(color: actualBorderColor()!, width: 2),
              )
            : null,
        margin: const EdgeInsets.only(bottom: 8),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    isCompleted
                        ? Icons.check_circle
                        : Icons.radio_button_unchecked,
                    color: getProgressColor(),
                    size: 20,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '$target% 目标',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.bold,
                      color: getProgressColor(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (isPinned)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.amber,
                        borderRadius: BorderRadius.circular(4),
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
                  const Spacer(),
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

              // 本日完成进度条
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Text(
                        '本日进度',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        '${WorkTimeCalculator.formatHours(progressPercentageRaw)}%',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                          color: getProgressColor(),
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

              // 还需时间和预计完成时间(仅当今天且未完成时显示)
              if (!isCompleted && _isToday()) ...[
                const SizedBox(height: 12),
                _buildTimeEstimation(
                  targetHours,
                  currentHours,
                  getProgressColor(),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// 判断是否是今天（工作日）
  bool _isToday() {
    return DateHelper.isWorkToday(_selectedDate);
  }

  /// 构建时间预估信息(基于上班打卡时间计算)
  Widget _buildTimeEstimation(
    double targetHours,
    double currentHours,
    Color color,
  ) {
    final remaining = targetHours - currentHours;
    if (remaining <= 0) return const SizedBox.shrink();

    // 获取上班打卡时间
    final checkInTime = _attendanceData?['checkInTime'] as String?;
    if (checkInTime == null || checkInTime.isEmpty) {
      return const SizedBox.shrink();
    }

    final checkInMinutes = WorkTimeCalculator.parseTimeToMinutes(checkInTime);
    if (checkInMinutes == null) return const SizedBox.shrink();

    try {
      // 解析上班时间
      final parts = checkInTime.split(':');
      final checkInHour = int.parse(parts[0]);
      final checkInMinute = int.parse(parts[1]);

      // 计算预计完成时间
      final today = DateTime.now();
      var predictedEnd = DateTime(
        today.year,
        today.month,
        today.day,
        checkInHour,
        checkInMinute,
      );

      // 加上目标工时(分钟)
      predictedEnd = predictedEnd.add(
        Duration(minutes: (targetHours * 60).toInt()),
      );

      // 判断是否跨越午休时间,如果跨越需要加上午休时长
      final predictedEndMinutes = predictedEnd.hour * 60 + predictedEnd.minute;
      final lunchDeductionMinutes = WorkTimeCalculator.getLunchDeductionMinutes(
        checkInMinutes,
        predictedEndMinutes,
      );
      if (lunchDeductionMinutes > 0) {
        predictedEnd = predictedEnd.add(
          Duration(minutes: lunchDeductionMinutes),
        );
      }

      final formatter = DateFormat('HH:mm');

      return Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: color.withValues(alpha: 0.3), width: 1),
        ),
        child: Row(
          children: [
            Icon(Icons.schedule, size: 14, color: color),
            const SizedBox(width: 6),
            Text(
              '预计完成: ${formatter.format(predictedEnd)}',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w500,
                color: color,
              ),
            ),
          ],
        ),
      );
    } catch (e) {
      // 计算预计完成时间失败
      return const SizedBox.shrink();
    }
  }

  Widget _buildActionButtons() {
    return Row(
      children: [
        Expanded(
          child: HomeButtonIcon(
            onPressed: _showDurationCorrectionDialog,
            icon: Icons.edit_calendar_outlined,
            label: '修改上班时长',
            backgroundColor: Theme.of(context).colorScheme.primary,
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: HomeButtonIcon(
            onPressed: _showEditDialog,
            icon: Icons.edit,
            label: '修改类型',
            backgroundColor: Theme.of(context).colorScheme.secondary,
          ),
        ),
      ],
    );
  }
}

class _EditDayDialog extends StatefulWidget {
  final DateTime date;
  final Map<String, dynamic>? initialData;
  final Map<String, dynamic>? attendanceData;
  final bool canModify;
  final Future<void> Function(Map<String, dynamic>) onSave;
  final Future<void> Function()? onRestore; // 恢复默认回调

  const _EditDayDialog({
    required this.date,
    required this.initialData,
    required this.attendanceData,
    required this.canModify,
    required this.onSave,
    this.onRestore,
  });

  @override
  State<_EditDayDialog> createState() => _EditDayDialogState();
}

class _EditDayDialogState extends State<_EditDayDialog> {
  late String currentType;
  late bool isOvertime;
  late bool isCustomHours;
  final TextEditingController _checkInController = TextEditingController();
  final TextEditingController _checkOutController = TextEditingController();

  @override
  void initState() {
    super.initState();
    currentType = widget.initialData?['type'] ?? AppConstants.typeWorkday;
    isOvertime = widget.initialData?['isOvertime'] ?? false;
    isCustomHours = widget.initialData?['isCustomHours'] ?? false;

    // 初始化自定义时间输入
    String? initialCheckIn;
    String? initialCheckOut;

    if (widget.initialData != null) {
      initialCheckIn = widget.initialData!['customCheckIn'] as String?;
      initialCheckOut = widget.initialData!['customCheckOut'] as String?;
    }

    if (initialCheckIn != null) _checkInController.text = initialCheckIn;
    if (initialCheckOut != null) _checkOutController.text = initialCheckOut;

    if (widget.attendanceData != null) {
      final attCheckIn = _formatTime(widget.attendanceData!['checkInTime']);
      final attCheckOut = _formatTime(widget.attendanceData!['checkOutTime']);

      if (_checkInController.text.isEmpty && attCheckIn.isNotEmpty) {
        _checkInController.text = attCheckIn;
      }
      if (_checkOutController.text.isEmpty && attCheckOut.isNotEmpty) {
        _checkOutController.text = attCheckOut;
      }
    }

    // 如果没有数据，设置默认值(与月度页面保持一致)
    if (_checkInController.text.isEmpty) _checkInController.text = '09:00';
    if (_checkOutController.text.isEmpty) _checkOutController.text = '18:00';
  }

  String _formatTime(dynamic time) {
    if (time == null || time.toString().isEmpty) return '';
    final timeStr = time.toString().trim();
    // 处理 "-" 或无效时间
    if (timeStr == '-' || timeStr == '--' || timeStr == '--:--') return '';
    if (timeStr.contains(':')) {
      final parts = timeStr.split(':');
      if (parts.length >= 2) {
        // 验证是否是有效数字
        final hour = int.tryParse(parts[0]);
        final minute = int.tryParse(parts[1]);
        if (hour != null && minute != null) {
          return '${parts[0].padLeft(2, '0')}:${parts[1].padLeft(2, '0')}';
        }
      }
    }
    // 尝试智能解析纯数字
    return _parseTimeInput(timeStr);
  }

  /// 智能解析时间输入 (支持 0850, 850, 08:50, 08-50, 08.50 等)
  String _parseTimeInput(String input) {
    // 移除所有非数字字符
    final digits = input.replaceAll(RegExp(r'[^\d]'), '');

    if (digits.isEmpty) return '';

    // 补齐到4位
    String padded = digits.padLeft(4, '0');
    if (padded.length > 4) {
      padded = padded.substring(padded.length - 4);
    }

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

  double _calculateHours() {
    if (currentType == AppConstants.typeBusinessTrip && !isCustomHours) {
      return 8.0;
    }
    if (currentType == AppConstants.typeLeave) return 0.0;

    // 先智能解析输入
    final checkIn = _parseTimeInput(_checkInController.text);
    final checkOut = _parseTimeInput(_checkOutController.text);

    if (checkIn.isEmpty || checkOut.isEmpty) return 0.0;

    // 使用统一的工时计算工具类
    return WorkTimeCalculator.calculateWorkHoursStr(checkIn, checkOut);
  }

  @override
  Widget build(BuildContext context) {
    final hasAttendance = widget.attendanceData?['checkInTime'] != null;

    return AlertDialog(
      title: Text('编辑 ${DateFormat('MM月dd日', 'zh_CN').format(widget.date)}'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('工作类型:', style: TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: AppConstants.allWorkTypes.map((type) {
                final isDisabled =
                    !widget.canModify &&
                    (type == AppConstants.typeLeave ||
                        type == AppConstants.typeOvertime ||
                        type == AppConstants.typeWorkday) &&
                    !hasAttendance;
                final isSelected = currentType == type;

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
                    typeColor = Colors.grey;
                }

                return ChoiceChip(
                  label: Text(type),
                  selected: isSelected,
                  backgroundColor: typeColor.withValues(alpha: 0.2),
                  selectedColor: typeColor,
                  disabledColor: LegacyThemeColors.muted(
                    context,
                    Colors.grey,
                  ).withValues(alpha: 0.1),
                  onSelected: isDisabled
                      ? null
                      : (selected) async {
                          if (selected) {
                            await HapticUtils.selectionClick();
                            setState(() {
                              currentType = type;
                            });
                          }
                        },
                );
              }).toList(),
            ),
            const SizedBox(height: 16),

            if (currentType == AppConstants.typeBusinessTrip ||
                currentType == AppConstants.typeCustom) ...[
              const Text(
                '工时类型:',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  ChoiceChip(
                    label: const Text('☀️ 正常'),
                    selected: !isOvertime,
                    onSelected: (selected) async {
                      await HapticUtils.selectionClick();
                      setState(() => isOvertime = !selected);
                    },
                  ),
                  const SizedBox(width: 8),
                  ChoiceChip(
                    label: const Text('🌙 加班'),
                    selected: isOvertime,
                    onSelected: (selected) async {
                      await HapticUtils.selectionClick();
                      setState(() => isOvertime = selected);
                    },
                  ),
                ],
              ),
              const SizedBox(height: 16),
            ],

            // 出差类型的 工时模式选择 (默认8h / 自定义)
            if (currentType == AppConstants.typeBusinessTrip) ...[
              const Text(
                '工时设置:',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  ChoiceChip(
                    label: const Text('默认 8h'),
                    selected: !isCustomHours,
                    onSelected: (selected) async {
                      await HapticUtils.selectionClick();
                      setState(() {
                        isCustomHours = !selected;
                      });
                    },
                  ),
                  const SizedBox(width: 8),
                  ChoiceChip(
                    label: const Text('自定义'),
                    selected: isCustomHours,
                    onSelected: (selected) async {
                      await HapticUtils.selectionClick();
                      setState(() {
                        isCustomHours = selected;
                      });
                    },
                  ),
                ],
              ),
              const SizedBox(height: 16),
            ],

            if (currentType == AppConstants.typeCustom ||
                (currentType == AppConstants.typeBusinessTrip &&
                    isCustomHours)) ...[
              const Text(
                '自定义时间:',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '上班',
                          style: TextStyle(
                            fontSize: 12,
                            color: LegacyThemeColors.muted(
                              context,
                              Colors.grey,
                            ),
                          ),
                        ),
                        const SizedBox(height: 4),
                        TextField(
                          controller: _checkInController,
                          decoration: const InputDecoration(
                            hintText: '09:00',
                            border: OutlineInputBorder(),
                            contentPadding: EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                          ),
                          onChanged: (_) => setState(() {}),
                          inputFormatters: [
                            FilteringTextInputFormatter.allow(
                              RegExp(r'[0-9:]'),
                            ),
                            LengthLimitingTextInputFormatter(5),
                          ],
                          keyboardType: TextInputType.datetime,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '下班',
                          style: TextStyle(
                            fontSize: 12,
                            color: LegacyThemeColors.muted(
                              context,
                              Colors.grey,
                            ),
                          ),
                        ),
                        const SizedBox(height: 4),
                        TextField(
                          controller: _checkOutController,
                          decoration: const InputDecoration(
                            hintText: '18:00',
                            border: OutlineInputBorder(),
                            contentPadding: EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                          ),
                          onChanged: (_) => setState(() {}),
                          inputFormatters: [
                            FilteringTextInputFormatter.allow(
                              RegExp(r'[0-9:]'),
                            ),
                            LengthLimitingTextInputFormatter(5),
                          ],
                          keyboardType: TextInputType.datetime,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
      actions: [
        // 恢复默认按钮(仅在有手动修改时显示)
        if (widget.onRestore != null)
          TextButton.icon(
            icon: const Icon(Icons.restore, color: Colors.red),
            label: const Text('恢复默认', style: TextStyle(color: Colors.red)),
            onPressed: () async {
              await HapticUtils.mediumImpact();
              await widget.onRestore!();
              if (!context.mounted) return;
              Navigator.pop(context);
            },
          ),
        TextButton(
          onPressed: () async {
            await HapticUtils.lightImpact();
            if (!context.mounted) return;
            Navigator.pop(context);
          },
          child: const Text('取消'),
        ),
        ElevatedButton(
          onPressed: () async {
            await HapticUtils.mediumImpact();
            final hours = _calculateHours();
            await widget.onSave({
              'type': currentType,
              'hours': hours,
              'isOvertime': isOvertime,
              'isManual': true,
              'isCustomHours': isCustomHours,
              if (currentType == AppConstants.typeCustom ||
                  (currentType == AppConstants.typeBusinessTrip &&
                      isCustomHours)) ...{
                'customCheckIn': _parseTimeInput(_checkInController.text),
                'customCheckOut': _parseTimeInput(_checkOutController.text),
              },
            });
            if (!context.mounted) return;
            Navigator.pop(context);
          },
          child: const Text('保存'),
        ),
      ],
    );
  }

  @override
  void dispose() {
    _checkInController.dispose();
    _checkOutController.dispose();
    super.dispose();
  }
}

/// 恭喜完成对话框
class _CongratulationsDialog extends StatefulWidget {
  final VoidCallback onContinue;

  const _CongratulationsDialog({required this.onContinue});

  @override
  State<_CongratulationsDialog> createState() => _CongratulationsDialogState();
}

class _CongratulationsDialogState extends State<_CongratulationsDialog>
    with SingleTickerProviderStateMixin {
  bool _closing = false;
  late AnimationController _controller;
  late Animation<double> _scaleAnimation;
  late Animation<double> _rotateAnimation;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      duration: const Duration(milliseconds: 800),
      vsync: this,
    );

    _scaleAnimation = Tween<double>(
      begin: 0,
      end: 1,
    ).animate(CurvedAnimation(parent: _controller, curve: Curves.elasticOut));

    _rotateAnimation = Tween<double>(
      begin: -0.1,
      end: 0,
    ).animate(CurvedAnimation(parent: _controller, curve: Curves.easeOut));

    _controller.forward();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _close({bool showFeatures = false}) {
    if (_closing) return;
    _closing = true;
    if (showFeatures) {
      widget.onContinue();
    } else {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: Colors.transparent,
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, child) {
          return Transform.scale(
            scale: _scaleAnimation.value,
            child: Transform.rotate(
              angle: _rotateAnimation.value,
              child: Container(
                padding: const EdgeInsets.all(24),
                decoration: BoxDecoration(
                  color: LegacyThemeColors.surface(context, Colors.white),
                  borderRadius: BorderRadius.circular(20),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.2),
                      blurRadius: 20,
                      offset: const Offset(0, 10),
                    ),
                  ],
                ),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // 庆祝图标
                      Container(
                        width: 80,
                        height: 80,
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            colors: [Colors.amber[400]!, Colors.orange[400]!],
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                          ),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(
                          Icons.celebration,
                          size: 40,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(height: 20),

                      // 恭喜文字
                      const Text(
                        '🎉 恭喜！',
                        style: TextStyle(
                          fontSize: 28,
                          fontWeight: FontWeight.bold,
                          color: Colors.orange,
                        ),
                      ),
                      const SizedBox(height: 12),

                      Text(
                        '你已经掌握了下拉刷新的操作',
                        style: TextStyle(
                          fontSize: 16,
                          color: LegacyThemeColors.muted(
                            context,
                            Colors.grey[700]!,
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),

                      Text(
                        '接下来了解更多实用功能吧',
                        style: TextStyle(
                          fontSize: 14,
                          color: LegacyThemeColors.muted(
                            context,
                            Colors.grey[500]!,
                          ),
                        ),
                      ),
                      const SizedBox(height: 24),

                      // 继续按钮
                      SizedBox(
                        width: double.infinity,
                        child: ElevatedButton(
                          onPressed: () => _close(showFeatures: true),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: LegacyThemeColors.primary(
                              context,
                              Colors.blue,
                            ),
                            foregroundColor: LegacyThemeColors.onPrimary(
                              context,
                              Colors.white,
                            ),
                            padding: const EdgeInsets.symmetric(vertical: 14),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          child: const Text(
                            '查看功能说明',
                            style: TextStyle(fontSize: 16),
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),

                      // 跳过按钮
                      TextButton(
                        onPressed: _close,
                        child: Text(
                          '稍后再看',
                          style: TextStyle(
                            color: LegacyThemeColors.muted(
                              context,
                              Colors.grey[500]!,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
