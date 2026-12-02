import 'dart:async';
import 'dart:convert';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hikiot_worktime/services/boss_credentials_service.dart';
import 'package:hikiot_worktime/services/boss_session_runner.dart';
import 'package:hikiot_worktime/services/storage_service.dart';
import 'package:hikiot_worktime/screens/work_report_webview_screen.dart';
import 'package:hikiot_worktime/services/work_log_submit_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _RecoveryPlatform extends InAppWebViewPlatform {
  bool cookieAuthenticated = false;
  String? rejection;
  int passwordsSent = 0;
  int probes = 0;
  Completer<void>? startupGate;
  Completer<void>? probeGate;
  Completer<void>? releaseGate;
  int navigations = 0;
  final passwordStarted = Completer<void>();
  Completer<void>? authenticationGate;
  final views = <_RecoveryView>[];
  @override
  PlatformHeadlessInAppWebView createPlatformHeadlessInAppWebView(
    PlatformHeadlessInAppWebViewCreationParams params,
  ) {
    final view = _RecoveryView(params, _RecoveryController(this));
    views.add(view);
    return view;
  }
}

class _RecoveryView extends PlatformHeadlessInAppWebView {
  _RecoveryView(super.params, this.webViewController) : super.implementation();
  @override
  final _RecoveryController webViewController;
  bool disposed = false;
  @override
  Future<void> run() async =>
      await webViewController.platform.startupGate?.future;
  @override
  Future<void> dispose() async {
    disposed = true;
    await webViewController.platform.releaseGate?.future;
  }
}

class _RecoveryController extends PlatformInAppWebViewController {
  _RecoveryController(this.platform)
    : authenticated = platform.cookieAuthenticated,
      super.implementation(
        const PlatformInAppWebViewControllerCreationParams(id: 'recovery'),
      );
  final _RecoveryPlatform platform;
  bool authenticated;
  bool requested = false;
  @override
  Future<void> loadUrl({
    required URLRequest urlRequest,
    Uri? iosAllowingReadAccessTo,
    WebUri? allowingReadAccessTo,
  }) async {
    expect(urlRequest.url.toString(), WorkReportEntry.host);
    platform.navigations++;
    authenticated = platform.cookieAuthenticated;
  }

