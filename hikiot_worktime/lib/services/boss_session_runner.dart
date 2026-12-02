import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import 'boss_credentials_service.dart';

import '../screens/work_report_webview_screen.dart';
import '../utils/boss_login_script.dart';
import '../utils/boss_session_script.dart';
import '../utils/work_log_request_capture.dart';

/// 无头 BOSS 会话执行结果
enum BossSessionStatus {
  /// 操作已执行（成功与否由返回值表达）
  ok,

  /// 网页会话不可用：多半是没登录或登录态过期，需要用户打开网页登录
  noSession,

  /// 网页加载或脚本执行本身出错
  failed,
}

class BossSessionResult<T> {
  const BossSessionResult(this.status, [this.value]);

  final BossSessionStatus status;
  final T? value;

  bool get isOk => status == BossSessionStatus.ok;
}

class BossLoginResult {
  const BossLoginResult({
    required this.ok,
    this.message,
    this.reason,
    this.passwordAuthenticated = false,
  });

  final bool ok;
  final String? message;
  final String? reason;
  final bool passwordAuthenticated;
}

/// 在**不显示网页**的前提下执行 BOSS 网页会话内的操作
///
/// 为什么必须借助 WebView：BOSS 把凭据放在每个业务请求体里，
/// 我们刻意不把会话上下文存进 APP（见 docs/踩坑记录.md 3.12），
/// 只能就地复用页面自己发出的 `para`。
///
/// 但**「必须在网页会话里跑」不等于「必须让用户看见网页」**。
/// 同步工时、提交日志这类操作跳转到网页再跳回来，是把实现细节
/// 漏到了界面上。这里用 `HeadlessInAppWebView` 在后台加载首页、
/// 等页面自己发出带 `para` 的请求，然后执行操作，全程无跳转。
///
/// 优先复用与可见页面共享的Cookie；过期后可用当前已验证身份的安全凭据恢复。
/// 密码拒绝或需要额外认证时停止自动尝试，交回人工流程。
class BossSessionRunner {
  BossSessionRunner._();

  /// 等待会话就绪的上限。
  ///
  /// 首页要加载并发出若干带 para 的请求才算就绪，给足时间；
  /// 但也不能无限等——没登录时再等也不会有结果，应尽早退回让用户去登录。
  static const Duration sessionTimeout = Duration(seconds: 20);

  /// 在后台网页会话中执行 [action]。
  ///
  /// 会话不可用时返回 [BossSessionStatus.noSession]，由调用方决定
  /// 是提示用户去登录，还是打开可见的网页页面。
  static final Map<String, Future<BossLoginResult>> _authentication = {};

  // 每个隐藏视图独享截止时间，可见视图不受后台任务时限影响。
  static final _actionDeadlines = Expando<DateTime>();

  static bool isActionActive(InAppWebViewController controller) {
    final deadline = _actionDeadlines[controller];
    return deadline == null || DateTime.now().isBefore(deadline);
  }

  static Future<BossSessionResult<T>> run<T>(
    Future<T?> Function(InAppWebViewController controller) action, {
    Duration timeout = sessionTimeout,
    Duration actionTimeout = const Duration(seconds: 90),
    BossCredentialsService? credentialsService,
    String? expectedScope,
  }) async {
    final credentials = credentialsService ?? BossCredentialsService();
    var deadline = DateTime.now().add(timeout);
    HeadlessInAppWebView? headless;
    try {
      final scope = await credentials.currentScope().before(deadline);
      if (scope == null || (expectedScope != null && scope != expectedScope)) {
        return const BossSessionResult(BossSessionStatus.noSession);
      }
      final saved = await credentials.loadForCurrentScope().before(deadline);
      final expectedUserName =
          saved?.userName ??
          await credentials.boundUserName(scope).before(deadline);
      // 旧版仅记主账号 scope，需用户重新确认具体 BOSS 身份才能后台复用。
      if (expectedUserName == null || expectedUserName.trim().isEmpty) {
        return const BossSessionResult(BossSessionStatus.noSession);
      }
      headless = _createHeadless();
      await _start(headless, deadline);
      var probe = await _awaitSession(
        headless,
        deadline.difference(DateTime.now()),
        expectedUserName: expectedUserName,
      );
      if (probe.needsLogin && saved != null) {
        final restored = await _restoreInView(
          headless,
          saved,
          credentials,
          deadline,
        );
        if (!restored.ok) {
          return const BossSessionResult(BossSessionStatus.noSession);
        }
        probe = await _awaitSession(
          headless,
          deadline.difference(DateTime.now()),
          expectedUserName: saved.userName,
        );
      }
      final controller = probe.controller;
      if (controller == null ||
          await credentials.currentScope().before(deadline) != scope) {
        return const BossSessionResult(BossSessionStatus.noSession);
      }
      await credentials
          .bindCurrentSession(expectedScope: scope)
          .before(deadline);
      // action只执行一次；超时或未知写入结果不能触发再次认证后重放保存。
      if (!DateTime.now().isBefore(deadline)) {
        return const BossSessionResult(BossSessionStatus.failed);
      }
      if (actionTimeout <= Duration.zero) {
        return const BossSessionResult(BossSessionStatus.failed);
      }
      // 月度读取和周报会顺序请求多条记录，从业务真正开始时独立计时。
      deadline = DateTime.now().add(actionTimeout);
      _actionDeadlines[controller] = deadline;
      final value = await action(controller).before(deadline);
      if (await credentials.currentScope().before(deadline) != scope) {
        return const BossSessionResult(BossSessionStatus.failed);
      }
      return BossSessionResult(BossSessionStatus.ok, value);
    } catch (_) {
      debugPrint('[BOSS 后台会话] 执行失败（详细异常已省略）');
      return const BossSessionResult(BossSessionStatus.failed);
    } finally {
      await _dispose(headless, deadline);
    }
  }

