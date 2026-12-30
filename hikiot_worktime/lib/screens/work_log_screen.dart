import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/constants/constants.dart';
import '../core/theme/legacy_theme_colors.dart';
import '../core/theme/theme.dart';
import '../models/attendance_anomaly.dart';
import '../models/boss_report_status.dart';
import '../models/monthly_report_balance.dart';
import '../models/today_wrap_up.dart';
import '../services/attendance_baseline_service.dart';
import '../services/boss_credentials_service.dart';
import '../services/boss_hours_auto_refresh_service.dart';
import '../services/boss_login_coordinator.dart';
import '../services/boss_session_runner.dart';
import '../services/daily_attendance_repository.dart';
import '../services/monthly_report_balance_service.dart';
import '../services/storage_service.dart';
import '../services/weekly_report_plan_service.dart';
import '../services/weekly_report_submit_service.dart';
import '../services/work_log_repository.dart';
import '../services/work_log_submit_service.dart';
import '../utils/attendance_anomaly_detector.dart';
import '../utils/calendar_mark_merge.dart';
import '../utils/date_helper.dart';
import '../utils/haptic_utils.dart';
import '../utils/perf_frame_probe.dart';
import '../utils/work_log_auditor_lookup.dart';
import '../utils/work_log_csv_parser.dart';
import '../utils/work_log_edit_script.dart';
import '../utils/work_log_project_list_lookup.dart';
import '../utils/work_time_calculator.dart';
import '../widgets/attendance_anomaly_banner.dart';
import '../widgets/attendance_correction_dialog.dart';
import '../widgets/boss_constants_dialog.dart';
import '../widgets/monthly_report_balance_dialog.dart';
import '../widgets/quick_action_capsule.dart';
import '../widgets/week_strip.dart';
import '../widgets/weekly_report_dialog.dart';
import '../widgets/work_log_auditor_picker_dialog.dart';
import '../widgets/work_log_confirm_dialog.dart';
import '../widgets/work_log_edit_dialog.dart';
import '../widgets/work_log_project_picker_dialog.dart';
import 'work_report_webview_screen.dart';

/// 顶栏「···」更多操作菜单项
enum _WorkLogMenuAction { loginBoss, editConstants, openWeb }

/// 工作日志填报页
///
/// 职责：展示某一天的填报素材（CSV 内容 + 实际打卡工时），并提供一键复制。
/// 解析、存储、工时合并全部在 [WorkLogRepository]，本页只做展示与交互。
class WorkLogScreen extends StatefulWidget {
  const WorkLogScreen({
    super.key,
    this.repository,
    this.dailyRepository,
    this.bossAutoRefresh,
    this.monthlyBalanceService,
    this.isActive = true,
  });
  final WorkLogRepository? repository;
  final DailyAttendanceRepository? dailyRepository;
  final BossHoursAutoRefreshService? bossAutoRefresh;
  final MonthlyReportBalanceService? monthlyBalanceService;
  final bool isActive;

  @override
  State<WorkLogScreen> createState() => WorkLogScreenState();
}

class WorkLogScreenState extends State<WorkLogScreen> {
  late final WorkLogRepository _repository;
  late final BossHoursAutoRefreshService _bossAutoRefresh;
  double? _reportedHours;
  bool _reportedConfirmed = false;
  bool _reportedRecordKnown = false;
  bool _bossRefreshing = false;
  bool _bossUnavailable = false;
  bool _balanceLoading = false;
  MonthlyCarryoverSummary? _monthlyCarryoverSummary;
  int _balanceSummarySeq = 0;
  int _bossReadSeq = 0;
  int _bossQuerySeq = 0;
  final GlobalKey<WeekStripState> _weekStripKey = GlobalKey();

  DateTime _selectedDate = DateHelper.getWorkDate();
  WorkLogDraft? _draft;
  AttendanceAnomalyContext? _anomalyContext;
  AttendanceAnomaly? _currentAnomaly;
  String? _sourceName;
  DateTime? _importedAt;
  int _totalCount = 0;
  bool _hasStartedLoading = false;
  bool _loading = true;

  /// App 创建成功后记住的 BOSS 记录 ID；有它才能保证编辑的是原记录。
  String? _submittedObjectId;
  BossWorkLogRecord? _submittedRecord;
  bool _editingSubmitted = false;

  /// BOSS 提交配置是否已就绪。未就绪时提交必然失败，因此在界面上前置提示。
  bool _bossConfigured = false;

  /// 加载序号。切换日期会发起新的工时请求，而先发的请求可能后返回，
  /// 不做丢弃就会出现「日期栏显示 8-7、内容却是 8-6」的错位。
  int _loadSeq = 0;

  @override
  void initState() {
    super.initState();
    _repository =
        widget.repository ??
        WorkLogRepository(dailyRepository: widget.dailyRepository);
    _bossAutoRefresh =
        widget.bossAutoRefresh ?? BossHoursAutoRefreshService.shared;
    StorageService.bossHoursChanges.addListener(_onBossHoursChanged);
    if (widget.isActive) {
      _reload();
    } else {
      _loading = false;
    }
  }

  /// 供外部（主框架切换 tab 时）触发刷新。
  Future<void> refreshData() => _reload();

  /// 从今日页或月度页纠正工时后，一键跳转对齐华天已提交日报（绝不静默提交）。
  Future<void> openForBossAlignment(
    DateTime date, {
    double? suggestedHours,
    bool openWeb = false,
  }) async {
    if (_submitting || _editingSubmitted) return;
    setState(() => _selectedDate = date);
    final expectedLoad = _loadSeq + 1;
    await _reload(queryBoss: false);
    if (!mounted ||
        expectedLoad != _loadSeq ||
        _loading ||
        _submitting ||
        _editingSubmitted ||
        !DateHelper.isSameDay(_selectedDate, date)) {
      return;
    }
    await _readReportedHours();
    if (!mounted) return;
    if (!openWeb && _submittedObjectId != null) {
      await _editSubmittedLog(prefillHours: suggestedHours);
    } else {
      await _openReportSystem();
    }
  }

  /// 从今日卡片进入对应日期，复用既有互斥、登录与提交确认。
  Future<void> handleWrapUpAction(
    DateTime date,
    TodayWrapUpAction action,
  ) async {
    if (_submitting || _editingSubmitted) return;
    setState(() => _selectedDate = date);
    final expectedLoad = _loadSeq + 1;
    await _reload(queryBoss: action != TodayWrapUpAction.reviewLog);
    if (!mounted ||
        expectedLoad != _loadSeq ||
        _loading ||
        _submitting ||
        _editingSubmitted ||
        !DateHelper.isSameDay(_selectedDate, date)) {
      return;
    }
    switch (action) {
      case TodayWrapUpAction.importCsv:
        await _importCsv();
      case TodayWrapUpAction.loginBoss:
        await _loginBossFromConfig();
      case TodayWrapUpAction.reviewLog:
        await _submitLog();
      case TodayWrapUpAction.viewLog:
        if (_submittedObjectId != null) {
          await _editSubmittedLog();
        } else {
          await _openReportSystem();
        }
      case TodayWrapUpAction.refresh:
      case TodayWrapUpAction.checkAttendance:
        break;
    }
  }

  @override
  void dispose() {
    StorageService.bossHoursChanges.removeListener(_onBossHoursChanged);
    super.dispose();
  }

  /// 缓存通知只复读本地，避免“刷新→通知→再次请求”的循环。
  void _onBossHoursChanged() {
    if (!mounted || !widget.isActive) return;
    _weekStripKey.currentState?.refresh();
    unawaited(_readReportedHours());
    unawaited(_refreshMonthlyCarryoverSummary());
  }

  /// 仅读本地缓存更新「整月建议」胶囊的均衡后盈余/亏欠摘要，不发起网络请求。
  Future<void> _refreshMonthlyCarryoverSummary() async {
    final seq = ++_balanceSummarySeq;
    final date = _selectedDate;
    final monthKey = DateHelper.formatMonth(date);
    try {
      final service =
          widget.monthlyBalanceService ?? MonthlyReportBalanceService();
      final snapshot = await service.load(date);
      if (!mounted ||
          seq != _balanceSummarySeq ||
          DateHelper.formatMonth(_selectedDate) != monthKey) {
        return;
      }
      final next = snapshot.isReady
          ? MonthlyReportBalance.describeCarryover(
              snapshot.plan!,
              isFinalMonthEnd: snapshot.isFinalMonthEnd,
            )
          : null;
      if (_monthlyCarryoverSummary?.compactText != next?.compactText ||
          _monthlyCarryoverSummary?.kind != next?.kind ||
          _monthlyCarryoverSummary?.exceedsLimit != next?.exceedsLimit) {
        setState(() => _monthlyCarryoverSummary = next);
      }
    } catch (_) {
      if (!mounted ||
          seq != _balanceSummarySeq ||
          DateHelper.formatMonth(_selectedDate) != monthKey) {
        return;
      }
      if (_monthlyCarryoverSummary != null) {
        setState(() => _monthlyCarryoverSummary = null);
      }
    }
  }

  Future<void> _readReportedHours() async {
    final seq = ++_bossReadSeq;
    final date = _selectedDate;
    final key = DateHelper.formatDate(date);
    try {
      final storage = StorageService();
      final display = await storage.loadBossMonthDisplay(
        DateHelper.formatMonth(date),
      );
      if (!mounted ||
          !display.consistent ||
          seq != _bossReadSeq ||
          !DateHelper.isSameDay(date, _selectedDate)) {
        return;
      }
      setState(() {
        _reportedHours = display.hours[key];
        _reportedConfirmed = display.confirmed.contains(key);
        final id = display.records[key];
        _reportedRecordKnown = id != null;
        if (_submittedObjectId != id) _submittedRecord = null;
        _submittedObjectId = id;
      });
    } catch (_) {
      if (mounted &&
          seq == _bossReadSeq &&
          DateHelper.isSameDay(date, _selectedDate)) {
        setState(() => _bossUnavailable = true);
      }
    }
  }

