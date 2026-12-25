import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../core/theme/theme.dart';
import '../services/app_update_service.dart';
import '../services/daily_attendance_repository.dart';
import '../services/hikiot_api_client.dart';
import 'daily_hours_screen.dart';
import 'monthly_calendar_screen.dart';
import 'settings_screen.dart';
import 'work_log_screen.dart';
import '../utils/startup_refresh_coordinator.dart';
import '../widgets/home_button.dart';
import '../widgets/app_update_dialog.dart';
import '../models/today_wrap_up.dart';
import '../services/platform_capabilities.dart';
import '../utils/haptic_utils.dart';
import '../services/monthly_report_balance_service.dart';
import '../widgets/monthly_report_reminder.dart';

/// 主框架页面 - 包含底部导航栏
class MainScreen extends StatefulWidget {
  final String token;
  final HikiotApiClient? apiClient;
  final DailyAttendanceRepository? dailyRepository;
  final MonthlyReportBalanceService? monthlyBalanceService;

  const MainScreen({
    super.key,
    required this.token,
    this.apiClient,
    this.dailyRepository,
    this.monthlyBalanceService,
  });

  @override
  State<MainScreen> createState() => _MainScreenState();
}

class _MainScreenState extends State<MainScreen> with WidgetsBindingObserver {
  int _currentIndex = 0;
  bool _startupReady = false;
  bool _startupRefreshing = true;
  final AppUpdateService _appUpdateService = AppUpdateService();
  late final HikiotApiClient _apiClient;
  late final DailyAttendanceRepository _dailyRepository;