  @override
  Future<dynamic> evaluateJavascript({
    required String source,
    ContentWorld? contentWorld,
  }) async {
    if (source.contains('InforCenter_Platform_Login_LoginCheck')) {
      requested = true;
      platform.passwordsSent++;
      if (!platform.passwordStarted.isCompleted) {
        platform.passwordStarted.complete();
      }
      if (platform.rejection == null) {
        if (platform.authenticationGate == null) {
          authenticated = true;
          platform.cookieAuthenticated = true;
        } else {
          unawaited(
            platform.authenticationGate!.future.then((_) {
              authenticated = true;
              platform.cookieAuthenticated = true;
            }),
          );
        }
      }
      return '{"ok":true,"started":true}';
    }
    await platform.probeGate?.future;
    platform.probes++;
    return jsonEncode({
      'ready': authenticated,
      if (authenticated) 'userCode': 'test-user',
      'phase': authenticated
          ? 'businessSession'
          : requested
          ? 'authenticating'
          : 'pageLoading',
      'needsLogin': !requested && !authenticated,
      if (requested && platform.rejection != null) 'reason': platform.rejection,
    });
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late StorageService storage;
  late BossCredentialsService credentials;
  late _RecoveryPlatform platform;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    storage = StorageService();
    await storage.saveToken('test-token');
    await storage.saveTeamContext(teamNo: 'team', personNo: 'person');
    credentials = BossCredentialsService(storage: storage);
    platform = _RecoveryPlatform();
    InAppWebViewPlatform.instance = platform;
  });
  Future<void> remember() => credentials.rememberForCurrentScope(
    userName: 'test-user',
    password: 'fake-password',
  );
  test('仅绑定 scope 的旧会话须显式确认 BOSS 身份后才能复用', () async {
    await credentials.bindCurrentSession();
    platform.cookieAuthenticated = true;
    var reads = 0;
    Future<BossSessionResult<int>> read() => BossSessionRunner.run<int>(
      (_) async => ++reads,
      credentialsService: credentials,
    );
    expect((await read()).status, BossSessionStatus.noSession);
    expect(platform.views, isEmpty);
    expect(reads, 0);
    expect(
      await BossSessionRunner.bindWebSession(credentialsService: credentials),
      isTrue,
    );
    expect(
      await credentials.boundUserName((await credentials.currentScope())!),
      'test-user',
    );
    expect((await read()).value, 1);
  });

  test('明确登录页立即返回noSession，不空轮询20秒', () async {
    await credentials.bindCurrentSession(userName: 'test-user');
    var actions = 0;
    final result = await BossSessionRunner.run<String>((_) async {
      actions++;
      return 'not-called';
    }, credentialsService: credentials);
    expect(result.status, BossSessionStatus.noSession);
    expect(actions, 0);
    expect(platform.probes, 1);
    expect(platform.views.single.disposed, isTrue);
  });
  test('Cookie失效后只认证一次，再执行原业务一次', () async {
    await remember();
    var actions = 0;
    final result = await BossSessionRunner.run<String>((_) async {
      actions++;
      return 'done';
    }, credentialsService: credentials);
    expect(result.value, 'done');
    expect(actions, 1);
    expect(platform.passwordsSent, 1);
    expect(await credentials.isCurrentSessionBound(), isTrue);
  });
  test('两个独立WebView并发恢复共用一次密码认证，各自业务只跑一次', () async {
    await remember();
    platform.authenticationGate = Completer<void>();
    var actions = 0;
    Future<BossSessionResult<String>> run() =>
        BossSessionRunner.run<String>((_) async {
          actions++;
          return 'done';
        }, credentialsService: credentials);
    final first = run();
    final second = run();
    await platform.passwordStarted.future;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(platform.passwordsSent, 1);
    platform.authenticationGate!.complete();
    final results = await Future.wait([first, second]);
    expect(results.every((result) => result.value == 'done'), isTrue);
    expect(actions, 2);
    expect(platform.navigations, 1);
    expect(platform.passwordsSent, 1);
    expect(platform.views.length, 2);
  });
  for (final reason in [
    'passwordRejected',
    'accountLocked',
    'requiresWeb',
    'groupRequired',
    'unknownUser',
  ]) {
    test('$reason停用自动登录，下次后台请求不再次发送密码', () async {
      await remember();
      platform.rejection = reason;
      var actions = 0;
      Future<BossSessionResult<String>> run() =>
          BossSessionRunner.run<String>((_) async {
            actions++;
            return 'not-called';
          }, credentialsService: credentials);
      expect((await run()).status, BossSessionStatus.noSession);
      expect(
        (await credentials.loadForCurrentScope())?.automaticLoginEnabled,
        isFalse,
      );
      expect((await run()).status, BossSessionStatus.noSession);
      expect(platform.passwordsSent, 1);
      expect(actions, 0);
    });
  }
  test('认证完成后长业务独享时限', () async {
    await credentials.bindCurrentSession(userName: 'test-user');
    platform.cookieAuthenticated = true;
    final result = await BossSessionRunner.run<String>(
      (_) async {
        await Future<void>.delayed(const Duration(milliseconds: 150));
        return '完成';
      },
      credentialsService: credentials,
      timeout: const Duration(milliseconds: 100),
      actionTimeout: const Duration(seconds: 1),
    );
    expect(result.value, '完成');
  });
  for (final stage in ['启动', '探测', '业务返回', '释放']) {
    test('隐藏视图的$stage卡住后结束等待，迟到结果不重放业务', () async {
      await credentials.bindCurrentSession(userName: 'test-user');
      platform.cookieAuthenticated = true;
      final gate = Completer<void>();
      if (stage == '启动') platform.startupGate = gate;
      if (stage == '探测') platform.probeGate = gate;
      if (stage == '释放') platform.releaseGate = gate;
      var actions = 0;
      final lateScript = Completer<String?>();
      final first = await BossSessionRunner.run<String>(
        (controller) async {
          actions++;
          if (stage == '业务返回') {
            await gate.future;
            lateScript.complete(
              await WorkLogSubmitService(controller).runScript('late'),
            );
          }
          return '一次';
        },
        credentialsService: credentials,
        timeout: const Duration(milliseconds: 80),
        actionTimeout: const Duration(milliseconds: 80),
      ).timeout(const Duration(seconds: 1));
      expect(first.value, stage == '释放' ? '一次' : isNull);
      expect(actions, stage == '释放' || stage == '业务返回' ? 1 : 0);
      expect(platform.views.single.disposed, isTrue);
      gate.complete();
      if (stage == '业务返回') expect(await lateScript.future, isNull);
      final next = await BossSessionRunner.run<String>(
        (_) async => '新查询',
        credentialsService: credentials,
      );
      expect(next.value, '新查询');
    });
  }
  test('业务已开始后的异常不通过恢复机制重放保存', () async {
    await remember();
    platform.cookieAuthenticated = true;
    var actions = 0;
    final result = await BossSessionRunner.run<String>((_) async {
      actions++;
      throw StateError('模拟未知写入结果');
    }, credentialsService: credentials);
    expect(result.status, BossSessionStatus.failed);
    expect(actions, 1);
    expect(platform.passwordsSent, 0);
  });
  test('业务读取期间主账号变化，拒绝旧数据返回且不重跑业务', () async {
    await remember();
    platform.cookieAuthenticated = true;
    var actions = 0;
    final result = await BossSessionRunner.run<String>((_) async {
      actions++;
      await storage.saveToken('new-user-token');
      await storage.saveTeamContext(teamNo: 'team', personNo: 'new-person');
      return 'old-account-data';
    }, credentialsService: credentials);
    expect(result.status, BossSessionStatus.failed);
    expect(result.value, isNull);
    expect(actions, 1);
  });
}