  /// 核对所选日期的 BOSS 工时：今天走短窗（30 秒），历史日期复用 15 分钟有效缓存。
  Future<void> refreshBossHoursSilently({
    DateTime? date,
    bool force = false,
  }) async {
    final target = date ?? _selectedDate;
    final seq = ++_bossQuerySeq;
    final isToday = DateHelper.isSameDay(target, DateHelper.getWorkDate());
    final effectiveMaxAge = isToday
        ? _bossAutoRefresh.passiveMaxAge
        : _bossAutoRefresh.maxAge;
    if (!force &&
        await _bossAutoRefresh.hasFreshConfirmedDate(
          target,
          maxAge: effectiveMaxAge,
        )) {
      if (!mounted ||
          seq != _bossQuerySeq ||
          !DateHelper.isSameDay(target, _selectedDate)) {
        return;
      }
      await _readReportedHours();
      if (mounted &&
          seq == _bossQuerySeq &&
          DateHelper.isSameDay(target, _selectedDate) &&
          (_bossRefreshing || _bossUnavailable)) {
        setState(() {
          _bossRefreshing = false;
          _bossUnavailable = false;
        });
      }
      return;
    }
    if (mounted && DateHelper.isSameDay(target, _selectedDate)) {
      setState(() {
        _bossRefreshing = true;
        _bossUnavailable = false;
      });
    }
    var available = false;
    try {
      final result = await _bossAutoRefresh.refreshDate(
        target,
        force: force,
        maxAge: effectiveMaxAge,
      );
      available = result.isOk && result.value != null;
      if (!mounted ||
          seq != _bossQuerySeq ||
          !DateHelper.isSameDay(target, _selectedDate)) {
        return;
      }
      await _readReportedHours();
      // 成功写入已通过 bossHoursChanges 通知周条；此处再刷新会重复读整周。
    } catch (_) {
      available = false;
    } finally {
      if (mounted &&
          seq == _bossQuerySeq &&
          DateHelper.isSameDay(target, _selectedDate)) {
        setState(() {
          _bossRefreshing = false;
          _bossUnavailable = !available;
        });
      }
    }
  }

