import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:hikiot_worktime/utils/boss_session_script.dart';
import 'package:hikiot_worktime/utils/work_log_request_capture.dart';

import '../support/javascript_runner.dart';

void main() {
  test('只缓存认证后的业务 JSON，过滤嵌套凭据后才允许截断', () {
    final secret = 'fixture-"\\${'x' * 700}';
    final result = runJavaScript('''
      var location = new URL('https://example.test/home?private');
      var window = {frames:[], location};
      var password = ${jsonEncode(secret)};
      class XMLHttpRequest {
        open() {}
        addEventListener(name, listener) { this.listener = listener; }
        send() {
          this.responseText = JSON.stringify({d:JSON.stringify({
            project:'PROJECT_id', Password:password
          })});
          this.status = 200;
          if (this.listener) this.listener();
        }
      }
      ${WorkLogRequestCapture.buildHookScript()}
      function send(path, data) {
        var xhr = new XMLHttpRequest();
        xhr.open('POST',path);
        xhr.send(data);
      }
      var para = {UserID:'user',LoginID:'private-login',Password:password};
      var data = JSON.stringify({para,content:JSON.stringify({para})});
      send('/Base/Login',data);
      send('/Base/DataService','malformed='+password);
      send('/Base/DataService',data);
      var summary = ${WorkLogRequestCapture.buildExportScript()}
      console.log(JSON.stringify({records:window.${WorkLogRequestCapture.storeName},summary}));
    ''');
    final records = result['records'] as List;
    expect(records, hasLength(1));
    expect(records.single['body'], contains('private-login'));
    expect(records.single['response'], contains('PROJECT_id'));
    expect(jsonEncode(result), isNot(contains('fixture-')));
    expect(result['summary'], isNot(contains('private')));
  });

  test('业务请求从当前页面补齐会话凭据，抓包与导出始终排除密码', () {
    const store = WorkLogRequestCapture.storeName;
    final result = runJavaScript('''
      var location = new URL('https://example.test/business');
      var current = {UserID:'user', LoginID:'session', UserCode:'name',
                     Password:'live-password', GroupID:'active'};
      var window = {frames:[], location, HoteamUI:{Security:{LoginPara:current}},
                    document:{getElementById:()=>null}};
      var calls = 0;
      class XMLHttpRequest {
        open() {}
        setRequestHeader() {}
        addEventListener(name, listener) { this.listener = listener; }
        send(raw) {
          var request = JSON.parse(raw);
          var inner = JSON.parse(request.content).para;
          this.status = 200;
          if (request.para.ServiceUri === 'Fixture.GetHours') {
            calls++;
            var authenticated = [request.para,inner].every(p =>
              p.Password === current.Password && p.GroupID === current.GroupID &&
              p.UserID === current.UserID && p.LoginID === current.LoginID);
            this.status = authenticated && inner.SelectDate === '2026-12-02' ? 200 : 403;
          }
          this.responseText = JSON.stringify({d:JSON.stringify({d:8})});
          if (this.listener) this.listener();
        }
      }
      ${WorkLogRequestCapture.buildHookScript()}
      var original = {...current, Password:'old-password', GroupID:'old'};
      var seed = new XMLHttpRequest();
      seed.open('POST','/Base/BaseService.asmx/DataService');
      seed.send(JSON.stringify({para:original, content:JSON.stringify({para:original})}));
      ${BossSessionScript.sessionPreamble(captureStoreName: store)}
      ${BossSessionScript.callPreamble()}
      var para = bossFindPara();
      var result = para && bossCall(para,'Fixture.GetHours',{SelectDate:'2026-12-02'});
      var summary = ${WorkLogRequestCapture.buildExportScript()}
      console.log(JSON.stringify({hours:result && result.ok && result.data,
                                   calls,records:window.$store, summary}));
    ''');
    expect(result['calls'], 1);
    expect(result['hours'], 8);
    expect(result['records'], hasLength(2));
    expect(jsonDecode(result['summary'])['exported'], 2);
    final captured = jsonEncode(result);
    for (final forbidden in ['Password', 'old-password', 'live-password']) {
      expect(captured, isNot(contains(forbidden)));
    }
  });
}
