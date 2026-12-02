/// 网页请求抓包脚本
///
/// 在同源页面内缓存经过凭据过滤的业务 JSON，供项目学习与日志回读使用。
///
/// 两个关键点：
/// 1. 必须在 AT_DOCUMENT_START 注入，要在页面自身脚本运行前替换
///    XMLHttpRequest 与 fetch，晚了就钩不到页面已持有的原始引用。
/// 2. 必须注入到所有 frame（`forMainFrameOnly: false`）。BOSS 是门户型系统，
///    模块页跑在 iframe 里，只注入主框架会一条都抓不到。
class WorkLogRequestCapture {
  WorkLogRequestCapture._();

  /// 全局变量名，抓到的请求存放于此（每个 frame 各有一份）。
  static const String storeName = '__workLogCapturedRequests';

  /// 最多保留的请求条数，避免长时间浏览把内存撑爆。
  ///
  /// 不能太小：BOSS 经典首页加载时自身就会发约 40 个请求，
  /// 缓冲过小会把后续真正需要的业务响应挤出去（实测踩过）。
  static const int maxRecords = 100;

  /// 单条记录保留的最大字符数。
  ///
  /// 原为 6000，实测不够：BOSS 的 grid 响应一条就有 6005 字符被截断，
  /// 需要的列正好落在切口之外。截断和「形状不认识」在结果上完全一样，
  /// 曾因此误判过一轮（诊断里现在会输出 `truncatedResponses` 加以区分）。
  ///
  /// 与 [maxRecords] 是一组权衡：100 条 × 60000 字符 ≈ 最坏 6 MB，
  /// 对 WebView 可以接受，而绝大多数请求远小于上限。
  static const int maxRecordChars = 60000;

  /// 生成注入脚本（在 document start 注入一次即可）。
  static String buildHookScript() {
    return '''
      (function() {
        if (window.$storeName) return; // 避免重复注入导致多层包装
        var STORE = window.$storeName = [];
        var MAX = $maxRecords;
        var MAX_CHARS = $maxRecordChars;

        // 业务学习仅消费已认证 JSON 请求。表单、登录请求、请求头、URL 均不入缓存。
        function clean(key, value) {
          if (/password|passwd|pwd|token|authorization|cookie|secret/i.test(key)) return undefined;
          if (typeof value === 'string' && /^[{[]/.test(value.trim())) {
            try { return JSON.stringify(JSON.parse(value, clean)); }
            catch (e) { return undefined; }
          }
          return value;
        }
        function sanitized(raw) {
          if (typeof raw !== 'string') return null;
          try {
            var text = JSON.stringify(JSON.parse(raw, clean));
            return text.length > MAX_CHARS ? text.slice(0, MAX_CHARS) + '…[截断]' : text;
          } catch (e) { return null; }
        }
        function businessBody(url, body) {
          try {
            var endpoint = new URL(url, location.href);
            if (endpoint.origin !== location.origin || /login|authenticat/i.test(endpoint.pathname)) return null;
            var outer = JSON.parse(body);
            if (!outer || !outer.para || !outer.para.LoginID ||
                !outer.para.UserID || /login|authenticat/i.test(outer.para.ServiceUri || '')) return null;
            return sanitized(body);
          } catch (e) { return null; }
        }
        function record(body, response, status) {
          STORE.push({at:new Date().toISOString(), method:'POST', body:body,
                      status:status, response:sanitized(response)});
          if (STORE.length > MAX) STORE.shift();
        }
        var rawOpen = XMLHttpRequest.prototype.open;
        var rawSend = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.open = function(method, url) {
          this.__workLogEndpoint = method.toUpperCase() === 'POST' ? url : null;
          return rawOpen.apply(this, arguments);
        };
        XMLHttpRequest.prototype.send = function(body) {
          var captured = this.__workLogEndpoint && businessBody(this.__workLogEndpoint, body);
          if (captured) this.addEventListener('loadend', function() {
            try { record(captured, this.responseText, this.status); } catch (e) {}
          }, {once:true});
          return rawSend.apply(this, arguments);
        };
        if (window.fetch) {
          var rawFetch = window.fetch;
          window.fetch = function(input, init) {
            var url = typeof input === 'string' ? input : input && input.url;
            var captured = init && String(init.method).toUpperCase() === 'POST' &&
                businessBody(url, init.body);
            return rawFetch.apply(this, arguments).then(function(res) {
              if (captured) record(captured, null, res.status);
              return res;
            });
          };
        }
      })();
    ''';
  }

  /// 生成导出脚本。
  ///
  /// 会递归遍历所有同源 frame 收集记录——单看主框架会漏掉 iframe 内的请求。
  /// [onlyWrites] 为 true 时只导出非 GET 请求，保存动作必定在其中。
  static String buildExportScript({bool onlyWrites = true}) {
    return '''
      (function() {
        var frames = [];

        function collect(win, path) {
          var out = [];
          var info = {path:path, hooked:false};
          try {
            var store = win.$storeName;
            info.hooked = !!store;
            if (store) {
              for (var i = 0; i < store.length; i++) {
                out.push({framePath:path, method:'POST', status:Number(store[i].status) || 0});
              }
            }
            frames.push(info);
            for (var j = 0; j < win.frames.length; j++) {
              out = out.concat(collect(win.frames[j], path + '/' + j));
            }
          } catch (e) {
            // 跨域 iframe 不可读，记录下来便于诊断
            info.inaccessible = true;
            frames.push(info);
          }
          return out;
        }

        var all = collect(window, 'main');
        var list = all;
        ${onlyWrites ? "list = all.filter(function(e) { return (e.method || 'GET').toUpperCase() !== 'GET'; });" : ''}

        return JSON.stringify({
          total: all.length,
          exported: list.length,
          frames: frames,
          requests: list
        }, null, 2);
      })();
    ''';
  }

  /// 生成清空脚本，遍历所有同源 frame 一并清空。
  static String buildClearScript() {
    return '''
      (function() {
        var cleared = 0;
        function clear(win) {
          try {
            if (win.$storeName) { win.$storeName.length = 0; cleared++; }
            for (var i = 0; i < win.frames.length; i++) clear(win.frames[i]);
          } catch (e) {}
        }
        clear(window);
        return JSON.stringify({ clearedFrames: cleared });
      })();
    ''';
  }
}
