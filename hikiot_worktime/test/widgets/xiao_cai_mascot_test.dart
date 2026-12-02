import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hikiot_worktime/core/theme/app_skin.dart';
import 'package:hikiot_worktime/screens/theme_selection_screen.dart';
import 'package:hikiot_worktime/services/app_theme_controller.dart';
import 'package:hikiot_worktime/services/storage_service.dart';
import 'package:hikiot_worktime/services/xiao_cai_controller.dart';
import 'package:hikiot_worktime/utils/haptic_utils.dart';
import 'package:hikiot_worktime/utils/xiao_cai_mood.dart';
import 'package:hikiot_worktime/widgets/ios_workbench.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MockThemeStorage extends StorageService {
  String? skinId;
  bool failXiaoCai = false;
  bool xiaoCaiValue = true;

  @override
  Future<String?> loadAppSkinId() async => skinId;

  @override
  Future<void> saveAppSkinId(String id) async {
    skinId = id;
  }

  @override
  Future<bool> loadXiaoCaiEnabled() async => xiaoCaiValue;

  @override
  Future<void> saveXiaoCaiEnabled(bool enabled) async {
    if (failXiaoCai) throw StateError('保存失败');
    xiaoCaiValue = enabled;
  }
}

Widget _workbenchApp({
  required XiaoCaiController xiaoCaiController,
  required AppSkin skin,
  DateTime Function()? clock,
  double width = 390,
  double textScale = 1.0,
}) {
  return MaterialApp(
    theme: skin.themeData.copyWith(platform: TargetPlatform.iOS),
    home: MediaQuery(
      data: MediaQueryData(textScaler: TextScaler.linear(textScale)),
      child: SizedBox(
        width: width,
        child: Scaffold(
          body: IosWorkbench(
            selectedDate: DateTime(2026, 12, 2),
            clock: clock ?? () => DateTime(2026, 12, 2, 10, 0),
            hours: 1.5,
            attendanceData: const {'checkInTime': '08:30', 'checkOutTime': null},
            onRefresh: () {},
            onSelectDate: (_) {},
            onAction: (_) {},
            onEditAttendance: () {},
            xiaoCaiController: xiaoCaiController,
          ),
        ),
      ),
    ),
  );
}

void main() {
  final haptics = <MethodCall>[];

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await HapticUtils.setMode(HapticMode.advanced);
    haptics.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'HapticFeedback.vibrate') {
            haptics.add(call);
          }
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  testWidgets('开启时展示小财与心情气泡，关闭时隐藏', (tester) async {
    final controller = XiaoCaiController(
      storage: _MockThemeStorage(),
      initialEnabled: true,
    );
    await tester.pumpWidget(
      _workbenchApp(xiaoCaiController: controller, skin: AppSkin.defaultSkin),
    );
    expect(find.byKey(const ValueKey('xiao-cai-mascot')), findsOneWidget);
    expect(find.byKey(const ValueKey('xiao-cai-bubble')), findsOneWidget);

    await controller.setEnabled(false);
    await tester.pump();
    expect(find.byKey(const ValueKey('xiao-cai-mascot')), findsNothing);
    expect(find.byKey(const ValueKey('xiao-cai-bubble')), findsNothing);
  });

  testWidgets('轻点小财触发震动和台词切换，连点第 5 次炸毛，长按触发呼噜震动', (tester) async {
    final controller = XiaoCaiController(
      storage: _MockThemeStorage(),
      initialEnabled: true,
    );
    await tester.pumpWidget(
      _workbenchApp(xiaoCaiController: controller, skin: AppSkin.defaultSkin),
    );

    final mascot = find.byKey(const ValueKey('xiao-cai-mascot'));
    for (var i = 1; i <= 4; i++) {
      await tester.tap(mascot);
      await tester.pumpAndSettle();
    }
    expect(haptics, hasLength(4));
    expect(
      haptics.every((c) => c.arguments == 'HapticFeedbackType.lightImpact'),
      isTrue,
    );

    // 第 5 次触发炸毛彩蛋
    await tester.tap(mascot);
    await tester.pumpAndSettle();
    expect(find.text(XiaoCaiMoodResolver.puffedMessage), findsOneWidget);
    expect(haptics.last.arguments, 'HapticFeedbackType.mediumImpact');

    // 长按触发呼噜震动并在松手后停止
    haptics.clear();
    final gesture = await tester.startGesture(tester.getCenter(mascot));
    await tester.pump(const Duration(milliseconds: 650));
    expect(find.text(XiaoCaiMoodResolver.purrMessage), findsOneWidget);
    expect(
      haptics.any((c) => c.arguments == 'HapticFeedbackType.selectionClick'),
      isTrue,
    );

    await gesture.up();
    await tester.pumpAndSettle();
    final countAfterRelease = haptics.length;
    await tester.pump(const Duration(milliseconds: 500));
    expect(haptics.length, countAfterRelease);
  });

  testWidgets('320px 窄屏双倍字体在青草与石墨皮肤下均无溢出', (tester) async {
    final controller = XiaoCaiController(
      storage: _MockThemeStorage(),
      initialEnabled: true,
    );
    final skins = [AppSkin.defaultSkin, AppSkin.byId('graphite')!];
    for (final skin in skins) {
      tester.view.physicalSize = const Size(320, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        _workbenchApp(
          xiaoCaiController: controller,
          skin: skin,
          width: 320,
          textScale: 2.0,
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull, reason: skin.id);
    }
  });

  testWidgets('外观与主题页可切换工时小财开关，保存失败时回滚提示', (tester) async {
    final storage = _MockThemeStorage();
    final themeController = AppThemeController(storage: storage);
    final xiaoCaiController = XiaoCaiController(
      storage: storage,
      initialEnabled: true,
    );

    await tester.pumpWidget(
      AnimatedBuilder(
        animation: themeController,
        builder: (_, _) => MaterialApp(
          theme: themeController.themeData.copyWith(platform: TargetPlatform.iOS),
          home: ThemeSelectionScreen(
            controller: themeController,
            xiaoCaiController: xiaoCaiController,
          ),
        ),
      ),
    );

    final toggle = find.byKey(const ValueKey('xiao-cai-toggle'));
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(xiaoCaiController.enabled, isFalse);
    expect(storage.xiaoCaiValue, isFalse);

    storage.failXiaoCai = true;
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(xiaoCaiController.enabled, isFalse);
    expect(find.text('这次没能记住小财设置，已恢复原来的状态，请再试一次。'), findsOneWidget);
  });
}