  static Future<BossLoginResult> _restoreInView(
    HeadlessInAppWebView headless,
    BossSavedCredentials saved,
    BossCredentialsService credentials,
    DateTime deadline,
  ) async {
    final running = _authentication[saved.scope];
    if (running != null) {
      final result = await running.before(deadline);
      if (result.ok &&
          await credentials.currentScope().before(deadline) == saved.scope) {
        // 其它隐藏视图需要重新载入，才能消费刚更新的共享Cookie。
        _requireTime(deadline);
        await headless.webViewController
            ?.loadUrl(urlRequest: URLRequest(url: WebUri(WorkReportEntry.host)))
            .before(deadline);
      }
      return result;
    }
    if (!credentials.claimAutomaticAttempt(saved)) {
      return const BossLoginResult(ok: false, reason: 'automaticLoginPaused');
    }
    final future = _loginInView(
      headless,
      userName: saved.userName,
      password: saved.password,
      timeout: deadline.difference(DateTime.now()),
      totalDeadline: deadline,
    );
    _authentication[saved.scope] = future;
    try {
      final result = await future;
      if (await credentials.currentScope().before(deadline) != saved.scope) {
        return const BossLoginResult(ok: false, reason: 'identityChanged');
      }
      if (result.ok) {
        await credentials
            .bindCurrentSession(expectedScope: saved.scope)
            .before(deadline);
      } else if (_loginError(result.reason) != null) {
        final current = await credentials.loadForCurrentScope().before(
          deadline,
        );
        if (current?.userName == saved.userName &&
            current?.password == saved.password) {
          await credentials.disableAutomaticLogin(saved.scope).before(deadline);
        }
      }
      return result;
    } finally {
      if (identical(_authentication[saved.scope], future)) {
        _authentication.remove(saved.scope);
      }
    }
  }

  /// 记住密码后的只读恢复入口，不执行任何业务保存。
  static Future<bool> restoreRememberedSession({
    BossCredentialsService? credentialsService,
  }) async {
    final result = await run<bool>(
      (_) async => true,
      credentialsService: credentialsService,
    );
    return result.isOk && result.value == true;
  }

  /// 手工网页登录完成后，显式绑定当前主账号；不保存或推断密码。
  static Future<bool> bindWebSession({
    Duration timeout = sessionTimeout,
    BossCredentialsService? credentialsService,
    String? expectedScope,
  }) async {
    final credentials = credentialsService ?? BossCredentialsService();
    final deadline = DateTime.now().add(timeout);
    HeadlessInAppWebView? headless;
    try {
      final scope = await credentials.currentScope().before(deadline);
      if (scope == null || (expectedScope != null && scope != expectedScope)) {
        return false;
      }
      final saved = await credentials.loadForCurrentScope().before(deadline);
      headless = _createHeadless();
      await _start(headless, deadline);
      final probe = await _awaitSession(
        headless,
        deadline.difference(DateTime.now()),
        expectedUserName: saved?.userName,
      );
      if (probe.controller == null ||
          (probe.userCode?.trim().isEmpty ?? true) ||
          await credentials.currentScope().before(deadline) != scope) {
        return false;
      }
      await credentials
          .bindCurrentSession(expectedScope: scope, userName: probe.userCode)
          .before(deadline);
      return true;
    } catch (_) {
      return false;
    } finally {
      await _dispose(headless, deadline);
    }
  }

