import 'package:flutter/foundation.dart';

import 'storage_service.dart';

/// 工时小财开关控制器：立即更新界面，磁盘写入串行排队，失败时回滚。
class XiaoCaiController extends ChangeNotifier {
  XiaoCaiController({StorageService? storage, bool initialEnabled = true})
    : _storage = storage ?? StorageService(),
      _enabled = initialEnabled,
      _persisted = initialEnabled;

  static final shared = XiaoCaiController();

  final StorageService _storage;
  bool _enabled;
  bool _persisted;
  Future<void> _pending = Future<void>.value();
  int _revision = 0;

  bool get enabled => _enabled;

  Future<void> load() async {
    final revision = _revision;
    try {
      final value = await _storage.loadXiaoCaiEnabled();
      if (revision != _revision) return;
      _persisted = value;
      _enabled = value;
      notifyListeners();
    } catch (_) {
      // 存储不可用时保留默认展示状态，不影响核心工时流程。
    }
  }

  Future<bool> setEnabled(bool value) {
    final revision = ++_revision;
    _enabled = value;
    notifyListeners();
    final operation = _pending.then((_) async {
      try {
        await _storage.saveXiaoCaiEnabled(value);
        _persisted = value;
        return true;
      } catch (_) {
        if (revision == _revision) {
          _enabled = _persisted;
          notifyListeners();
        }
        return false;
      }
    });
    _pending = operation.then<void>((_) {});
    return operation;
  }
}