  Future<void> _reload({
    bool forceBoss = false,
    bool queryBoss = true,
    bool forceAttendance = false,
    bool refreshWeekStrip = true,
  }) async {
    final seq = ++_loadSeq;
    final showInitialSpinner = !_hasStartedLoading && _draft == null;
    setState(() {
      _hasStartedLoading = true;
      if (showInitialSpinner) _loading = true;
    });

    // 固定本次要加载的日期：等待期间用户可能又翻了一页
    final date = _selectedDate;
    final switchedDate = _draft?.date != DateHelper.formatDate(date);
    final switchedMonth =
        _draft != null &&
        !_draft!.date.startsWith(DateHelper.formatMonth(date));
    if (switchedDate) {
      _reportedHours = null;
      _reportedConfirmed = false;
      _reportedRecordKnown = false;
      _bossUnavailable = false;
      _submittedObjectId = null;
      _submittedRecord = null;
      _currentAnomaly = null;
      if (switchedMonth) _monthlyCarryoverSummary = null;
    }

    try {
      // 第一阶段：只读本地缓存（CSV + 月度已缓存工时），0 网络延迟立即渲染界面。
      final local = await _repository.loadLocalSnapshot(date);
      final (sourceName, importedAt) = await _repository.loadMeta();
      final constants = await StorageService().loadBossConstants();
      // 已经有更新的一次加载在跑，本次结果作废
      if (!mounted || seq != _loadSeq) return;

      // 仅在导入、强刷或外部数据变动时清空周条缓存；同周内切日期保留周条缓存。
      if (refreshWeekStrip) {
        _weekStripKey.currentState?.refresh();
      }
      setState(() {
        _draft = local.draft;
        _sourceName = sourceName;
        _importedAt = importedAt;
        _totalCount = local.totalCount;
        _bossConfigured = constants['projectId']?.isNotEmpty == true;
        _loading = false;
      });
      unawaited(_refreshCurrentDayAnomaly(date, seq));
      unawaited(_readReportedHours());
      unawaited(_refreshMonthlyCarryoverSummary());
      if (queryBoss) {
        unawaited(refreshBossHoursSilently(date: date, force: forceBoss));
      }

      // 第二阶段：历史已确认日期跳过冗余日请求；当天/缓存缺失/显式下拉才静默刷新工时。
      final shouldFetchRemoteHours =
          forceAttendance ||
          _repository.hasCustomWorkHoursLoader ||
          !local.isConfirmedHistory;
      if (!shouldFetchRemoteHours) return;

      final freshHours = await _repository.loadRemoteHours(date);
      if (!mounted ||
          seq != _loadSeq ||
          !DateHelper.isSameDay(date, _selectedDate)) {
        return;
      }
      final hoursChanged =
          freshHours.hours != local.draft.hours.hours ||
          freshHours.checkIn != local.draft.hours.checkIn ||
          freshHours.checkOut != local.draft.hours.checkOut;
      setState(() {
        _draft = WorkLogDraft(
          date: local.draft.date,
          entry: local.draft.entry,
          hours: freshHours,
        );
      });
      unawaited(_refreshCurrentDayAnomaly(date, seq));
      if (!_repository.hasCustomWorkHoursLoader && hoursChanged) {
        _weekStripKey.currentState?.refresh();
      }
    } catch (_) {
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _loading = false;
        if (_draft?.date != DateHelper.formatDate(date)) _draft = null;
      });
      _showMessage('日志加载失败，请下拉刷新');
    }
  }

  /// 周条选中某一天。
  Future<void> _selectDate(DateTime date) async {
    if (DateHelper.formatDate(date) == DateHelper.formatDate(_selectedDate)) {
      return;
    }
    setState(() => _selectedDate = date);
    await _reload(refreshWeekStrip: false);
  }

  /// 导入 CSV。
  ///
  /// 读文件字节而非路径文本，是为了在解析前显式按 UTF-8 解码，
  /// 避免不同导出工具带 BOM 或系统默认编码不一致导致中文乱码。
  Future<void> _importCsv() async {
    try {
      final result = await FilePicker.pickFiles(
        type: FileType.any,
        withData: true,
      );
      if (result == null || result.files.isEmpty) return;

      final picked = result.files.single;
      final bytes =
          picked.bytes ??
          (picked.path != null ? await File(picked.path!).readAsBytes() : null);
      if (bytes == null) {
        _showMessage('读取文件失败');
        return;
      }

      final content = utf8.decode(bytes, allowMalformed: true);
      final imported = await _repository.importFromCsv(
        content,
        sourceName: picked.name,
      );

      await _reload();
      if (!mounted) return;
      _showMessage(
        '已导入 ${imported.importedCount} 条'
        '（${imported.firstDate} ~ ${imported.lastDate}）',
      );
    } on WorkLogCsvException catch (e) {
      _showMessage('导入失败：${e.message}');
    } catch (e) {
      _showMessage('导入失败：$e');
    }
  }

  Future<void> _copy(String label, String value) async {
    await Clipboard.setData(ClipboardData(text: value));
    HapticUtils.lightImpact();
    if (!mounted) return;
    _showMessage('已复制$label');
  }

  /// 编辑 BOSS 提交配置。
  ///
  /// 关掉对话框后一律以存储为准重新判定，而不是只在「保存」时置位——
  /// 对话框里也可以清除配置，只认保存的话清除后引导卡片不会重新出现。
  Future<void> _editBossConstants() async {
    final saved = await BossConstantsDialog.show(context);
    final constants = await StorageService().loadBossConstants();
    if (!mounted) return;

    setState(() {
      _bossConfigured = constants['projectId']?.isNotEmpty == true;
    });
    if (saved) _showMessage('配置已保存，现在可以一键提交了');
  }

  /// 打开日志系统网页（登录、查看、排查用）。
  Future<void> _openReportSystem({bool autoSubmit = false}) async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => WorkReportWebViewScreen(
          fillDate: _selectedDate,
          autoSubmit: autoSubmit,
        ),
      ),
    );
    if (!mounted) return;
    await _reload();
  }

  /// 提交互斥锁。BOSS 不做幂等校验，重复提交会静默产生重复日志。
  bool _submitting = false;
  String? _weeklyProgress;

  Future<void> _submitWeek() async {
    if (_loading || _submitting || _editingSubmitted || _balanceLoading) return;
    setState(() {
      _submitting = true;
      _weeklyProgress = '正在核对历史日报…';
    });
    final storage = StorageService();
    final balance =
        widget.monthlyBalanceService ?? MonthlyReportBalanceService();
    final planner = WeeklyReportPlanService(
      storage: storage,
      repository: _repository,
      balanceService: balance,
    );
    try {
      var needsLogin = false;
      Future<void> refreshMonth(DateTime month) async {
        if (!mounted || !widget.isActive) return;
        final result = await _bossAutoRefresh.refreshIfStale(month);
        needsLogin =
            needsLogin || result.failureReason == BossSessionStatus.noSession;
      }

      final selectedDate = _selectedDate;
      final authRevision = await storage.loadAuthRevision();
      var plan = await planner.load(
        targetDate: selectedDate,
        refreshMonth: refreshMonth,
      );
      if (!mounted || !widget.isActive) return;
      if (needsLogin) {
        if (!await _promptBossLogin() || !mounted || !widget.isActive) return;
        plan = await planner.load(
          targetDate: selectedDate,
          refreshMonth: (month) async {
            if (mounted && widget.isActive) {
              await _bossAutoRefresh.refreshIfStale(month, force: true);
            }
          },
        );
      }
      if (!mounted || !widget.isActive) return;
      if (plan.blockedReason case final reason?) {
        if (plan.blockingAnomalies.isNotEmpty) {
          await WeeklyReportDialog.showBlockedAnomalies(
            context: context,
            message: reason,
            anomalies: plan.blockingAnomalies,
            onCorrect: (anomaly) async {
              await _openDurationCorrectionForDate(
                DateTime.parse(anomaly.dateStr),
              );
            },
            onDismiss: (anomaly) async {
              await _dismissAnomalyForDate(
                DateTime.parse(anomaly.dateStr),
                anomaly,
              );
            },
          );
        } else {
          await WeeklyReportDialog.notice(context, reason);
        }
        return;
      }
      if (plan.rows.isEmpty) {
        _showMessage(
          plan.excludedTodayReason != null
              ? '当前周没有待填日报（今日打卡尚未完成，已自动跳过）'
              : '当前周没有待填日报',
        );
        return;
      }
      final scope = plan.scope;
      if (scope == null || await storage.loadAuthRevision() != authRevision) {
        _showMessage('当前账号尚未确认，请重新进入日志后重试');
        return;
      }
      if (!mounted || !widget.isActive) return;
      setState(() => _weeklyProgress = '正在核对项目和审核人…');
      BossWriteIdentity? preparedIdentity;
      final constants = await _prepareWeeklyConstants(
        plan,
        scope,
        (value) => preparedIdentity = value,
        storage: storage,
      );
      final writeIdentity = preparedIdentity;
      if (writeIdentity != null &&
          (writeIdentity.authRevision != authRevision ||
              writeIdentity.scope != scope)) {
        _showMessage('账号尚未确认，请重新登录');
        return;
      }
      if (await storage.loadAuthRevision() != authRevision) {
        _showMessage('账号尚未确认，请重新登录');
        return;
      }
      if (constants == null || !mounted || !widget.isActive) return;
      if (!await WeeklyReportDialog.confirm(
            context: context,
            plan: plan,
            constantsByProject: constants,
          ) ||
          !mounted ||
          !widget.isActive) {
        return;
      }
      setState(() => _weeklyProgress = '正在逐日填报…');
      final progressStatus = ValueNotifier<String>('正在连接华天后台…');
      final WeeklyReportSubmitOutcome? completed;
      try {
        completed = await WeeklyReportDialog.runWithProgress(
          context,
          () => _submitConfirmedWeek(
            plan,
            constants,
            expectedScope: scope,
            expectedAuthRevision: authRevision,
            preparedIdentity: writeIdentity,
            storage: storage,
            balance: balance,
            progressStatus: progressStatus,
          ),
          status: progressStatus,
        );
      } finally {
        progressStatus.dispose();
      }
      if (completed == null || !mounted || !widget.isActive) return;
      await _readReportedHours();
      if (!mounted || !widget.isActive) return;
      await WeeklyReportDialog.showResult(context, completed);
    } catch (_) {
      _showMessage('周日报流程中断，请刷新华天工时后核对填报结果');
    } finally {
      _submitting = false;
      _weeklyProgress = null;
      if (mounted) setState(() {});
    }
  }

  Future<Map<String, Map<String, String>>?> _prepareWeeklyConstants(
    WeeklyReportPlan plan,
    String scope,
    void Function(BossWriteIdentity?) onIdentity, {
    required StorageService storage,
  }) async {
    final projects = plan.rows.map((row) => row.entry.projectName).toSet();
    // 若所有项目本地已存在完整可信配置且当前账号已有已知 BOSS 身份，
    // 跳过确认前的无头 WebView 冷启动，留到确认提交时的单次会话内直接核验身份。
    final credentials = BossCredentialsService(storage: storage);
    final hasKnownBossUser =
        await credentials.boundUserName(scope) != null ||
        await credentials.loadForCurrentScope() != null;
    if (hasKnownBossUser) {
      final localResult = <String, Map<String, String>>{};
      var allComplete = true;
      for (final project in projects) {
        final local = await WorkLogSubmitService.loadCompleteLocalConstants(
          project,
          storage: storage,
        );
        if (local == null) {
          allComplete = false;
          break;
        }
        localResult[project] = local;
      }
      if (allComplete) {
        onIdentity(null);
        return localResult;
      }
    }

    final resolved = await BossSessionRunner.run((controller) async {
      final service = WorkLogSubmitService(controller);
      onIdentity(await service.captureWriteIdentity());
      return {
        for (final project in projects)
          project: await service.resolveConstants(project),
      };
    }, expectedScope: scope);
    if (!mounted || !widget.isActive) return null;
    final resolutions = resolved.value;
    if (!resolved.isOk || resolutions == null) {
      _showMessage('未能连接华天，请检查登录后重试');
      return null;
    }

    final result = <String, Map<String, String>>{};
    for (final MapEntry(key: project, value: resolution)
        in resolutions.entries) {
      if (!resolution.hasConstants && !resolution.needsProjectPick) {
        await WeeklyReportDialog.notice(
          context,
          '$project · ${resolution.reason ?? '请先确认项目提交配置'}',
        );
        return null;
      }
      var constants = resolution.constants ?? const <String, String>{};
      var auditors = resolution.auditors;
      if (resolution.needsProjectPick) {
        final picked = await WorkLogProjectPickerDialog.show(
          context: context,
          csvProjectName: project,
          constants: constants,
          projects: resolution.projects,
        );
        if (!mounted || !widget.isActive || !picked.confirmed) return null;
        if (picked.project case final selected?) {
          constants = WorkLogSubmitService.constantsForProject(
            constants,
            selected,
          );
        }
        auditors = await _ensureAuditors(
          const [],
          projectId: constants['projectId'] ?? '',
          expectedScope: scope,
        );
        if (!mounted || !widget.isActive) return null;
        // 重新选定项目后，用该项目的审核人候选供用户确认。
        constants = {...constants, 'auditor': '', 'auditorName': ''};
      }
      if ((constants['auditor'] ?? '').isEmpty) {
        final picked = await WorkLogAuditorPickerDialog.pick(
          context: context,
          constants: constants,
          auditors: auditors,
        );
        if (!mounted || !widget.isActive || picked == null) return null;
        constants = picked;
      }
      if ((constants['projectId'] ?? '').isEmpty) {
        _showMessage('请先在提交配置中确认 $project 的项目');
        return null;
      }
      result[project] = constants;
    }
    return result;
  }

  Future<WeeklyReportSubmitOutcome?> _submitConfirmedWeek(
    WeeklyReportPlan approved,
    Map<String, Map<String, String>> constants, {
    required String expectedScope,
    required int expectedAuthRevision,
    required BossWriteIdentity? preparedIdentity,
    required StorageService storage,
    required MonthlyReportBalanceService balance,
    required ValueNotifier<String> progressStatus,
  }) async {
    final ordered = approved.rows.toList()
      ..sort((a, b) => a.entry.date.compareTo(b.entry.date));
    final orderedDates = ordered.map((row) => row.entry.date).toList();
    final approvedToday = DateHelper.getWorkDate(now: balance.now);

    // 仅在进入无头会话前对本次涉及的 1~2 个月做一次快照校验，避免逐日全历史重算。
    if (!mounted ||
        !widget.isActive ||
        await storage.loadAuthRevision() != expectedAuthRevision ||
        await storage.loadBossCredentialScope() != expectedScope) {
      return WeeklyReportSubmitOutcome.notStarted(
        orderedDates,
        '账号尚未确认，请重新登录',
      );
    }
    final affectedMonths = orderedDates
        .map((date) => date.substring(0, 7))
        .toSet();
    for (final monthKey in affectedMonths) {
      final snapshot = approved.snapshotsByMonth[monthKey];
      if (snapshot == null || !await balance.isCurrent(snapshot)) {
        return WeeklyReportSubmitOutcome.notStarted(
          orderedDates,
          '填报数据或会话已变化，请重新核对方案',
        );
      }
    }
    final batchStartBossRevision = StorageService.bossHoursRevision;

    WeeklyReportSubmitOutcome? progress;
    BossWriteIdentity? liveIdentity;
    final createdObjectIds = <String, String>{};
    var batchPersisted = false;
    var closed = false;

    final result = await BossSessionRunner.run<WeeklyReportSubmitOutcome>(
      (controller) async {
        final service = WorkLogSubmitService(
          controller,
          storage: storage,
          monthlyBalanceService: balance,
        );
        // 步骤 A：在单次无头会话内实时核验网页账号身份。
        final identity = await service.captureWriteIdentity();
        if (identity == null ||
            identity.scope != expectedScope ||
            identity.authRevision != expectedAuthRevision ||
            (preparedIdentity != null && identity != preparedIdentity)) {
          return WeeklyReportSubmitOutcome.notStarted(
            orderedDates,
            '账号尚未确认，请重新登录',
          );
        }
        liveIdentity = identity;

        // 步骤 B：提交前统一并发查 1 次所有待填日期（3 并发异步 XHR），全为 0 才开写。
        if (!closed) {
          progressStatus.value = '正在核对 ${ordered.length} 天已填状态…';
        }
        final preflight = await service.queryExistingHoursBatch(
          orderedDates,
          expectedUserId: identity.userId,
          stopOnFailure: true,
          stopOnNonZero: true,
        );
        if (!preflight.ok) {
          return WeeklyReportSubmitOutcome.notStarted(
            orderedDates,
            preflight.reason == 'noSession'
                ? '华天登录已失效，请重新登录后核对'
                : '未能确认待填日期的已填状态，本次已暂缓，未写入任何日志',
          );
        }
        final alreadyDate = orderedDates.firstWhere(
          (date) => (preflight.hours[date] ?? 0) > 0,
          orElse: () => '',
        );
        if (alreadyDate.isNotEmpty) {
          await storage.saveBossHoursForDatesBatch(
            preflight.hours,
            expectedRevision: batchStartBossRevision,
            expectedScope: identity.scope,
            expectedAuthRevision: identity.authRevision,
          );
          batchPersisted = true;
          return WeeklyReportSubmitOutcome.fromResults(
            attempted: {
              alreadyDate: WorkLogSubmitResult(
                status: WorkLogSubmitStatus.alreadySubmitted,
                existingHours: preflight.hours[alreadyDate],
              ),
            },
            unattemptedDates: orderedDates.where((d) => d != alreadyDate),
            message: '$alreadyDate 在华天已有日报，本次未写入任何日志，请刷新后重新生成方案',
          );
        }

        // 步骤 C：逐日连续异步写入（遇错即停，中途不重算全历史、不刷盘、不发广播）。
        var rowIndex = 0;
        final completed = await WeeklyReportSubmitService.submit(
          rows: ordered,
          isActive: () =>
              !closed && BossSessionRunner.isActionActive(controller),
          onProgress: (snapshot) {
            if (!closed && BossSessionRunner.isActionActive(controller)) {
              progress = snapshot;
            }
          },
          constantsByProject: constants,
          canSubmit: (_) async {
            if (!mounted ||
                !widget.isActive ||
                !DateHelper.isSameDay(approvedToday, balance.now) ||
                StorageService.bossHoursRevision != batchStartBossRevision) {
              return false;
            }
            return await storage.loadAuthRevision() == identity.authRevision &&
                await storage.loadBossCredentialScope() == identity.scope;
          },
          submitRow: (entry, actWork, config) async {
            rowIndex++;
            if (!closed) {
              progressStatus.value =
                  '正在提交第 $rowIndex/${ordered.length} 份 · ${entry.date}';
            }
            final rowResult = await service.submitBatchRowAsync(
              entry: entry,
              actWork: actWork,
              constants: config,
              identity: identity,
            );
            final objectId = rowResult.objectId;
            if (rowResult.status == WorkLogSubmitStatus.submitted &&
                objectId != null) {
              createdObjectIds[entry.date] = objectId;
            }
            return rowResult;
          },
        );
        if (!closed && BossSessionRunner.isActionActive(controller)) {
          progress = completed;
        }

        // 步骤 D：全部写入结束后统一并发核验 1 次，并一次性批量落盘（每受影响月仅广播 1 次）。
        final attemptedDates = completed.attempted.keys.toList();
        if (attemptedDates.isNotEmpty) {
          if (createdObjectIds.isNotEmpty &&
              await storage.loadAuthRevision() == identity.authRevision &&
              await storage.loadBossCredentialScope() == identity.scope) {
            try {
              await storage.saveWorkLogObjectIdsBatch(
                createdObjectIds,
                scope: identity.scope,
                userId: identity.userId,
              );
            } catch (_) {
              // 编辑索引写入失败不阻断工时核验落盘。
            }
          }
          final confirmedHours = <String, double>{};
          final invalidatedDates = <String>[];
          if (!closed && BossSessionRunner.isActionActive(controller)) {
            progressStatus.value = '正在统一核验填报结果…';
            final verified = await service.queryExistingHoursBatch(
              attemptedDates,
              expectedUserId: identity.userId,
              stopOnFailure: false,
            );
            for (final date in attemptedDates) {
              final verifiedHours = verified.hours[date];
              final rowRes = completed.attempted[date];
              if (verifiedHours != null &&
                  verifiedHours.isFinite &&
                  verifiedHours > 0) {
                confirmedHours[date] = verifiedHours;
              } else if (rowRes?.existingHours != null &&
                  rowRes!.existingHours!.isFinite &&
                  rowRes.existingHours! > 0) {
                confirmedHours[date] = rowRes.existingHours!;
              } else {
                invalidatedDates.add(date);
              }
            }
          } else {
            invalidatedDates.addAll(attemptedDates);
          }
          await storage.saveBossHoursForDatesBatch(
            confirmedHours,
            invalidatedDates: invalidatedDates,
            expectedRevision: batchStartBossRevision,
            expectedScope: identity.scope,
            expectedAuthRevision: identity.authRevision,
          );
          batchPersisted = true;
        }
        return completed;
      },
      expectedScope: expectedScope,
      actionTimeout: const Duration(minutes: 5),
    );
    closed = true;

    // 若外层超时或中断导致步骤 D 未执行，兜底批量保存已拿到的记录 ID 并令已尝试日期缓存失效。
    final capturedIdentity = liveIdentity;
    final interruptedAttempted = progress?.attempted.keys.toList() ?? const [];
    if (!batchPersisted &&
        capturedIdentity != null &&
        (createdObjectIds.isNotEmpty || interruptedAttempted.isNotEmpty)) {
      try {
        if (createdObjectIds.isNotEmpty &&
            await storage.loadAuthRevision() == capturedIdentity.authRevision &&
            await storage.loadBossCredentialScope() == capturedIdentity.scope) {
          await storage.saveWorkLogObjectIdsBatch(
            createdObjectIds,
            scope: capturedIdentity.scope,
            userId: capturedIdentity.userId,
          );
        }
        if (interruptedAttempted.isNotEmpty) {
          await storage.saveBossHoursForDatesBatch(
            const {},
            invalidatedDates: interruptedAttempted,
            expectedRevision: batchStartBossRevision,
            expectedScope: capturedIdentity.scope,
            expectedAuthRevision: capturedIdentity.authRevision,
          );
        }
      } catch (_) {}
    }

    if (!mounted) return null;
    return result.value ??
        progress ??
        WeeklyReportSubmitOutcome.notStarted(
          orderedDates,
          result.status == BossSessionStatus.noSession
              ? '华天登录已失效，请重新登录后核对'
              : '未能开始逐日填报，请刷新后核对方案',
        );
  }

  /// 就地提交当天日志，**不跳转网页**。
  ///
  /// 提交必须在 BOSS 网页会话里发（凭据在页面请求体内，不能落到 APP，
  /// 见 docs/踩坑记录.md 3.12），但那是实现约束——用户点的是「提交日志」，
  /// 没道理让他看着网页跳进跳出。这里走后台无头会话，只在真的没登录时
  /// 才引导去网页登录一次。
  Future<void> _submitLog() async {
    if (_loading) return;
    if (_submitting) {
      _showMessage('正在提交中，请稍候');
      return;
    }

    final draft = _draft;
    final entry = draft?.entry;
    if (entry == null) {
      _showMessage('CSV 中没有这一天的记录');
      return;
    }

    _submitting = true;
    final perfTicket = PerfFrameProbe.begin('report_submit');
    setState(() {});
    try {
      await _runHeadlessSubmit(entry, draft!);
    } finally {
      unawaited(PerfFrameProbe.end(perfTicket));
      _submitting = false;
      if (mounted) setState(() {});
    }
  }

  /// 读取并编辑 App 创建过的那条 BOSS 日志。
  Future<void> _editSubmittedLog({double? prefillHours}) async {
    if (_loading) return;
    final objectId = _submittedObjectId;
    if (objectId == null || _editingSubmitted || _submitting) return;

    _editingSubmitted = true;
    if (mounted) setState(() {});
    try {
      BossWriteIdentity? editIdentity;
      _showMessage('正在读取 BOSS 已提交日志…');
      Future<BossSessionResult<BossWorkLogRecord>> loadRecord() {
        return BossSessionRunner.run<BossWorkLogRecord>((controller) async {
          final service = WorkLogSubmitService(controller);
          editIdentity = await service.captureWriteIdentity();
          if (editIdentity == null) return null;
          return service.loadSubmittedLog(objectId, identity: editIdentity!);
        });
      }

      var loaded = await loadRecord();
      if (!mounted) return;
      if (loaded.status == BossSessionStatus.noSession) {
        if (!await _promptBossLogin() || !mounted) return;
        loaded = await loadRecord();
        if (!mounted) return;
      }
      final record = loaded.value;
      if (!loaded.isOk || record == null) {
        _showMessage('未能确认原日志，请先在当前 BOSS 账号的我的工作日志中打开该记录');
        return;
      }

      setState(() => _submittedRecord = record);
      final edited = await WorkLogEditDialog.show(
        context: context,
        record: record,
        initialHoursOverride: prefillHours,
      );
      if (edited == null || !mounted) return;

      _showMessage('正在保存修改…');
      Future<BossSessionResult<WorkLogUpdateResult>> updateRecord() {
        return BossSessionRunner.run<WorkLogUpdateResult>((controller) {
          return WorkLogSubmitService(controller).updateSubmittedLog(
            record: record,
            identity: editIdentity!,
            title: edited.title,
            content: edited.content,
            actWork: edited.actWork,
          );
        });
      }

      var updated = await updateRecord();
      if (!mounted) return;
      if (updated.status == BossSessionStatus.noSession) {
        if (!await _promptBossLogin() || !mounted) return;
        updated = await updateRecord();
        if (!mounted) return;
      }
      final result = updated.value;
      if (!updated.isOk || result == null) {
        _showMessage('网络通信不稳定，修改结果无法确认，请勿立即重试');
        return;
      }

      switch (result.status) {
        case WorkLogUpdateStatus.updated:
        case WorkLogUpdateStatus.readbackDiffers:
          final updatedData = {...record.rawData, ...?result.readback};
          setState(() {
            _submittedRecord = BossWorkLogRecord(
              objectId: objectId,
              rawData: updatedData,
            );
          });
          _weekStripKey.currentState?.refresh();
          if (result.status == WorkLogUpdateStatus.updated) {
            _showMessage('修改成功，已重新读取原日志确认');
          } else {
            final actual = WorkTimeCalculator.formatHours(result.hours!);
            _showMessage(
              '${result.message}。输入 ${edited.actWork} 小时，BOSS 当前 $actual 小时，请核对日志',
            );
          }
          unawaited(
            refreshBossHoursSilently(
              date: DateTime.parse(record.date),
              force: true,
            ),
          );
          return;
        case WorkLogUpdateStatus.deferred:
          _showMessage(result.message ?? '网络通信不稳定，本次已暂缓修改');
          return;
        case WorkLogUpdateStatus.failed:
          _showMessage('修改失败：${result.message ?? 'BOSS 未保存修改'}');
          return;
      }
    } finally {
      _editingSubmitted = false;
      if (mounted) setState(() {});
    }
  }

  Future<void> _runHeadlessSubmit(
    WorkLogEntry entry,
    WorkLogDraft draft, {
    bool allowLogin = true,
  }) async {
    _showMessage('正在后台连接 BOSS…');

    BossWriteIdentity? preparedIdentity;
    final prepared = await PerfFrameProbe.measure(
      'boss.submit.prepare',
      () => BossSessionRunner.run<_SubmitPreparation>((controller) async {
        final service = WorkLogSubmitService(controller);
        preparedIdentity = await service.captureWriteIdentity();
        if (preparedIdentity == null) {
          return const _SubmitPreparation.failed('无法确认当前账号', null);
        }
        final existingHours = await service.queryAndCacheExistingHours(
          draft.date,
          identity: preparedIdentity,
        );
        if (existingHours == null || existingHours > 0) {
          return _SubmitPreparation.preflightBlocked(existingHours);
        }

        final resolution = await service.resolveConstants(entry.projectName);
        // 项目清单扫到了就还有救——让用户自己挑一个即可，不该在这里就判死刑。
        // 只有连清单带配置都拿不到，才轮到诊断。
        if (!resolution.hasConstants && !resolution.needsProjectPick) {
          final (conclusion, report) = await service.collectDiagnostics(
            entry.projectName,
          );
          return _SubmitPreparation.failed(
            resolution.reason ?? conclusion,
            report,
          );
        }
        return _SubmitPreparation(
          constants: resolution.constants,
          existingHours: existingHours,
          needsProjectPick: resolution.needsProjectPick,
          projects: resolution.projects,
          auditors: resolution.auditors,
        );
      }),
    );

    if (!mounted) return;

    if (prepared.status == BossSessionStatus.noSession) {
      if (allowLogin && await _promptBossLogin() && mounted) {
        await _runHeadlessSubmit(entry, draft, allowLogin: false);
      } else if (!allowLogin) {
        _showMessage('已登录，但后台会话尚未就绪，请稍后再试');
      }
      return;
    }
    final prep = prepared.value;
    if (!prepared.isOk || prep == null) {
      _showMessage('连接 BOSS 失败，请稍后重试');
      return;
    }
    if (prep.preflightBlocked) {
      final existingHours = prep.existingHours;
      if (existingHours != null && existingHours > 0) {
        _showMessage(
          '${draft.date} 已在 BOSS 填报 '
          '${WorkTimeCalculator.formatHours(existingHours)} 小时，本次未重复提交',
        );
      } else {
        _showMessage('网络通信不稳定，未能确认 ${draft.date} 是否已提交，本次已暂缓');
      }
      return;
    }
    if (prep.constants == null && !prep.needsProjectPick) {
      await Clipboard.setData(ClipboardData(text: prep.diagnostics ?? ''));
      if (!mounted) return;
      _showMessage('${prep.conclusion ?? '未取到项目信息'}（诊断已复制到剪贴板）');
      return;
    }

    // CSV 的项目名在 BOSS 里没有同名项目：先让用户从全量清单里挑出正确的那个。
    // 替他猜等于把「静默绑错项目」换身衣服重来一遍，且更难被发现。
    var constants = prep.constants ?? const <String, String>{};
    var auditors = prep.auditors;
    if (prep.needsProjectPick) {
      final picked = await WorkLogProjectPickerDialog.pickAndBind(
        context: context,
        csvProjectName: entry.projectName,
        constants: constants,
        projects: prep.projects,
      );
      if (!mounted) return;
      if (picked == null) {
        _showMessage(
          prep.projects.isEmpty
              ? '已取消提交。请在「提交配置」里手工填写正确的项目 ID'
              : '已取消提交。若清单里没有正确的项目，可在「提交配置」里手工填 ID',
        );
        return;
      }
      // 项目刚确认后，按真实 ID 查询；预选配置的审核人可能来自其他项目。
      constants = await WorkLogSubmitService.bindConstants({
        ...picked,
        'auditor': '',
        'auditorName': '',
      }, entry.projectName);
      auditors = await _ensureAuditors(
        const [],
        projectId: constants['projectId'] ?? '',
      );
      if (!mounted) return;
    }

    // 面向公司真实系统，绝不静默提交；工时也在这里允许调整。
    // 用户在确认框里点「改选」时回到对应的选择框，改完再回来重新核对一遍——
    // 改了项目或审核人还接着用上一屏的核对结果，等于没核对。
    String actWork;
    MonthlyReportSnapshot? monthlyBalance;
    var currentDraft = draft;
    while (true) {
      // 改项目后也会回到这里，审核人确认完成之前不能继续提交。
      if ((constants['auditor'] ?? '').isEmpty) {
        final preferred = WorkLogSubmitService.preferredAuditor(auditors);
        final picked = preferred == null
            ? await WorkLogAuditorPickerDialog.pick(
                context: context,
                constants: constants,
                auditors: auditors,
              )
            : WorkLogSubmitService.constantsForAuditor(constants, preferred);
        if (!mounted) return;
        if (picked == null) {
          _showMessage(
            auditors.isEmpty
                ? '未查到该项目的审核人，请在 BOSS 核对项目审核人设置，或在「提交配置」里手工填写'
                : '已取消提交，请确认该项目的审核人后再提交',
          );
          return;
        }
        constants = await WorkLogSubmitService.bindConstants(
          picked,
          entry.projectName,
        );
        if (!mounted) return;
      }
      final outcome = await WorkLogConfirmDialog.show(
        context: context,
        date: currentDraft.date,
        entry: entry,
        hours: currentDraft.hours,
        existingHours: prep.existingHours,
        constants: constants,
        // **永远给「改选」**。以前是「扫到候选才给」，结果清单一空，用户就被
        // 卡在一个没有任何出路的确认框上（他的原话：不知道该怎么处理了）。
        // 候选空不是「不能改」，只是「这一趟没扫到」——点了现场重扫即可。
        canChangeProject: true,
        canChangeAuditor: true,
        canCorrectDuration: true,
        anomaly: _currentAnomaly,
        balanceService: widget.monthlyBalanceService,
      );
      if (outcome == null || !mounted) return;

      if (outcome.correctDuration) {
        await _openDurationCorrectionForDate(
          DateTime.parse(currentDraft.date),
          promptBossAlignment: false,
        );
        if (!mounted) return;
        currentDraft = _draft ?? currentDraft;
        continue;
      }

      if (outcome.changeProject) {
        final projects = await _ensureProjects(prep);
        if (!mounted) return;
        final picked = await WorkLogProjectPickerDialog.pickAndBind(
          context: context,
          csvProjectName: entry.projectName,
          constants: constants,
          projects: projects,
          purpose: ProjectPickPurpose.change,
        );
        if (!mounted) return;
        if (picked != null) {
          final changed = picked['projectId'] != constants['projectId'];
          constants = picked;
          if (changed) {
            auditors = await _ensureAuditors(
              const [],
              projectId: constants['projectId'] ?? '',
            );
            if (!mounted) return;
          }
        }
        continue;
      }

      if (outcome.changeAuditor) {
        auditors = await _ensureAuditors(
          auditors,
          projectId: constants['projectId'] ?? '',
        );
        if (!mounted) return;
        final picked = await WorkLogAuditorPickerDialog.pick(
          context: context,
          constants: constants,
          auditors: auditors,
        );
        if (!mounted) return;
        if (picked != null) {
          constants = await WorkLogSubmitService.bindConstants(
            picked,
            entry.projectName,
          );
          if (!mounted) return;
        }
        continue;
      }

      actWork = outcome.actWork!;
      monthlyBalance = outcome.monthlyBalance;
      break;
    }

    final identity = preparedIdentity;
    if (identity == null) return;
    _showMessage('正在提交…');
    final result = await BossSessionRunner.run<WorkLogSubmitResult>((
      controller,
    ) async {
      return WorkLogSubmitService(controller).submit(
        entry: entry,
        actWork: actWork,
        constants: constants,
        identity: identity,

        monthlyBalance: monthlyBalance,
      );
    });

    if (!mounted) return;
    final outcome = result.value;
    if (result.isOk && outcome != null) {
      switch (outcome.status) {
        case WorkLogSubmitStatus.submitted:
          _showMessage(outcome.message ?? '提交成功');
          await _reload(forceBoss: true);
          return;
        case WorkLogSubmitStatus.alreadySubmitted:
          final hours = outcome.existingHours;
          _showMessage(
            hours == null
                ? '${draft.date} 已有日志，本次未重复提交'
                : '${draft.date} 已在 BOSS 填报 '
                      '${WorkTimeCalculator.formatHours(hours)} 小时，本次未重复提交',
          );
          await _reload(forceBoss: true);
          return;
        case WorkLogSubmitStatus.deferred:
          _showMessage(outcome.message ?? '网络通信不稳定，本次已暂缓提交');
          return;
        case WorkLogSubmitStatus.failed:
          _showMessage('提交失败：${outcome.message ?? '未知错误'}');
          return;
      }
    }
    _showMessage('提交结果待核实，请先刷新当日已填记录');
  }

  /// 拿项目清单：准备阶段已经扫到就直接用，扫空了就现场再扫一次（带重试）。
  ///
  /// 准备阶段为了不拖慢正常提交，已绑定时只扫一次不等待（`retries: 0`），
  /// 扫空是常事。但用户主动点「改选」时的诉求是明确的——**他就是要一份清单**，
  /// 这时候多等两秒远比给他一个空列表强。
  Future<List<BossProject>> _ensureProjects(_SubmitPreparation prep) async {
    if (prep.projects.isNotEmpty) return prep.projects;

    _showMessage('正在扫描 BOSS 项目清单…');
    final result = await BossSessionRunner.run<List<BossProject>>(
      (controller) => WorkLogSubmitService(controller).listProjects(),
    );
    return result.value ?? const [];
  }

  /// 候选只属于当前项目；改项目时传空列表，重新建立后台会话查询。
  Future<List<BossAuditor>> _ensureAuditors(
    List<BossAuditor> auditors, {
    required String projectId,
    String? expectedScope,
  }) async {
    if (auditors.isNotEmpty) return auditors;

    _showMessage('正在查询项目审核人…');
    final result = await BossSessionRunner.run<List<BossAuditor>>(
      (controller) =>
          WorkLogSubmitService(controller).lookupAuditors(projectId: projectId),
      expectedScope: expectedScope,
    );
    return result.value ?? const [];
  }

  /// 后台会话拿不到登录态时，用原生面板完成一次隐藏登录。
  Future<bool> _promptBossLogin() =>
      BossLoginCoordinator.prompt(context: context, openWeb: _openReportSystem);

  Future<void> _loginBossFromConfig() async {
    final loggedIn = await BossLoginCoordinator.prompt(
      context: context,
      openWeb: _openReportSystem,
      successMessage: 'BOSS 登录成功，之后可直接提交日志',
      forceManual: true,
    );
    if (loggedIn && mounted) unawaited(refreshBossHoursSilently());
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 3)),
    );
  }

  /// 刷新当前选中日期的本地考勤异常状态（0 次网络请求）。
  Future<void> _refreshCurrentDayAnomaly(DateTime date, int seq) async {
    try {
      final storage = StorageService();
      final teamNo = await storage.loadTeamNo();
      if (teamNo == null || teamNo.isEmpty) {
        if (mounted && seq == _loadSeq) {
          setState(() {
            _currentAnomaly = null;
          });
        }
        return;
      }
      final dateStr = DateHelper.formatDate(date);
      final monthKey = DateHelper.formatMonth(date);
      final monthly = await storage.loadMonthlyData(teamNo, monthKey);
      final marks = await storage.loadCalendarMarks(teamNo);
      var row = monthly?[dateStr];
      final mark = marks[dateStr];
      if (mark != null) {
        row = CalendarMarkMerge.applyMark(row ?? const {}, mark);
      }
      final anomalyContext = await AttendanceBaselineService(
        storage: storage,
      ).loadContext(teamNo: teamNo);
      if (!mounted ||
          seq != _loadSeq ||
          !DateHelper.isSameDay(date, _selectedDate)) {
        return;
      }
      final anomaly = row == null
          ? null
          : AttendanceAnomalyDetector.detectDay(
              dateStr: dateStr,
              dayData: row,
              baseline: anomalyContext.baseline,
              settings: anomalyContext.settings,
            );
      setState(() {
        _anomalyContext = anomalyContext;
        _currentAnomaly = anomaly;
      });
    } catch (_) {
      // 异常检测失败不阻断工作日志基础展示。
    }
  }

  /// 在工作日志页直接打开某日的双模式「修改上班时长」弹层并同步本地缓存与华天对齐提示。
  Future<void> _openDurationCorrectionForDate(
    DateTime date, {
    bool promptBossAlignment = true,
  }) async {
    final storage = StorageService();
    final teamNo = await storage.loadTeamNo();
    if (teamNo == null || teamNo.isEmpty) {
      _showMessage('尚未确认考勤团队，请先同步考勤');
      return;
    }
    final dateStr = DateHelper.formatDate(date);
    final monthKey = DateHelper.formatMonth(date);
    final monthly = await storage.loadMonthlyData(teamNo, monthKey);
    final marks = await storage.loadCalendarMarks(teamNo);
    final rawRow =
        monthly?[dateStr] ??
        <String, dynamic>{
          'type': date.weekday <= 5
              ? AppConstants.typeWorkday
              : AppConstants.typeRestDay,
          'hours': _draft?.date == dateStr ? (_draft?.hours.hours ?? 0.0) : 0.0,
          'checkIn': _draft?.date == dateStr ? _draft?.hours.rawCheckIn : null,
          'checkOut': _draft?.date == dateStr
              ? _draft?.hours.rawCheckOut
              : null,
          'isManual': false,
        };
    final mark = marks[dateStr];
    final mergedRow = mark == null
        ? Map<String, dynamic>.from(rawRow)
        : CalendarMarkMerge.applyMark(rawRow, mark);
    final anomalyContext =
        _anomalyContext ??
        await AttendanceBaselineService(storage: storage).loadContext(
          teamNo: teamNo,
        );
    if (!mounted) return;
    final anomaly = AttendanceAnomalyDetector.detectDay(
      dateStr: dateStr,
      dayData: mergedRow,
      baseline: anomalyContext.baseline,
      settings: anomalyContext.settings,
    );

    final selected = await AttendanceCorrectionDialog.show(
      context: context,
      date: date,
      dayData: mergedRow,
      anomaly: anomaly,
      baseline: anomalyContext.baseline,
    );
    if (selected == null || !mounted) return;

    Map<String, dynamic>? updatedMark;
    if (selected.restoreOriginal) {
      updatedMark = CalendarMarkMerge.stripCorrectionFields(marks[dateStr]);
      if (updatedMark == null) {
        marks.remove(dateStr);
      } else {
        marks[dateStr] = updatedMark;
      }
      await storage.saveCalendarMarks(teamNo, marks);
    } else {
      updatedMark = selected.isDirectHours
          ? CalendarMarkMerge.buildHoursCorrectionMark(
              existingMark: marks[dateStr],
              hours: selected.directHours!,
            )
          : CalendarMarkMerge.buildTimeCorrectionMark(
              existingMark: marks[dateStr],
              checkIn: selected.checkIn,
              checkOut: selected.checkOut,
            );
      await storage.saveSingleCalendarMark(teamNo, dateStr, updatedMark);
    }

    // 同步回写既有月度缓存中的该行，确保同会话切页立即一致。
    if (monthly != null && monthly.containsKey(dateStr)) {
      final copy = monthly.map(
        (k, v) => MapEntry(k, Map<String, dynamic>.from(v)),
      );
      if (selected.restoreOriginal) {
        final holidayPlan = await storage.getHolidayPlan(date.year);
        final defaultType =
            holidayPlan[dateStr] ??
            (date.weekday <= 5
                ? AppConstants.typeWorkday
                : AppConstants.typeRestDay);
        final restored = CalendarMarkMerge.restoreDefault(
          copy[dateStr]!,
          defaultType,
        );
        copy[dateStr] = updatedMark == null
            ? restored
            : CalendarMarkMerge.applyMark(restored, updatedMark);
      } else {
        copy[dateStr] = CalendarMarkMerge.applyMark(
          copy[dateStr]!,
          updatedMark!,
        );
      }
      await storage.saveMonthlyData(teamNo, monthKey, copy);
    }

    if (!mounted) return;
    await _reload(queryBoss: false, refreshWeekStrip: true);
    if (!mounted) return;
    _showMessage(
      selected.restoreOriginal ? '已恢复 $dateStr 原始海康打卡' : '已保存 $dateStr 纠正工时',
    );

    if (!promptBossAlignment) return;
    final finalRow = updatedMark == null
        ? CalendarMarkMerge.restoreDefault(
            mergedRow,
            date.weekday <= 5
                ? AppConstants.typeWorkday
                : AppConstants.typeRestDay,
          )
        : CalendarMarkMerge.applyMark(rawRow, updatedMark);
    final newHours = CalendarMarkMerge.effectiveHours(finalRow);
    if (newHours > 0) {
      final mismatch = await AttendanceCorrectionDialog.checkBossMismatch(
        dateStr: dateStr,
        correctedHours: newHours,
        storage: storage,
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
      if (action == BossAlignmentAction.editExistingLog) {
        if (!DateHelper.isSameDay(_selectedDate, date)) {
          setState(() => _selectedDate = date);
          await _reload(queryBoss: false);
          if (!mounted) return;
        }
        await _readReportedHours();
        if (!mounted) return;
        if (_submittedObjectId != null) {
          await _editSubmittedLog(prefillHours: newHours);
        } else {
          await _openReportSystem();
        }
      } else if (action == BossAlignmentAction.openBossWeb) {
        await _openReportSystem();
      }
    }
  }

  /// 在工作日志页对问题日期执行「确认如实记录」消标。
  Future<void> _dismissAnomalyForDate(
    DateTime date,
    AttendanceAnomaly anomaly,
  ) async {
    final storage = StorageService();
    final teamNo = await storage.loadTeamNo();
    if (teamNo == null || teamNo.isEmpty) return;
    final dateStr = DateHelper.formatDate(date);
    final marks = await storage.loadCalendarMarks(teamNo);
    final signature = AttendanceAnomalyDetector.punchSignature(
      checkIn: anomaly.rawCheckIn,
      checkOut: anomaly.rawCheckOut,
      apiHours: anomaly.rawHours,
    );
    final markData = CalendarMarkMerge.buildDismissAnomalyMark(
      existingMark: marks[dateStr],
      punchSignature: signature,
    );
    await storage.saveSingleCalendarMark(teamNo, dateStr, markData);
    if (!mounted) return;
    await _reload(queryBoss: false, refreshWeekStrip: true);
    if (!mounted) return;
    _showMessage('已确认 $dateStr 如实记录');
  }

  /// 月度入口只预览；真正采用仍在某一天的提交确认中完成。
  Future<void> _previewMonthlyBalance() async {
    if (_balanceLoading || _submitting || _editingSubmitted) return;
    final date = _selectedDate;
    final seq = _loadSeq;
    setState(() => _balanceLoading = true);
    try {
      await _bossAutoRefresh.refreshIfStale(date);
      final snapshot =
          await (widget.monthlyBalanceService ?? MonthlyReportBalanceService())
              .load(date);
      if (!mounted ||
          seq != _loadSeq ||
          !DateHelper.isSameDay(date, _selectedDate)) {
        return;
      }
      final nextSummary = snapshot.isReady
          ? MonthlyReportBalance.describeCarryover(
              snapshot.plan!,
              isFinalMonthEnd: snapshot.isFinalMonthEnd,
            )
          : null;
      if (_monthlyCarryoverSummary?.compactText != nextSummary?.compactText ||
          _monthlyCarryoverSummary?.kind != nextSummary?.kind ||
          _monthlyCarryoverSummary?.exceedsLimit != nextSummary?.exceedsLimit) {
        setState(() => _monthlyCarryoverSummary = nextSummary);
      }
      await MonthlyReportBalanceDialog.show(
        context: context,
        snapshot: snapshot,
        onCorrectAnomaly: (anomaly) async {
          await _openDurationCorrectionForDate(DateTime.parse(anomaly.dateStr));
        },
        onDismissAnomaly: (anomaly) async {
          await _dismissAnomalyForDate(
            DateTime.parse(anomaly.dateStr),
            anomaly,
          );
        },
      );
    } catch (_) {
      _showMessage('暂未取得整月数据，请同步考勤和华天工时后重试');
    } finally {
      if (mounted) setState(() => _balanceLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final busy = _loading || _submitting || _editingSubmitted;

    return Scaffold(
      appBar: AppBar(
        backgroundColor: colors.surface,
        foregroundColor: colors.onSurface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                '工作日志',
                style: TextStyle(fontSize: 19, fontWeight: FontWeight.w600),
              ),
              if (_totalCount > 0) ...[
                const SizedBox(width: 8),
                Text(
                  '已载入 $_totalCount 条',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w400,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: [
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: TextButton(
              onPressed: _weeklyProgress == null ? _importCsv : null,
              style: TextButton.styleFrom(
                backgroundColor: colors.surfaceContainerLow,
                foregroundColor: colors.primary,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                minimumSize: const Size(0, 32),
                shape: const StadiumBorder(),
                textStyle: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                ),
              ),
              child: const Text('导入 CSV'),
            ),
          ),
          PopupMenuButton<_WorkLogMenuAction>(
            icon: const Icon(Icons.more_horiz_rounded),
            tooltip: '更多操作',
            enabled: _weeklyProgress == null,
            onSelected: _handleMenuAction,
            itemBuilder: (_) => const [
              PopupMenuItem(
                value: _WorkLogMenuAction.loginBoss,
                child: Row(
                  children: [
                    Icon(Icons.manage_accounts_outlined, size: 18),
                    SizedBox(width: 10),
                    Text('BOSS 登录与密码记忆'),
                  ],
                ),
              ),
              PopupMenuItem(
                value: _WorkLogMenuAction.editConstants,
                child: Row(
                  children: [
                    Icon(Icons.tune, size: 18),
                    SizedBox(width: 10),
                    Text('BOSS 提交配置'),
                  ],
                ),
              ),
              PopupMenuDivider(),
              PopupMenuItem(
                value: _WorkLogMenuAction.openWeb,
                child: Row(
                  children: [
                    Icon(Icons.open_in_browser_outlined, size: 18),
                    SizedBox(width: 10),
                    Text('打开 BOSS 网页'),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
      // 未访问的隐藏页不构建周条，避免它在 initState 中读取整周缓存。
      body: !_hasStartedLoading
          ? const SizedBox.shrink()
          : _loading
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: () => _reload(forceAttendance: true, forceBoss: true),
              child: SingleChildScrollView(
                key: const ValueKey('work-log-scroll'),
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (!_bossConfigured) ...[
                      _buildConfigPrompt(),
                      const SizedBox(height: 12),
                    ],
                    RepaintBoundary(
                      child: WeekStrip(
                        key: _weekStripKey,
                        selectedDate: _selectedDate,
                        onDateSelected: (date) {
                          if (!_submitting && !_editingSubmitted) {
                            _selectDate(date);
                          }
                        },
                        loadWeek: _repository.loadWeek,
                      ),
                    ),
                    const SizedBox(height: 12),
                    _buildQuickActionsRow(busy: busy),
                    const SizedBox(height: 12),
                    if (_currentAnomaly != null) ...[
                      AttendanceAnomalyBanner(
                        anomaly: _currentAnomaly!,
                        onCorrectDuration: () =>
                            _openDurationCorrectionForDate(_selectedDate),
                        onDismissAnomaly: () => _dismissAnomalyForDate(
                          _selectedDate,
                          _currentAnomaly!,
                        ),
                      ),
                      const SizedBox(height: 12),
                    ],
                    RepaintBoundary(child: _buildReportPreviewCard()),
                  ],
                ),
              ),
            ),
      bottomNavigationBar: _buildSubmitBar(),
    );
  }

  void _handleMenuAction(_WorkLogMenuAction action) {
    switch (action) {
      case _WorkLogMenuAction.loginBoss:
        unawaited(_loginBossFromConfig());
      case _WorkLogMenuAction.editConstants:
        unawaited(_editBossConstants());
      case _WorkLogMenuAction.openWeb:
        unawaited(_openReportSystem());
    }
  }

  /// 方案 B 快捷双胶囊条：整月建议 + 批量填本周，一眼可见且不挤占底栏。
  Widget _buildQuickActionsRow({required bool busy}) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final carryover = _monthlyCarryoverSummary;
    final Color? carryoverColor = carryover == null
        ? null
        : carryover.exceedsLimit
        ? colors.error
        : switch (carryover.kind) {
            MonthlyCarryoverKind.balanced => null,
            MonthlyCarryoverKind.surplus => colors.primary,
            MonthlyCarryoverKind.deficit =>
              dark ? const Color(0xFFFFB74D) : const Color(0xFFE65100),
          };
    return Row(
      children: [
        Expanded(
          child: QuickActionCapsule(
            key: const ValueKey('work-log-monthly-balance-action'),
            icon: Icons.balance_outlined,
            title: '整月建议',
            subtitle: carryover?.compactText ?? '余额与配平',
            subtitleColor: carryoverColor,
            loading: _balanceLoading,
            onTap: _balanceLoading ? null : _previewMonthlyBalance,
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: QuickActionCapsule(
            key: const ValueKey('work-log-weekly-submit-action'),
            icon: Icons.date_range_outlined,
            title: '批量填本周',
            subtitle: _weeklyProgress ?? '当前周均衡补填',
            onTap: busy || _balanceLoading ? null : _submitWeek,
          ),
        ),
      ],
    );
  }

  /// 底部单行双按钮栏：左带字次操作（打开 BOSS 网页），右主按钮（提交/编辑日志）。
  Widget _buildSubmitBar() {
    final colors = Theme.of(context).colorScheme;
    final canSubmit = _draft?.hasEntry == true;
    final date = _selectedDate;
    final canEdit = _submittedObjectId != null;
    final canViewReported = !canEdit && (_reportedHours ?? 0) > 0;
    final busy = _loading || _submitting || _editingSubmitted;

    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
        decoration: BoxDecoration(
          color: colors.surface,
          border: Border(top: BorderSide(color: colors.outlineVariant)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 不能提交时说明原因，而不是只把按钮置灰让人猜
            if (!canSubmit && !canEdit && !canViewReported)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  _totalCount == 0
                      ? '请先导入日志 CSV'
                      : 'CSV 中没有 ${DateHelper.formatDate(date)} 的记录',
                  style: TextStyle(
                    fontSize: 12,
                    color: colors.onSurfaceVariant,
                  ),
                  textAlign: TextAlign.center,
                ),
              ),
            Row(
              children: [
                OutlinedButton.icon(
                  onPressed: _weeklyProgress == null ? _openReportSystem : null,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: colors.onSurface,
                    side: BorderSide(color: colors.outlineVariant),
                    minimumSize: const Size(0, 48),
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    textStyle: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  icon: const Icon(Icons.open_in_browser_outlined, size: 16),
                  label: const Text('BOSS'),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: busy
                        ? null
                        : canEdit
                        ? () {
                            unawaited(HapticUtils.lightImpact());
                            _editSubmittedLog();
                          }
                        : canViewReported
                        ? () {
                            unawaited(HapticUtils.lightImpact());
                            _openReportSystem();
                          }
                        : canSubmit
                        ? () {
                            unawaited(HapticUtils.lightImpact());
                            _submitLog();
                          }
                        : null,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(0, 48),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      textStyle: const TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    icon: busy && _weeklyProgress == null
                        ? const SizedBox(
                            width: 17,
                            height: 17,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Icon(
                            canEdit
                                ? Icons.edit_note
                                : canViewReported
                                ? Icons.open_in_browser
                                : Icons.send_rounded,
                            size: 17,
                          ),
                    label: Text(
                      _submitting && _weeklyProgress == null
                          ? '提交中…'
                          : _editingSubmitted
                          ? '保存修改中…'
                          : canEdit
                          ? '编辑 ${date.month}月${date.day}日 已提交日志'
                          : canViewReported
                          ? '已填报 · 打开 BOSS 查看'
                          : '提交 ${date.month}月${date.day}日 日志',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// BOSS 提交配置未就绪时的扁平柔和引导条。
  ///
  /// 刻意**不**把「手工填三个 ID」当主入口：正常打开一次日志系统，
  /// APP 会在后台从网页会话里自己学到。手工填写只作为学不到时的兜底。
  Widget _buildConfigPrompt() {
    final colors = Theme.of(context).colorScheme;
    return Container(
      decoration: BoxDecoration(
        color: LegacyThemeColors.panel(context, AppColors.warningLight),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.warning.withValues(alpha: 0.65)),
      ),
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.auto_fix_high, size: 19, color: AppColors.warningDark),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'BOSS 提交配置未就绪',
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: AppColors.warningDark,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '可直接在后台登录；首次提交时 App 会自动获取项目和审核人，'
                      '不需要先打开 BOSS 网页。',
                      style: TextStyle(
                        fontSize: 12,
                        color: AppColors.warningDark,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerRight,
            child: Wrap(
              alignment: WrapAlignment.end,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 6,
              runSpacing: 6,
              children: [
                TextButton(
                  onPressed: _editBossConstants,
                  style: TextButton.styleFrom(
                    foregroundColor: colors.onSurfaceVariant,
                  ),
                  child: const Text('手工填写', style: TextStyle(fontSize: 12)),
                ),
                FilledButton.icon(
                  onPressed: _loginBossFromConfig,
                  icon: const Icon(Icons.login, size: 15),
                  label: const Text('登录 BOSS', style: TextStyle(fontSize: 12)),
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 合一式「日报确认单」卡片：上半区为工时与 BOSS 填报状态，下半区为日志内容。
  Widget _buildReportPreviewCard() {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;

    final report = BossReportStatus(
      hours: _reportedHours,
      confirmed: _reportedConfirmed && !_bossUnavailable && !_bossRefreshing,
      hasKnownRecord: _reportedRecordKnown,
    );
    final hours = _draft?.hours;
    final hasHours = hours?.hasData == true;
    // 复用工时计算器的格式化规则（浮点截断两位，不四舍五入）。
    final display = hasHours
        ? WorkTimeCalculator.formatHours(hours!.hours!)
        : '--';

    final entry = _draft?.entry;
    final submitted = _submittedRecord;
    final headerTint = Color.alphaBlend(
      colors.primary.withValues(alpha: dark ? 0.14 : 0.06),
      colors.surfaceContainerLow,
    );

    return Container(
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 上半区：打卡工时与 BOSS 填报状态
          Container(
            decoration: BoxDecoration(
              color: headerTint,
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(15),
              ),
            ),
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      // 保持「打卡工时」与数字在同一个祖先 Column 内，便于核对与测试定位。
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Wrap(
                            spacing: 6,
                            runSpacing: 2,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                '打卡工时',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: colors.onSurfaceVariant,
                                ),
                              ),
                              if (hours?.hasManualCorrection == true)
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 1.5,
                                  ),
                                  decoration: BoxDecoration(
                                    color: colors.primary.withValues(
                                      alpha: dark ? 0.25 : 0.12,
                                    ),
                                    borderRadius: BorderRadius.circular(99),
                                  ),
                                  child: Text(
                                    '已纠正',
                                    style: TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.w600,
                                      color: colors.primary,
                                    ),
                                  ),
                                ),
                              InkWell(
                                key: const ValueKey(
                                  'work-log-correct-duration-btn',
                                ),
                                borderRadius: BorderRadius.circular(6),
                                onTap: _loading
                                    ? null
                                    : () => _openDurationCorrectionForDate(
                                        _selectedDate,
                                      ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 4,
                                    vertical: 2,
                                  ),
                                  child: Text(
                                    '修改时长',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: colors.primary,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          InkWell(
                            onTap: hasHours
                                ? () => _copy('工作时长', display)
                                : null,
                            borderRadius: BorderRadius.circular(6),
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerLeft,
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.baseline,
                                textBaseline: TextBaseline.alphabetic,
                                children: [
                                  Text(
                                    display,
                                    style: TextStyle(
                                      fontSize: 26,
                                      height: 1.05,
                                      fontWeight: FontWeight.w700,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                      color: hasHours
                                          ? colors.onSurface
                                          : colors.onSurfaceVariant,
                                    ),
                                  ),
                                  const SizedBox(width: 5),
                                  Text(
                                    hasHours ? '小时' : '未获取到打卡',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: colors.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          if (hasHours &&
                              (hours!.checkIn != null ||
                                  hours.checkOut != null))
                            Padding(
                              padding: const EdgeInsets.only(top: 6),
                              child: Text(
                                '上班 ${hours.checkIn ?? '--:--'} · '
                                '下班 ${hours.checkOut ?? '--:--'}',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                  color: colors.onSurfaceVariant,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 12),
                    Flexible(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          Text(
                            report.hasPositiveHours
                                ? report.state == BossReportState.reported
                                      ? 'BOSS 已填报'
                                      : '上次已填报'
                                : '华天日报',
                            style: TextStyle(
                              fontSize: 11,
                              color: colors.onSurfaceVariant,
                            ),
                            textAlign: TextAlign.right,
                          ),
                          const SizedBox(height: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 5,
                            ),
                            decoration: BoxDecoration(
                              color: report.hasPositiveHours
                                  ? colors.primary.withValues(
                                      alpha: dark ? 0.22 : 0.12,
                                    )
                                  : colors.onSurface.withValues(alpha: 0.06),
                              borderRadius: BorderRadius.circular(99),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Flexible(
                                  child: Text(
                                    report.hasPositiveHours
                                        ? '${WorkTimeCalculator.formatHours(_reportedHours!)} 小时'
                                        : report.statusText,
                                    key: const ValueKey('reported-boss-hours'),
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: report.hasPositiveHours
                                          ? colors.primary
                                          : colors.onSurfaceVariant,
                                    ),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                if (_bossRefreshing) ...[
                                  const SizedBox(width: 6),
                                  const SizedBox.square(
                                    dimension: 11,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 1.5,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                if (report.state == BossReportState.unknown &&
                    report.hasPositiveHours)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      '当前填报状态待确认',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                if (_bossUnavailable)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      '本次未能更新，保留上次记录；可登录 BOSS 后重试。',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          Divider(height: 1, color: colors.outlineVariant),
          // 下半区：日志标题、正文、项目与来源页脚
          Padding(
            padding: const EdgeInsets.all(16),
            child: entry == null
                ? _buildEmptyEntryContent()
                : _buildFilledEntryContent(
                    entry: entry,
                    submitted: submitted,
                    hoursDisplay: hasHours ? display : null,
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyEntryContent() {
    final colors = Theme.of(context).colorScheme;
    final noCsv = _totalCount == 0;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 14),
      child: Column(
        children: [
          Icon(
            Icons.description_outlined,
            size: 32,
            color: colors.onSurfaceVariant.withValues(alpha: 0.65),
          ),
          const SizedBox(height: 10),
          Text(
            noCsv ? '尚未导入日志 CSV' : 'CSV 中没有 ${_draft?.date ?? ''} 的记录',
            style: TextStyle(fontSize: 13.5, color: colors.onSurfaceVariant),
            textAlign: TextAlign.center,
          ),
          if (noCsv) ...[
            const SizedBox(height: 12),
            FilledButton.tonalIcon(
              onPressed: _importCsv,
              icon: const Icon(Icons.file_upload_outlined, size: 17),
              label: const Text('选择 CSV 文件'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildFilledEntryContent({
    required WorkLogEntry entry,
    required BossWorkLogRecord? submitted,
    required String? hoursDisplay,
  }) {
    final colors = Theme.of(context).colorScheme;
    final title = submitted?.title ?? entry.title;
    final content = submitted?.content ?? entry.content;
    final projectName = submitted?.projectName.isNotEmpty == true
        ? submitted!.projectName
        : entry.projectName;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Text(
                title.isEmpty ? '-' : title,
                style: TextStyle(
                  fontSize: 15.5,
                  height: 1.35,
                  fontWeight: FontWeight.w600,
                  color: colors.onSurface,
                ),
              ),
            ),
            const SizedBox(width: 8),
            IconButton(
              icon: const Icon(Icons.copy_rounded, size: 17),
              tooltip: '复制日志内容',
              visualDensity: VisualDensity.compact,
              style: IconButton.styleFrom(
                backgroundColor: colors.onSurface.withValues(alpha: 0.05),
                foregroundColor: colors.onSurfaceVariant,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
              onPressed: () => _copy(
                '日志内容',
                _formatCopyableLog(
                  title: title,
                  content: content,
                  projectName: projectName,
                  hoursDisplay: hoursDisplay,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Text(
          content.isEmpty ? '-' : content,
          style: TextStyle(
            fontSize: 13.5,
            height: 1.65,
            color: colors.onSurface.withValues(alpha: 0.86),
          ),
        ),
        Divider(height: 24, color: colors.outlineVariant),
        if (projectName.isNotEmpty)
          Text(
            '项目 · $projectName',
            style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        if (entry.workType.isNotEmpty ||
            entry.stage.isNotEmpty ||
            entry.activity.isNotEmpty) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              if (entry.workType.isNotEmpty) _buildNeutralTag(entry.workType),
              if (entry.stage.isNotEmpty) _buildNeutralTag(entry.stage),
              if (entry.activity.isNotEmpty) _buildNeutralTag(entry.activity),
            ],
          ),
        ],
        if (_totalCount > 0) ...[
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: Text(
                  '素材：${_sourceName ?? '未知文件'}'
                  '${_importedAt == null ? '' : ' · ${DateHelper.formatDate(_importedAt!)}'}',
                  style: TextStyle(
                    fontSize: 11,
                    color: colors.onSurfaceVariant,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              TextButton(
                onPressed: _importCsv,
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 28),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: const Text('更换', style: TextStyle(fontSize: 11.5)),
              ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _buildNeutralTag(String label) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: colors.onSurface.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(99),
      ),
      child: Text(
        label,
        style: TextStyle(fontSize: 11, color: colors.onSurfaceVariant),
      ),
    );
  }

  String _formatCopyableLog({
    required String title,
    required String content,
    required String projectName,
    required String? hoursDisplay,
  }) {
    final lines = <String>[
      if (title.isNotEmpty) '标题：$title',
      if (content.isNotEmpty) '内容：$content',
      if (projectName.isNotEmpty) '项目：$projectName',
      if (hoursDisplay != null) '工时：$hoursDisplay 小时',
    ];
    return lines.join('\n');
  }
}

/// 提交前的准备结果：要么拿到了配置和已填工时，要么带回诊断信息。
class _SubmitPreparation {
  const _SubmitPreparation({
    this.constants,
    this.existingHours,
    this.needsProjectPick = false,
    this.projects = const [],
    this.auditors = const [],
  }) : preflightBlocked = false,
       conclusion = null,
       diagnostics = null;

  const _SubmitPreparation.preflightBlocked(this.existingHours)
    : constants = null,
      preflightBlocked = true,
      needsProjectPick = false,
      projects = const [],
      auditors = const [],
      conclusion = null,
      diagnostics = null;

  const _SubmitPreparation.failed(this.conclusion, this.diagnostics)
    : constants = null,
      existingHours = null,
      preflightBlocked = false,
      needsProjectPick = false,
      projects = const [],
      auditors = const [];

  final Map<String, String>? constants;
  final double? existingHours;
  final bool preflightBlocked;
  final String? conclusion;
  final String? diagnostics;

  /// CSV 的项目名在 BOSS 里没有同名项目，提交前要先让用户从清单里挑一个。
  final bool needsProjectPick;

  /// 从 BOSS 爬到的全量项目清单；供选择框列出，也决定确认框给不给「改选」。
  final List<BossProject> projects;

  /// 扫到的审核人候选；同样既供选择框，也决定确认框给不给「改选」。
  final List<BossAuditor> auditors;
}