  final GlobalKey<MonthlyCalendarScreenState> _monthlyKey = GlobalKey();
  final GlobalKey<DailyHoursScreenState> _dailyKey = GlobalKey();
  final GlobalKey<WorkLogScreenState> _workLogKey = GlobalKey();
  final GlobalKey<MonthlyReportReminderState> _reportReminderKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    final sessionToken = widget.token;
    _apiClient = widget.apiClient ?? HikiotApiClient(token: sessionToken);
    _dailyRepository =
        widget.dailyRepository ??
        DailyAttendanceRepository(
          loadDailyAttendance: (token, date, personNo) {
            // 每日与月度共享当前会话的在途请求；其它身份不复用此 client。
            final api = token == sessionToken
                ? _apiClient
                : HikiotApiClient(token: token);
            return api.getDailyAttendance(date, personNo);
          },
        );
    WidgetsBinding.instance.addObserver(this);
    // 应用启动时自动刷新数据
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_runStartupRefresh());
      unawaited(_checkForUpdateSilently());
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_refreshVisibleBossData());
    }
  }

  Future<void> _refreshVisibleBossData() async {
    if (_currentIndex == 2) {
      await _workLogKey.currentState?.refreshBossHoursSilently();
    }
    if (_currentIndex == 1) {
      await _monthlyKey.currentState?.refreshBossHoursSilently();
    }
  }

  Future<void> _checkForUpdateSilently() async {
    if (!_appUpdateService.isSupported) return;
    try {
      await _appUpdateService.cleanupStaleDownloads();
      final update = await _appUpdateService.checkForUpdate();
      if (!mounted ||
          update == null ||
          ModalRoute.of(context)?.isCurrent != true) {
        return;
      }
      await showAppUpdateDialog(
        context: context,
        service: _appUpdateService,
        update: update,
      );
      if (mounted) await _reportReminderKey.currentState?.refresh();
    } catch (_) {
      // 启动期检查失败必须静默，不能让 GitHub 网络影响核心功能。
    }
  }

  Future<void> _runStartupRefresh() async {
    try {
      await StartupRefreshCoordinator.run(
        initializeSession: () async {
          await _monthlyKey.currentState?.initializeUserContext();
        },
        refreshDaily: () async {
          await _dailyKey.currentState?.refreshData();
          if (mounted) {
            setState(() {
              _startupReady =
                  _monthlyKey.currentState?.isUserContextReady ?? false;
            });
          }
        },
        refreshMonthly: () async {
          await _monthlyKey.currentState?.refreshStartupMonth();
        },
        isMounted: () => mounted,
        isSessionReady: () =>
            _monthlyKey.currentState?.isUserContextReady ?? false,
      );
      if (!mounted) return;
      if (!(_monthlyKey.currentState?.isUserContextReady ?? false)) {
        setState(() => _startupReady = false);
        // 首次资料加载失败时展示已有错误和重试入口，避免留在空白首页。
        if (_currentIndex == 0 && ModalRoute.of(context)?.isCurrent == true) {
          setState(() => _currentIndex = 1);
        }
        return;
      }
      await _dailyKey.currentState?.refreshMonthCache();
      await _reportReminderKey.currentState?.refresh();
    } finally {
      if (mounted) setState(() => _startupRefreshing = false);
    }
  }

  int _tabRevision = 0;

  Future<void> _onTabTap(int index) async {
    // 当前页已有独立的下拉刷新入口；重复选中导航无需重新加载所有数据。
    if (index == _currentIndex) return;
    final revision = ++_tabRevision;
    if (PlatformCapabilities.supportsTodayWrapUp) {
      unawaited(HapticUtils.selectionClick());
    }
    setState(() {
      _currentIndex = index;
      if (index == 0) {
        _startupReady = _monthlyKey.currentState?.isUserContextReady ?? false;
      }
    });

    // 切换到每日页面时,刷新数据（包括从月度页面修改的手动标记）
    // 启动流程负责首次加载，导航只负责后续回到首页时同步修改。
    if (index == 0 && !_startupRefreshing && _dailyKey.currentState != null) {
      _dailyKey.currentState!.refreshData();
    }

    // 切换到每月页面时,从存储刷新数据（包括从每日页面修改的手动标记）
    final month = _monthlyKey.currentState;
    if (index == 1 && !_startupRefreshing && month != null) {
      await month.refreshFromStorage();
      if (!mounted || revision != _tabRevision || !month.mounted) return;
      final snapshot = _dailyKey.currentState?.confirmedDaySnapshot;
      if (snapshot != null) {
        await month.syncConfirmedDayFromDaily(
          snapshot.date,
          snapshot.attendanceData,
        );
      } else {
        final selectedDate = _dailyKey.currentState?.selectedDate;
        if (selectedDate != null) {
          await month.refreshDateData(selectedDate);
        }
      }
    }

    // 切换到工作日志页时刷新，确保工时与前两页口径一致
    if (index == 2 && _workLogKey.currentState != null) {
      await _workLogKey.currentState!.refreshData();
    }
    if (mounted && revision == _tabRevision && index != 3) {
      await _reportReminderKey.currentState?.refresh();
    }
  }

  /// 今日卡片直达原有导入、登录和提交确认流程，不绕过核对环节。
  Future<void> _openWrapUpTask(TodayWrapUpAction action, DateTime date) async {
    if (!mounted) return;
    ++_tabRevision;
    setState(() => _currentIndex = 2);
    await _workLogKey.currentState?.handleWrapUpAction(date, action);
  }

  /// 从今日页或月度页纠正工时后，直达工作日志页对齐华天已提交记录（需用户确认）。
  Future<void> _openWorkLogForBossAlignment(
    DateTime date, {
    double? suggestedHours,
    bool openWeb = false,
  }) async {
    if (!mounted) return;
    ++_tabRevision;
    setState(() => _currentIndex = 2);
    await _workLogKey.currentState?.openForBossAlignment(
      date,
      suggestedHours: suggestedHours,
      openWeb: openWeb,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    final dark = theme.brightness == Brightness.dark;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      key: const ValueKey('workbench-system-bars'),
      value: SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarBrightness: dark ? Brightness.dark : Brightness.light,
        statusBarIconBrightness: dark ? Brightness.light : Brightness.dark,
        systemNavigationBarColor: theme.colorScheme.surface,
        systemNavigationBarIconBrightness: dark
            ? Brightness.light
            : Brightness.dark,
      ),
      child: Scaffold(
        body: MonthlyReportReminder(
          key: _reportReminderKey,
          service: widget.monthlyBalanceService,
          autoPromptEnabled: _startupReady && !_startupRefreshing,
          child: IndexedStack(
            index: _currentIndex,
            children: [
              TickerMode(
                enabled: _currentIndex == 0,
                child: DailyHoursScreen(
                  key: _dailyKey,
                  autoLoad: false,
                  dailyRepository: _dailyRepository,
                  isActive: _currentIndex == 0 && _startupReady,
                  onWrapUpAction: _openWrapUpTask,
                  onOpenWorkLogAlignment: _openWorkLogForBossAlignment,
                ),
              ),
              TickerMode(
                enabled: _currentIndex == 1,
                child: MonthlyCalendarScreen(
                  key: _monthlyKey,
                  isActive: _currentIndex == 1,
                  token: widget.token,
                  autoInitialize: false,
                  apiClient: _apiClient,
                  onOpenWorkLogAlignment: _openWorkLogForBossAlignment,
                ),
              ),
              TickerMode(
                enabled: _currentIndex == 2,
                child: WorkLogScreen(
                  key: _workLogKey,
                  isActive: _currentIndex == 2,
                  dailyRepository: _dailyRepository,
                  monthlyBalanceService: widget.monthlyBalanceService,
                ),
              ),
              TickerMode(
                enabled: _currentIndex == 3,
                child: SettingsScreen(
                  onRestartOnboarding: () {
                    unawaited(_onTabTap(0));
                    _dailyKey.currentState?.showOnboarding();
                  },
                ),
              ),
            ],
          ),
        ),
        bottomNavigationBar: PlatformCapabilities.supportsTodayWrapUp
            ? _buildWorkbenchNavigation()
            : Container(
                decoration: BoxDecoration(
                  color: theme.colorScheme.surface,
                  boxShadow: [
                    BoxShadow(
                      color: AppColors.shadow,
                      blurRadius: 8,
                      offset: const Offset(0, -2),
                    ),
                  ],
                ),
                child: SafeArea(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 8,
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceAround,
                      children: [
                        _buildNavItem(0, Icons.today, '每日工时'),
                        _buildNavItem(1, Icons.calendar_month, '月度统计'),
                        _buildNavItem(2, Icons.edit_note, '工作日志'),
                        _buildNavItem(3, Icons.settings, '设置'),
                      ],
                    ),
                  ),
                ),
              ),
      ),
    );
  }

  Widget _buildWorkbenchNavigation() {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    const labels = ['今日', '月度', '日志', '我的'];
    const icons = [
      Icons.today_outlined,
      Icons.bar_chart_outlined,
      Icons.description_outlined,
      Icons.person_outline,
    ];
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border(top: BorderSide(color: colors.outlineVariant)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Row(
            children: [
              for (var i = 0; i < labels.length; i++)
                Expanded(
                  child: Semantics(
                    selected: i == _currentIndex,
                    child: InkWell(
                      onTap: () => _onTabTap(i),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: i == _currentIndex
                                    ? colors.primary.withValues(
                                        alpha: dark ? 0.22 : 0.11,
                                      )
                                    : Colors.transparent,
                                borderRadius: BorderRadius.circular(99),
                              ),
                              child: Icon(
                                icons[i],
                                size: 22,
                                color: i == _currentIndex
                                    ? colors.primary
                                    : colors.onSurfaceVariant,
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              labels[i],
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: i == _currentIndex
                                    ? FontWeight.w600
                                    : FontWeight.normal,
                                color: i == _currentIndex
                                    ? colors.primary
                                    : colors.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// 构建单个导航项 - 支持 Home 键风格的按压反馈
  Widget _buildNavItem(int index, IconData icon, String label) {
    final theme = Theme.of(context);
    final isSelected = _currentIndex == index;

    final color = isSelected
        ? theme.colorScheme.primary
        : theme.colorScheme.onSurface.withValues(alpha: 0.6);
    return Expanded(
      child: HomeButton(
        onPressed: () => _onTabTap(index),
        backgroundColor: isSelected
            ? theme.colorScheme.primary.withValues(alpha: 0.1)
            : Colors.transparent,
        pressedBackgroundColor: isSelected
            ? theme.colorScheme.primary.withValues(alpha: 0.1)
            : theme.colorScheme.primary.withValues(alpha: 0.05),
        pressedScale: 0.92,
        elevation: 0,
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 12),
        borderRadius: BorderRadius.circular(12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: color, size: isSelected ? 26 : 24),
            const SizedBox(height: 4),
            Text(
              label,
              style: TextStyle(
                color: color,
                fontSize: 11,
                fontWeight: isSelected ? FontWeight.w600 : FontWeight.normal,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
