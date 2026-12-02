import 'package:flutter_test/flutter_test.dart';
import 'package:hikiot_worktime/services/storage_service.dart';
import 'package:hikiot_worktime/services/xiao_cai_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FailingStorage extends StorageService {
  bool failSave = false;
  bool storedValue = true;

  @override
  Future<bool> loadXiaoCaiEnabled() async => storedValue;

  @override
  Future<void> saveXiaoCaiEnabled(bool enabled) async {
    if (failSave) throw StateError('保存失败');
    storedValue = enabled;
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('默认开启，并可持久化关闭与重新读取', () async {
    final storage = StorageService();
    final controller = XiaoCaiController(storage: storage);
    await controller.load();
    expect(controller.enabled, isTrue);

    final ok = await controller.setEnabled(false);
    expect(ok, isTrue);
    expect(controller.enabled, isFalse);
    expect(await storage.loadXiaoCaiEnabled(), isFalse);

    final reloaded = XiaoCaiController(storage: storage);
    await reloaded.load();
    expect(reloaded.enabled, isFalse);
  });

  test('保存失败时自动回滚状态', () async {
    final storage = _FailingStorage()..failSave = true;
    final controller = XiaoCaiController(storage: storage);
    await controller.load();
    expect(controller.enabled, isTrue);

    final ok = await controller.setEnabled(false);
    expect(ok, isFalse);
    expect(controller.enabled, isTrue);
  });

  test('快速连续切换按顺序写盘，最终结果以最后一次为准', () async {
    final storage = StorageService();
    final controller = XiaoCaiController(storage: storage);
    final results = await Future.wait([
      controller.setEnabled(false),
      controller.setEnabled(true),
      controller.setEnabled(false),
    ]);

    expect(results, [true, true, true]);
    expect(controller.enabled, isFalse);
    expect(await storage.loadXiaoCaiEnabled(), isFalse);
  });
}
