import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:hikiot_worktime/utils/boss_session_script.dart';
import 'package:hikiot_worktime/utils/work_log_boss_hours.dart';
import 'package:hikiot_worktime/utils/work_log_edit_script.dart';
import 'package:hikiot_worktime/utils/work_log_constants_scanner.dart';
import 'package:hikiot_worktime/utils/work_log_csv_parser.dart';
import 'package:hikiot_worktime/utils/work_log_diagnostics_script.dart';
import 'package:hikiot_worktime/utils/work_log_submit_script.dart';

import '../support/javascript_runner.dart';

/// 这些约束原先散在五个脚本里各断言一遍，结果是同一个 BUG 要修五次，
/// 实际上两次都漏修过。收口到 BossSessionScript 之后，在这里断言一次即可。
void main() {
  const store = '__store';

  String sessionBody() =>
      BossSessionScript.sessionPreamble(captureStoreName: store);

  /// 所有需要读抓包的业务脚本，用来验证它们都走统一入口。
  Map<String, String> allScripts() {
    const entry = WorkLogEntry(
      date: '2026-08-05',
      projectName: '某项目',
      workType: '研发',
      stage: '软件编码阶段',
      activity: '软件编码',
      title: '标题',
      content: '内容',
    );

    return {
      '提交': WorkLogSubmitScript.build(
        workLogData: WorkLogSubmitScript.buildWorkLogData(
          entry: entry,
          actWork: '8.55',
          projectId: 'PROJECT_aaa',
          projectCode: 'PROJECT_bbb',
          projectName: '项目',
          auditor: ';USERINFO_ccc',
        ),
        dateStr: entry.date,
        captureStoreName: store,
      ),
      '会话探测': WorkLogSubmitScript.buildSessionProbeScript(
        captureStoreName: store,
      ),
      '提取常量': WorkLogSubmitScript.buildExtractConstantsScript(
        captureStoreName: store,
      ),
      '单日工时': WorkLogBossHours.buildFetchSingleDayScript(
        dateStr: '2026-08-05',
        captureStoreName: store,
      ),
      '整月工时': WorkLogBossHours.buildFetchMonthScript(
        year: 2026,
        month: 8,
        captureStoreName: store,
      ),
      '扫描常量': WorkLogConstantsScanner.build(
        captureStoreName: store,
        preferredProjectName: '某项目',
      ),
    };
  }

  group('bossCaptured 必须汇总所有同源 frame', () {
    test('递归遍历 window.frames，而不是只读主框架', () {
      // BOSS 是门户型系统，业务模块跑在 iframe 里，抓包钩子以
      // forMainFrameOnly:false 注入后在每个 frame 各存一份。
      // 只读主框架拿到的永远只有首页自身的请求，扫多久都不会有项目信息——
      // 这正是早期「自动获取项目信息」屡试屡败的真正原因（踩坑记录 2.7）。
      final body = sessionBody();
      expect(body.contains('win.frames'), isTrue);
      expect(body.contains('walk(window)'), isTrue);
    });

    test('跨域 frame 读不到时跳过而不是整体失败', () {
      expect(sessionBody().contains('catch'), isTrue);
    });

    test('合并多个 frame 后按抓取时间排序', () {
      // 各 frame 的记录在时间上交错，不排序的话「从后往前取最新」会取错，
      // 可能复用到一条更旧的会话。
      expect(sessionBody().contains('out.sort('), isTrue);
    });
  });

  group('会话查找的筛选条件', () {
    test('必须使用已认证的当前页面，且不得要求 ServiceUri', () {
      // ServiceUri 是我们自己要设进去的值，拿它当筛选条件是逻辑错误。
      // 登录后首页自动发的 CheckUserUnReadMessage / GetIntervals 不带
      // ServiceUri，但 para 完整——要求它会让刚登录时取不到会话。
      final findPara = RegExp(
        r'function bossFindPara\(\) \{(.*?)\n      \}',
        dotAll: true,
      ).firstMatch(sessionBody())?.group(1);

      expect(findPara, isNotNull, reason: '应存在 bossFindPara 函数');
      expect(findPara!.contains('bossSession(null)'), isTrue);
      expect(findPara.contains('ServiceUri'), isFalse);
    });
  });

  test('确认后切换 BOSS 账号或登录尚未完成时，新建和编辑均不发写请求', () {
    final scripts = [
      WorkLogSubmitScript.build(
        workLogData: {},
        dateStr: '2026-12-02',
        captureStoreName: store,
        expectedUserId: 'userA',
      ),
      WorkLogEditScript.buildUpdate(
        workLogData: {'EID': 'WORKLOG_1'},
        captureStoreName: store,
        expectedUserId: 'userA',
      ),
    ];
    for (final script in scripts) {
      for (final para in [
        {'UserID': 'userA'},
        {'UserID': 'userB', 'LoginID': 'sessionB'},
      ]) {
        final observed = runJavaScript('''
          const para = ${jsonEncode(para)};
          const window = {frames:[], HoteamUI:{Security:{LoginPara:para}},
            __store:[{body:JSON.stringify({para})}]};
          let requests = 0;
          class XMLHttpRequest { constructor() { requests++; } }
          const result = JSON.parse(eval(${jsonEncode(script)}));
          console.log(JSON.stringify({requests, ok:result.ok}));
        ''');
        expect(observed, {'requests': 0, 'ok': false});
      }
    }
  });

  group('凭据不得进入脚本', () {
    test('公共片段不含任何凭据字段', () {
      // BOSS 把 Password 明文放在每个业务请求体里（踩坑记录 3.12），
      // 脚本里一旦出现这些字面量，就意味着有人在往外搬凭据。
      final combined =
          sessionBody() +
          BossSessionScript.callPreamble() +
          BossSessionScript.asyncCallPreamble();
      expect(combined.contains('Password'), isFalse);
    });

    test('bossCallAsync 使用异步 XHR、不改写原 para 并正确解包双层响应', () {
      final preamble = BossSessionScript.asyncCallPreamble();
      final actual = runJavaScript('''
        $preamble
        var fixturePara = {UserID:'u1', LoginID:'l1', Password:'secret', ServiceUri:'Old'};
        var original = JSON.stringify(fixturePara);
        var violations = [];
        class XMLHttpRequest {
          constructor() { this.headers = {}; }
          open(method, url, async) {
            if (method !== 'POST' || url !== ${jsonEncode(BossSessionScript.dataServicePath)} || async !== true) {
              violations.push('transport');
            }
          }
          setRequestHeader(k, v) { this.headers[k] = v; }
          send(raw) {
            var p = JSON.parse(raw), outer = p.para, inner = JSON.parse(p.content).para;
            if (outer.ServiceUri !== 'Test.Service') violations.push('outer-service');
            if (Object.hasOwn(inner, 'ServiceUri')) violations.push('inner-service');
            if (inner.SelectDate !== '2026-12-05') violations.push('field');
            if (JSON.stringify(fixturePara) !== original) violations.push('mutated');
            this.status = 200;
            this.responseText = JSON.stringify({d: JSON.stringify({d: 'WORKLOG_ASYNC_1'})});
            setTimeout(() => this.onload(), 0);
          }
        }
        bossCallAsync(fixturePara, 'Test.Service', {SelectDate:'2026-12-05'}, 5000).then(res => {
          console.log(JSON.stringify({res, violations}));
        });
      ''');
      expect(actual['violations'], isEmpty);
      expect(actual['res']['ok'], isTrue);
      expect(actual['res']['data'], 'WORKLOG_ASYNC_1');
    });

    test('所有业务脚本都不含凭据字段', () {
      allScripts().forEach((name, script) {
        expect(script.contains('Password'), isFalse, reason: '$name 脚本');
      });
    });
  });

  group('所有取数脚本都走统一入口', () {
    test('一律通过 bossCaptured() 读抓包，不直接摸 window 上的存储', () {
      // 直接读 window.<store> 就等于只看主框架。去掉公共片段后
      // 脚本正文里不应再出现存储名，否则说明又抄了一份只读主框架的实现。
      final preamble = sessionBody();
      allScripts().forEach((name, script) {
        final bodyOnly = script.replaceAll(preamble, '');
        expect(
          bodyOnly.contains(store),
          isFalse,
          reason: '$name 脚本绕过了 bossCaptured()，会退化成只读主框架',
        );
        expect(script.contains('bossCaptured'), isTrue, reason: '$name 脚本');
      });
    });

    test('同步请求脚本统一通过 bossCall()，不自己拼 XHR', () {
      // 报文形状、逐层解响应这套模板重复三遍是当初漏修的根源
      for (final name in ['提交', '单日工时', '扫描常量']) {
        final script = allScripts()[name]!;
        final bodyOnly = script
            .replaceAll(sessionBody(), '')
            .replaceAll(BossSessionScript.callPreamble(), '');
        expect(
          bodyOnly.contains('new XMLHttpRequest'),
          isFalse,
          reason: '$name 脚本自己拼了 XHR',
        );
        expect(bodyOnly.contains('bossCall('), isTrue, reason: '$name 脚本');
      }
    });

    test('整月异步入口保留同源会话、内外层报文和不导出凭据约定', () {
      final month = allScripts()['整月工时']!;
      final actual = runJavaScript('''
        var fixturePara={UserID:'fixture-user',LoginID:'fixture-login',Password:'fixture-secret'};
        var original=JSON.stringify(fixturePara),requests=0,violations=[];
        var window={frames:[],HoteamUI:{Security:{LoginPara:fixturePara}},__store:[{body:JSON.stringify({para:fixturePara})}]};
        class XMLHttpRequest {
          constructor() {this.headers={};}
          open(method,url,async) {
            if(method!=='POST'||url!==${jsonEncode(BossSessionScript.dataServicePath)}||async!==true)
              violations.push('transport');
          }
          setRequestHeader(name,value) {
            this.headers[name]=value;
          }
          send(raw) {
            requests++;
            if(this.headers['Content-Type']!=='application/json') violations.push('content-type');
            if(this.headers['X-Requested-With']!=='XMLHttpRequest') violations.push('requested-with');
            var payload=JSON.parse(raw),outer=payload.para,inner=JSON.parse(payload.content).para;
            if(outer.ServiceUri!==${jsonEncode(WorkLogBossHours.hoursServiceUri)}) violations.push('service');
            if(Object.hasOwn(inner,'ServiceUri')) violations.push('inner-service');
            if(!/^2026-08-\\d{2}\$/.test(inner.SelectDate)) violations.push('date');
            for(var key of Object.keys(fixturePara)) {
              if(outer[key]!==fixturePara[key]||inner[key]!==fixturePara[key]) violations.push('session');
            }
            if(JSON.stringify(fixturePara)!==original) violations.push('mutated');
            this.status=200;
            this.responseText=JSON.stringify({d:JSON.stringify({d:[24,8,16]})});
            setTimeout(()=>this.onload(),0);
          }
        }
        var pending=$month
        Promise.resolve(pending).then(answer=>console.log(JSON.stringify({answer:JSON.parse(answer),requests,violations})));
      ''');
      expect(actual['requests'], 31);
      expect(actual['violations'], isEmpty);
      final answer = actual['answer'] as Map;
      expect(answer['ok'], isTrue);
      expect(answer['hours'], hasLength(31));
      final exported = jsonEncode(answer);
      for (final field in ['para', 'Password', 'LoginID', 'fixture-secret']) {
        expect(exported, isNot(contains(field)));
      }
    });
  });

  group('诊断脚本', () {
    test('按 frame 逐个报告，才能看出数据在哪、我们读的是哪', () {
      final script = WorkLogDiagnosticsScript.build(
        captureStoreName: store,
        preferredProjectName: '某项目',
      );

      expect(script.contains('frames'), isTrue);
      expect(script.contains('hooked'), isTrue);
      expect(script.contains('conclusion'), isTrue);
    });

    test('诊断仅输出计数与固定结论，不回传相邻报文或页面地址', () {
      final script = WorkLogDiagnosticsScript.build(
        captureStoreName: store,
        preferredProjectName: '某项目',
      );
      final report = runJavaScript('''
        var window={frames:[], location:{href:'fixture-secret'}, __store:[{
          body:JSON.stringify({para:{Password:'fixture-secret'}}),
          response:'PROJECT_one fixture-secret'
        }]};
        var result=$script
        console.log(result);
      ''');
      expect(report['totalCaptured'], 1);
      expect(report['projectIdSeen'], true);
      expect(jsonEncode(report), isNot(contains('fixture-secret')));
      expect(report['truncatedResponses'], 0);
    });
  });
}