  /// 认证成功须等网页真实业务会话就绪；Cookie复用不等于验证了本次新密码。
  static Future<BossLoginResult> login({
    required String userName,
    required String password,
    Duration timeout = const Duration(seconds: 30),
    BossCredentialsService? credentialsService,
    String? expectedScope,
  }) async {
    final credentials = credentialsService ?? BossCredentialsService();
    final deadline = DateTime.now().add(timeout);
    HeadlessInAppWebView? headless;
    try {
      final scope = await credentials.currentScope();
      if (scope == null || (expectedScope != null && scope != expectedScope)) {
        return const BossLoginResult(
          ok: false,
          reason: 'identityNotReady',
          message: '主账号身份尚未确认，请稍后重试',
        );
      }
      headless = _createHeadless();
      await _start(headless, deadline);
      final result = await _loginInView(
        headless,
        userName: userName,
        password: password,
        timeout: timeout,
      );
      if (await credentials.currentScope() != scope) {
        return const BossLoginResult(
          ok: false,
          reason: 'identityChanged',
          message: '主账号已变化，请重新确认登录',
        );
      }
      if (result.ok) {
        await credentials.bindCurrentSession(
          expectedScope: scope,
          userName: userName.trim(),
        );
      }
      return result;
    } catch (_) {
      debugPrint('[BOSS 后台登录] 执行失败（详细异常已省略）');
      return const BossLoginResult(ok: false, message: '后台登录失败，请稍后重试');
    } finally {
      await _dispose(headless, deadline);
    }
  }

  static Future<BossLoginResult> _loginInView(
    HeadlessInAppWebView headless, {
    required String userName,
    required String password,
    required Duration timeout,
    DateTime? totalDeadline,
  }) async {
    try {
      var deadline = DateTime.now().add(timeout);
      final polling = Stopwatch()..start();
      var started = false;
      var phase = 'pageLoading';
      while (DateTime.now().isBefore(deadline)) {
        final controller = headless.webViewController;
        if (controller != null) {
          try {
            final probe = await controller
                .evaluateJavascript(
                  source: BossSessionScript.buildReadyProbe(
                    captureStoreName: WorkLogRequestCapture.storeName,
                    expectedUserName: userName.trim(),
                  ),
                )
                .before(deadline);
            final decoded = jsonDecode(probe?.toString() ?? '{}');
            if (decoded is Map) {
              if (decoded['ready'] == true) {
                return BossLoginResult(
                  ok: true,
                  passwordAuthenticated:
                      started && decoded['phase'] == 'businessSession',
                );
              }
              phase = '${decoded['phase'] ?? phase}';
              final reason = decoded['reason']?.toString();
              final error = _loginError(reason);
              if (error != null) {
                return BossLoginResult(
                  ok: false,
                  message: error,
                  reason: reason,
                );
              }
            }
            if (!started && DateTime.now().isBefore(deadline)) {
              final raw = await controller
                  .evaluateJavascript(
                    source: BossLoginScript.build(
                      userName: userName,
                      password: password,
                    ),
                  )
                  .before(deadline);
              final start = BossLoginScript.parse(raw?.toString());
              if (start.status == BossLoginStartStatus.failed) {
                final data = jsonDecode(raw?.toString() ?? '{}');
                final reason = data is Map ? data['reason']?.toString() : null;
                return BossLoginResult(
                  ok: false,
                  message: _loginError(reason) ?? start.message,
                  reason: _loginError(reason) == null ? 'pageError' : reason,
                );
              }
              if (start.status == BossLoginStartStatus.started) {
                started = true;
                phase = 'authenticating';
                deadline = totalDeadline ?? DateTime.now().add(timeout);
                polling.reset();
              }
            }
          } on TimeoutException {
            break;
          } catch (_) {
            /* 导航时可暂不可用，不打印含密码的源码异常。 */
          }
        }
        await _waitForNextProbe(deadline, polling.elapsed);
      }
      return BossLoginResult(
        ok: false,
        reason: 'timeout',
        message: phase == 'businessSession'
            ? '账号已验证，但 BOSS 业务页面尚未就绪，请稍后重试'
            : started
            ? 'BOSS 账号认证超时，请检查网络后重试'
            : 'BOSS 登录页加载超时，请检查网络后重试',
      );
    } catch (_) {
      return const BossLoginResult(
        ok: false,
        reason: 'pageError',
        message: '后台登录失败，请稍后重试',
      );
    }
  }

  // 网页只回传固定错误码，避免显示包含请求参数的服务端异常。
  static String? _loginError(Object? reason) => switch (reason) {
    'unknownUser' => 'BOSS 未找到该账号，请核对账号',
    'groupRequired' => 'BOSS 需要选择组织，请使用“网页登录”完成',
    'passwordRejected' => 'BOSS 密码不正确，请核对后重试',
    'accountLocked' => 'BOSS 登录错误次数过多，请稍后重试或联系管理员',
    'requiresWeb' => 'BOSS 需要额外确认，请使用“网页登录”完成',
    'differentUser' => 'BOSS 当前登录了其他账号，请使用“网页登录”切换账号',
    'authenticationFailed' => 'BOSS 未完成认证，请核对账号密码或稍后重试',
    _ => null,
  };

  static void _requireTime(DateTime deadline) {
    if (!DateTime.now().isBefore(deadline)) throw TimeoutException('BOSS 操作超时');
  }

  static Future<void> _start(
    HeadlessInAppWebView view,
    DateTime deadline,
  ) async {
    _requireTime(deadline);
    final startup = view.run();
    try {
      await startup.before(deadline);
    } on TimeoutException {
      // 原生启动无法取消。若稍后才创建成功，补一次释放，避免遗留隐藏页面。
      unawaited(
        startup.then<void>(
          (_) => _dispose(view, deadline),
          onError: (Object _) {},
        ),
      );
      rethrow;
    }
  }

  static Future<void> _dispose(
    HeadlessInAppWebView? view,
    DateTime deadline,
  ) async {
    if (view == null) return;
    try {
      final remaining = deadline.difference(DateTime.now());
      const cleanupLimit = Duration(seconds: 2);
      await view.dispose().timeout(
        remaining < cleanupLimit ? remaining : cleanupLimit,
      );
    } catch (_) {
      // 释放失败不能拖住在途查询，也不能改变已收到的保存结果。
      debugPrint('[BOSS 后台会话] 隐藏页面释放未确认');
    }
  }

  static HeadlessInAppWebView _createHeadless() {
    return HeadlessInAppWebView(
      initialUrlRequest: URLRequest(url: WebUri(WorkReportEntry.host)),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true,
        cacheEnabled: true,
        thirdPartyCookiesEnabled: true,
        sharedCookiesEnabled: true,
      ),
      initialUserScripts: UnmodifiableListView<UserScript>([
        UserScript(
          injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
          forMainFrameOnly: false,
          source: WorkLogRequestCapture.buildHookScript(),
        ),
      ]),
    );
  }

  /// 轮询等待认证完成且页面发出当前会话的业务请求，返回可用的控制器。
  ///
  /// 不能只等 `onLoadStop`：页面加载完之后才会陆续发业务请求，
  /// 而我们要的 `para` 正是从那些请求里来的。
  static Future<_BossSessionProbe> _awaitSession(
    HeadlessInAppWebView headless,
    Duration timeout, {
    String? expectedUserName,
  }) async {
    final deadline = DateTime.now().add(timeout);
    final polling = Stopwatch()..start();
    while (DateTime.now().isBefore(deadline)) {
      final controller = headless.webViewController;
      if (controller != null) {
        try {
          final probe = await controller
              .evaluateJavascript(
                source: BossSessionScript.buildReadyProbe(
                  captureStoreName: WorkLogRequestCapture.storeName,
                  expectedUserName: expectedUserName,
                ),
              )
              .before(deadline);
          final decoded = jsonDecode(probe?.toString() ?? '{}');
          if (decoded is Map) {
            if (decoded['ready'] == true) {
              return _BossSessionProbe(
                controller: controller,
                userCode: decoded['userCode'] as String?,
              );
            }
            if (decoded['reason'] != null) return const _BossSessionProbe();
            if (decoded['needsLogin'] == true &&
                decoded['phase'] != 'authenticating' &&
                decoded['phase'] != 'businessSession') {
              return const _BossSessionProbe(needsLogin: true);
            }
          }
        } catch (_) {
          /* 页面加载期间继续等待。 */
        }
      }
      await _waitForNextProbe(deadline, polling.elapsed);
    }
    return const _BossSessionProbe();
  }

  /// 首秒快速观察网页异步就绪，之后退避；只改变观察间隔，不重放业务操作。
  static Future<void> _waitForNextProbe(
    DateTime deadline,
    Duration elapsed,
  ) async {
    final remaining = deadline.difference(DateTime.now());
    if (remaining <= Duration.zero) return;
    final interval = elapsed < const Duration(seconds: 1)
        ? const Duration(milliseconds: 100)
        : const Duration(milliseconds: 500);
    await Future<void>.delayed(remaining < interval ? remaining : interval);
  }
}

class _BossSessionProbe {
  const _BossSessionProbe({
    this.controller,
    this.userCode,
    this.needsLogin = false,
  });
  final InAppWebViewController? controller;
  final String? userCode;
  final bool needsLogin;
}

// 所有平台调用共用本次操作的剩余时限，前一阶段的耗时不额外延长下一阶段。
extension _BossDeadline<T> on Future<T> {
  Future<T> before(DateTime deadline) =>
      timeout(deadline.difference(DateTime.now()));
}
