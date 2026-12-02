import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../utils/haptic_utils.dart';
import '../utils/xiao_cai_mood.dart';

/// 趴在今日工作台「预计工时」卡片上沿的「工时小财」陪伴组件。
class XiaoCaiPerchedCard extends StatefulWidget {
  const XiaoCaiPerchedCard({
    super.key,
    required this.state,
    required this.cardBuilder,
  });

  final XiaoCaiState state;
  final Widget Function(Widget bubble) cardBuilder;

  @override
  State<XiaoCaiPerchedCard> createState() => _XiaoCaiPerchedCardState();
}

class _XiaoCaiPerchedCardState extends State<XiaoCaiPerchedCard>
    with TickerProviderStateMixin {
  late final AnimationController _pokeController;
  late final AnimationController _blinkController;
  Timer? _purrTimer;
  int _pokeCount = 0;
  bool _isPurring = false;
  bool _isPuffed = false;
  String? _overrideMessage;

  @override
  void initState() {
    super.initState();
    _pokeController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 360),
    );
    _blinkController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 180),
    );
  }

  @override
  void didUpdateWidget(covariant XiaoCaiPerchedCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state.mood != widget.state.mood) {
      _overrideMessage = null;
      _isPuffed = false;
      _playBlink();
    }
  }

  @override
  void dispose() {
    _purrTimer?.cancel();
    _pokeController.dispose();
    _blinkController.dispose();
    super.dispose();
  }

  void _playBlink() {
    if (!mounted) return;
    _blinkController.forward(from: 0);
  }

  void _handleTap() {
    final result = XiaoCaiMoodResolver.resolvePoke(++_pokeCount);
    setState(() {
      _isPurring = false;
      _isPuffed = result.isPuffed;
      _overrideMessage = result.message;
    });
    _pokeController.forward(from: 0);
    _playBlink();
    unawaited(
      result.isPuffed ? HapticUtils.mediumImpact() : HapticUtils.lightImpact(),
    );
  }

  void _startPurr() {
    _purrTimer?.cancel();
    setState(() {
      _isPurring = true;
      _isPuffed = false;
    });
    unawaited(HapticUtils.catPurrPulse());
    _purrTimer = Timer.periodic(const Duration(milliseconds: 140), (_) {
      if (!mounted) {
        _purrTimer?.cancel();
        return;
      }
      unawaited(HapticUtils.catPurrPulse());
    });
  }

  void _stopPurr() {
    _purrTimer?.cancel();
    _purrTimer = null;
    if (!mounted || !_isPurring) return;
    setState(() => _isPurring = false);
  }

  (double, double) _pokeScale() {
    final t = _pokeController.value;
    if (!_pokeController.isAnimating && t == 0) return (1.0, 1.0);
    // 先轻微压扁再回弹，模拟肉团小猫被戳的弹性。
    final wave = math.sin(t * math.pi * 2) * (1.0 - t);
    return (1.0 + wave * 0.10, 1.0 - wave * 0.12);
  }

  double _blinkProgress() {
    final t = _blinkController.value;
    if (!_blinkController.isAnimating && t == 0) return 0.0;
    return math.sin(t * math.pi).clamp(0.0, 1.0);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final displayMessage = _isPurring
        ? XiaoCaiMoodResolver.purrMessage
        : (_overrideMessage ?? widget.state.message);

    final bubble = Container(
      key: const ValueKey('xiao-cai-bubble'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: colors.surface.withValues(alpha: dark ? 0.55 : 0.72),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Icon(Icons.pets_rounded, size: 13, color: colors.primary),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              displayMessage,
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onSurface,
                height: 1.3,
              ),
            ),
          ),
        ],
      ),
    );

    return Stack(
      clipBehavior: Clip.none,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 42),
          child: widget.cardBuilder(bubble),
        ),
        Positioned(
          top: 0,
          right: 14,
          child: Semantics(
            button: true,
            label: widget.state.accessibilityLabel,
            hint: '轻点小财互动，长按抚摸呼噜',
            child: GestureDetector(
              key: const ValueKey('xiao-cai-mascot'),
              behavior: HitTestBehavior.opaque,
              onTap: _handleTap,
              onLongPressStart: (_) => _startPurr(),
              onLongPressEnd: (_) => _stopPurr(),
              onLongPressCancel: _stopPurr,
              child: AnimatedBuilder(
                animation: Listenable.merge([_pokeController, _blinkController]),
                builder: (context, _) {
                  final scale = _pokeScale();
                  return Transform(
                    alignment: Alignment.bottomCenter,
                    transform: Matrix4.diagonal3Values(scale.$1, scale.$2, 1),
                    child: XiaoCaiAvatar(
                      mood: widget.state.mood,
                      accentColor: colors.primary,
                      darkMode: dark,
                      blinkProgress: _blinkProgress(),
                      isPurring: _isPurring,
                      isPuffed: _isPuffed,
                      size: const Size(88, 48),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 纯矢量绘制「工时小财」：黑猫圆团 + 琥珀大眼 + 白围脖 + 白胡须 + 白爪尖。
class XiaoCaiAvatar extends StatelessWidget {
  const XiaoCaiAvatar({
    super.key,
    required this.mood,
    required this.accentColor,
    this.darkMode = false,
    this.blinkProgress = 0.0,
    this.isPurring = false,
    this.isPuffed = false,
    this.size = const Size(88, 48),
  });

  final XiaoCaiMood mood;
  final Color accentColor;
  final bool darkMode;
  final double blinkProgress;
  final bool isPurring;
  final bool isPuffed;
  final Size size;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: size,
      painter: XiaoCaiPainter(
        mood: mood,
        accentColor: accentColor,
        darkMode: darkMode,
        blinkProgress: blinkProgress,
        isPurring: isPurring,
        isPuffed: isPuffed,
      ),
    );
  }
}

class XiaoCaiPainter extends CustomPainter {
  XiaoCaiPainter({
    required this.mood,
    required this.accentColor,
    required this.darkMode,
    required this.blinkProgress,
    required this.isPurring,
    required this.isPuffed,
  });

  final XiaoCaiMood mood;
  final Color accentColor;
  final bool darkMode;
  final double blinkProgress;
  final bool isPurring;
  final bool isPuffed;

  static const _furDark = Color(0xFF1A1B1F);
  static const _furNight = Color(0xFF1F221D);
  static const _whiteFur = Color(0xFFFAFAFA);
  static const _amberOuter = Color(0xFFE09124);
  static const _amberInner = Color(0xFFF6C453);
  static const _pupil = Color(0xFF121214);
  static const _cheekPink = Color(0xFFF4A8B8);
  static const _sweatBlue = Color(0xFF60A5FA);
  static const _alertRed = Color(0xFFEF5350);

  @override
  void paint(Canvas canvas, Size size) {
    final s = math.min(size.width / 88, size.height / 48);
    final furColor = darkMode ? _furNight : _furDark;
    final furPaint = Paint()..color = furColor;
    final rimPaint = Paint()
      ..color = accentColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.35 * s
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round;

    // 1. 左侧翘起的小黑尾（深色模式先画暖金/主题外轮廓）
    final tailPath = Path()
      ..moveTo(22 * s, 40 * s)
      ..cubicTo(9 * s, 41 * s, 5 * s, 27 * s, 12 * s, 21 * s)
      ..cubicTo(15 * s, 18 * s, 18 * s, 21 * s, 15 * s, 25 * s);
    final tailStroke = Paint()
      ..color = furColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 4.6 * s
      ..strokeCap = StrokeCap.round;
    if (darkMode) {
      canvas.drawPath(
        tailPath,
        Paint()
          ..color = accentColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = 7.0 * s
          ..strokeCap = StrokeCap.round,
      );
    }
    canvas.drawPath(tailPath, tailStroke);

    // 2. 猫头与微胖趴边身形轮廓
    final bodyPath = Path()
      ..moveTo(21 * s, 43 * s)
      ..cubicTo(17 * s, 36 * s, 18 * s, 24 * s, 23 * s, 18 * s)
      ..lineTo(22 * s, 5 * s)
      ..lineTo(35 * s, 12 * s)
      ..quadraticBezierTo(44 * s, 9.5 * s, 53 * s, 12 * s)
      ..lineTo(66 * s, 5 * s)
      ..lineTo(65 * s, 18 * s)
      ..cubicTo(70 * s, 24 * s, 71 * s, 36 * s, 67 * s, 43 * s)
      ..close();

    if (isPuffed) {
      // 炸毛彩蛋：头顶和两侧多几撮炸开的小尖毛
      bodyPath
        ..moveTo(39 * s, 11 * s)
        ..lineTo(42 * s, 4.5 * s)
        ..lineTo(45 * s, 10.5 * s)
        ..lineTo(48 * s, 5 * s)
        ..lineTo(50 * s, 11 * s);
    }

    if (darkMode) {
      canvas.drawPath(bodyPath, rimPaint);
    }
    canvas.drawPath(bodyPath, furPaint);

    // 3. 主题色柔和内耳
    final innerEarPaint = Paint()
      ..color = accentColor.withValues(alpha: darkMode ? 0.52 : 0.44);
    canvas.drawPath(
      Path()
        ..moveTo(24.5 * s, 16 * s)
        ..lineTo(24 * s, 8.2 * s)
        ..lineTo(32 * s, 13 * s)
        ..close(),
      innerEarPaint,
    );
    canvas.drawPath(
      Path()
        ..moveTo(63.5 * s, 16 * s)
        ..lineTo(64 * s, 8.2 * s)
        ..lineTo(56 * s, 13 * s)
        ..close(),
      innerEarPaint,
    );

    // 4. 胸口标志性奶白围脖（还原真猫小财下巴白毛）
    final bibPath = Path()
      ..moveTo(34 * s, 35.5 * s)
      ..quadraticBezierTo(37.5 * s, 33.5 * s, 40 * s, 35 * s)
      ..quadraticBezierTo(44 * s, 33 * s, 48 * s, 35 * s)
      ..quadraticBezierTo(50.5 * s, 33.5 * s, 54 * s, 35.5 * s)
      ..quadraticBezierTo(52 * s, 43 * s, 44 * s, 43.2 * s)
      ..quadraticBezierTo(36 * s, 43 * s, 34 * s, 35.5 * s)
      ..close();
    canvas.drawPath(bibPath, Paint()..color = _whiteFur);

    // 5. 圆润琥珀大眼 + 神态
    _paintEyes(canvas, s);

    // 6. 小黑鼻头 + 可爱 w 嘴 / 嘟嘴
    final nosePaint = Paint()..color = const Color(0xFF2D2E35);
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(44 * s, 29.2 * s),
        width: 3.4 * s,
        height: 2.3 * s,
      ),
      nosePaint,
    );
    final mouthPaint = Paint()
      ..color = mood == XiaoCaiMood.overwork ? _alertRed : _cheekPink
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2 * s
      ..strokeCap = StrokeCap.round;
    if (mood == XiaoCaiMood.overwork) {
      canvas.drawArc(
        Rect.fromCenter(
          center: Offset(44 * s, 32.8 * s),
          width: 4.5 * s,
          height: 2.8 * s,
        ),
        math.pi,
        math.pi,
        false,
        mouthPaint,
      );
    } else {
      canvas.drawPath(
        Path()
          ..moveTo(41.4 * s, 31.3 * s)
          ..quadraticBezierTo(42.7 * s, 32.8 * s, 44 * s, 31.3 * s)
          ..quadraticBezierTo(45.3 * s, 32.8 * s, 46.6 * s, 31.3 * s),
        mouthPaint,
      );
    }

    // 7. 标志性长白胡须（左右各 3 根）
    final whiskerPaint = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.15 * s
      ..strokeCap = StrokeCap.round;
    for (final i in [-1, 0, 1]) {
      final dy = i * 2.1 * s;
      final tipDy = i * 3.1 * s;
      canvas.drawPath(
        Path()
          ..moveTo(27.5 * s, 28.2 * s + dy)
          ..quadraticBezierTo(18 * s, 27 * s + dy, 10.5 * s, 28 * s + tipDy),
        whiskerPaint,
      );
      canvas.drawPath(
        Path()
          ..moveTo(60.5 * s, 28.2 * s + dy)
          ..quadraticBezierTo(70 * s, 27 * s + dy, 77.5 * s, 28 * s + tipDy),
        whiskerPaint,
      );
    }

    // 8. 扒在卡片上沿的小黑爪 + 小白袜爪尖
    _paintPaw(canvas, s, 31.5 * s, 43.2 * s, furColor, rimPaint);
    _paintPaw(canvas, s, 56.5 * s, 43.2 * s, furColor, rimPaint);

    // 9. 按状态绘制小道具（咖啡、耳机、Zzz、小鱼干、星星、汗滴警示、花朵）
    _paintProps(canvas, s, furColor);
  }

  void _paintEyes(Canvas canvas, double s) {
    final leftCenter = Offset(34.5 * s, 23.2 * s);
    final rightCenter = Offset(53.5 * s, 23.2 * s);
    const radius = 6.2;

    if (!isPuffed &&
        (isPurring ||
            mood == XiaoCaiMood.completed ||
            mood == XiaoCaiMood.rest)) {
      // 开心 / 呼噜 / 休假：弯弯琥珀笑眼 + 粉腮红
      final smilePaint = Paint()
        ..color = _amberInner
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.2 * s
        ..strokeCap = StrokeCap.round;
      for (final c in [leftCenter, rightCenter]) {
        canvas.drawArc(
          Rect.fromCenter(
            center: c.translate(0, 1.5 * s),
            width: 10.5 * s,
            height: 8 * s,
          ),
          math.pi * 1.12,
          math.pi * 0.76,
          false,
          smilePaint,
        );
      }
      final blushPaint = Paint()..color = _cheekPink.withValues(alpha: 0.55);
      canvas.drawOval(
        Rect.fromCenter(
          center: Offset(26.5 * s, 29 * s),
          width: 4.5 * s,
          height: 2.5 * s,
        ),
        blushPaint,
      );
      canvas.drawOval(
        Rect.fromCenter(
          center: Offset(61.5 * s, 29 * s),
          width: 4.5 * s,
          height: 2.5 * s,
        ),
        blushPaint,
      );
      return;
    }

    if (!isPuffed && mood == XiaoCaiMood.lunch) {
      // 午休：闭眼向下弧线
      final sleepPaint = Paint()
        ..color = _amberInner.withValues(alpha: 0.9)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0 * s
        ..strokeCap = StrokeCap.round;
      for (final c in [leftCenter, rightCenter]) {
        canvas.drawArc(
          Rect.fromCenter(
            center: c.translate(0, -1 * s),
            width: 10 * s,
            height: 7 * s,
          ),
          0.15 * math.pi,
          0.7 * math.pi,
          false,
          sleepPaint,
        );
      }
      return;
    }

    if (!isPuffed && mood == XiaoCaiMood.overwork) {
      // 超 140%：圆润琥珀眼 + 螺旋晕眼
      for (final c in [leftCenter, rightCenter]) {
        canvas.drawCircle(c, radius * s, Paint()..color = _amberInner);
        final spiralPaint = Paint()
          ..color = _pupil
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.45 * s
          ..strokeCap = StrokeCap.round;
        canvas.drawCircle(c, 4.0 * s, spiralPaint);
        canvas.drawCircle(c, 1.7 * s, Paint()..color = _pupil);
      }
      return;
    }

    // 睁开大琥珀眼（支持眨眼压缩、小星星眼、炸毛瞪圆眼）
    final scaleY = (1.0 - blinkProgress).clamp(0.08, 1.0);
    for (final c in [leftCenter, rightCenter]) {
      canvas.save();
      canvas.translate(c.dx, c.dy);
      canvas.scale(1.0, scaleY);

      canvas.drawCircle(Offset.zero, radius * s, Paint()..color = _amberOuter);
      canvas.drawCircle(
        Offset.zero,
        (radius - 1.1) * s,
        Paint()..color = _amberInner,
      );
      final pupilRadius = isPuffed ? 2.4 * s : 3.6 * s;
      canvas.drawCircle(
        Offset(0, 0.2 * s),
        pupilRadius,
        Paint()..color = _pupil,
      );

      // 明亮大眼睛高光
      canvas.drawCircle(
        Offset(-1.9 * s, -1.9 * s),
        1.55 * s,
        Paint()..color = Colors.white,
      );
      canvas.drawCircle(
        Offset(1.7 * s, 1.6 * s),
        0.75 * s,
        Paint()..color = Colors.white.withValues(alpha: 0.9),
      );

      if (!isPuffed && mood == XiaoCaiMood.nearRoundUp) {
        // 凑 0.1h 小鱼干：眼里闪四角小白星
        _drawFourPointStar(
          canvas,
          Offset(0.2 * s, -0.3 * s),
          2.0 * s,
          Colors.white,
        );
      }
      canvas.restore();
    }

    if (isPuffed) {
      // 炸毛小眉
      final browPaint = Paint()
        ..color = darkMode ? _amberInner : _furDark
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.9 * s
        ..strokeCap = StrokeCap.round;
      canvas.drawLine(
        Offset(28 * s, 16 * s),
        Offset(39 * s, 19.5 * s),
        browPaint,
      );
      canvas.drawLine(
        Offset(60 * s, 16 * s),
        Offset(49 * s, 19.5 * s),
        browPaint,
      );
    }
  }

  void _paintPaw(
    Canvas canvas,
    double s,
    double cx,
    double cy,
    Color furColor,
    Paint rimPaint,
  ) {
    final pawRect = RRect.fromRectAndRadius(
      Rect.fromCenter(center: Offset(cx, cy), width: 12 * s, height: 7.2 * s),
      Radius.circular(3.6 * s),
    );
    if (darkMode) {
      canvas.drawRRect(pawRect, rimPaint);
    }
    canvas.drawRRect(pawRect, Paint()..color = furColor);

    // 爪尖小白袜
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(cx, cy + 1.0 * s),
        width: 9.2 * s,
        height: 4.5 * s,
      ),
      Paint()..color = _whiteFur,
    );
    final toeSplit = Paint()
      ..color = furColor.withValues(alpha: 0.45)
      ..strokeWidth = 0.85 * s
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(
      Offset(cx - 1.6 * s, cy + 0.5 * s),
      Offset(cx - 1.6 * s, cy + 3.0 * s),
      toeSplit,
    );
    canvas.drawLine(
      Offset(cx + 1.6 * s, cy + 0.5 * s),
      Offset(cx + 1.6 * s, cy + 3.0 * s),
      toeSplit,
    );
  }

  void _paintProps(Canvas canvas, double s, Color furColor) {
    if (isPuffed) {
      // 炸毛闪电记号
      final bolt = Path()
        ..moveTo(76 * s, 7 * s)
        ..lineTo(72 * s, 13 * s)
        ..lineTo(75.5 * s, 13 * s)
        ..lineTo(73 * s, 19 * s)
        ..lineTo(79 * s, 11.5 * s)
        ..lineTo(75.5 * s, 11.5 * s)
        ..close();
      canvas.drawPath(bolt, Paint()..color = _amberInner);
      return;
    }

    if (isPurring) {
      // 呼噜小爱心
      final heart = Path()
        ..moveTo(75 * s, 15 * s)
        ..cubicTo(71 * s, 11.5 * s, 72.5 * s, 7.5 * s, 75 * s, 10 * s)
        ..cubicTo(77.5 * s, 7.5 * s, 79 * s, 11.5 * s, 75 * s, 15 * s);
      canvas.drawPath(heart, Paint()..color = _cheekPink);
      return;
    }

    switch (mood) {
      case XiaoCaiMood.morning:
        // 主题色小咖啡杯 + 热气
        final cupPaint = Paint()..color = accentColor;
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(71 * s, 32 * s, 9.5 * s, 8.2 * s),
            Radius.circular(2 * s),
          ),
          cupPaint,
        );
        canvas.drawArc(
          Rect.fromLTWH(78.5 * s, 33.5 * s, 4.2 * s, 4.8 * s),
          -math.pi / 2,
          math.pi,
          false,
          Paint()
            ..color = accentColor
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.3 * s,
        );
        final steamPaint = Paint()
          ..color = accentColor.withValues(alpha: 0.7)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.1 * s
          ..strokeCap = StrokeCap.round;
        canvas.drawPath(
          Path()
            ..moveTo(74 * s, 30 * s)
            ..quadraticBezierTo(73 * s, 27 * s, 74.5 * s, 25 * s),
          steamPaint,
        );
        canvas.drawPath(
          Path()
            ..moveTo(77.5 * s, 30 * s)
            ..quadraticBezierTo(76.5 * s, 27 * s, 78 * s, 25 * s),
          steamPaint,
        );
      case XiaoCaiMood.working:
        // 主题色可爱头戴耳机
        canvas.drawArc(
          Rect.fromCenter(
            center: Offset(44 * s, 21.5 * s),
            width: 50 * s,
            height: 33 * s,
          ),
          math.pi * 1.04,
          math.pi * 0.92,
          false,
          Paint()
            ..color = accentColor
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.6 * s
            ..strokeCap = StrokeCap.round,
        );
        final padPaint = Paint()..color = accentColor;
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromCenter(
              center: Offset(18.5 * s, 24.5 * s),
              width: 5.4 * s,
              height: 10.5 * s,
            ),
            Radius.circular(2.7 * s),
          ),
          padPaint,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromCenter(
              center: Offset(69.5 * s, 24.5 * s),
              width: 5.4 * s,
              height: 10.5 * s,
            ),
            Radius.circular(2.7 * s),
          ),
          padPaint,
        );
      case XiaoCaiMood.lunch:
        // 午休 Zzz
        final zPaint = Paint()
          ..color = accentColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5 * s
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round;
        canvas.drawPath(
          Path()
            ..moveTo(70 * s, 10 * s)
            ..lineTo(75 * s, 10 * s)
            ..lineTo(70 * s, 15 * s)
            ..lineTo(75 * s, 15 * s),
          zPaint,
        );
        canvas.drawPath(
          Path()
            ..moveTo(77 * s, 6 * s)
            ..lineTo(80.5 * s, 6 * s)
            ..lineTo(77 * s, 9.5 * s)
            ..lineTo(80.5 * s, 9.5 * s),
          zPaint,
        );
      case XiaoCaiMood.nearRoundUp:
        // 小鱼干
        final fishPaint = Paint()..color = accentColor;
        canvas.save();
        canvas.translate(75 * s, 14 * s);
        canvas.rotate(-0.22);
        canvas.drawOval(
          Rect.fromCenter(center: Offset.zero, width: 10 * s, height: 5.6 * s),
          fishPaint,
        );
        canvas.drawPath(
          Path()
            ..moveTo(4.2 * s, 0)
            ..lineTo(8.5 * s, -3 * s)
            ..lineTo(8.5 * s, 3 * s)
            ..close(),
          fishPaint,
        );
        canvas.drawCircle(
          Offset(-2.4 * s, -0.5 * s),
          0.9 * s,
          Paint()..color = Colors.white,
        );
        canvas.restore();
      case XiaoCaiMood.completed:
        // 达标闪亮小星星
        _drawFourPointStar(
          canvas,
          Offset(75 * s, 11 * s),
          3.4 * s,
          _amberInner,
        );
        _drawFourPointStar(
          canvas,
          Offset(13 * s, 12 * s),
          2.6 * s,
          accentColor,
        );
      case XiaoCaiMood.overwork:
        // 蓝汗滴 + 珊瑚红警示牌
        canvas.drawPath(
          Path()
            ..moveTo(68 * s, 10 * s)
            ..quadraticBezierTo(71 * s, 14.5 * s, 68 * s, 16.5 * s)
            ..quadraticBezierTo(65 * s, 14.5 * s, 68 * s, 10 * s),
          Paint()..color = _sweatBlue,
        );
        final sign = Path()
          ..moveTo(77 * s, 21 * s)
          ..lineTo(71.5 * s, 32 * s)
          ..lineTo(82.5 * s, 32 * s)
          ..close();
        canvas.drawPath(sign, Paint()..color = _alertRed);
        canvas.drawLine(
          Offset(77 * s, 25 * s),
          Offset(77 * s, 28.5 * s),
          Paint()
            ..color = Colors.white
            ..strokeWidth = 1.4 * s
            ..strokeCap = StrokeCap.round,
        );
        canvas.drawCircle(
          Offset(77 * s, 30.2 * s),
          0.8 * s,
          Paint()..color = Colors.white,
        );
      case XiaoCaiMood.rest:
        // 休息小花朵
        final cx = 74.5 * s;
        final cy = 12 * s;
        final petalPaint = Paint()..color = _cheekPink;
        for (var i = 0; i < 5; i++) {
          final angle = i * math.pi * 2 / 5;
          canvas.drawCircle(
            Offset(cx + math.cos(angle) * 2.8 * s, cy + math.sin(angle) * 2.8 * s),
            1.8 * s,
            petalPaint,
          );
        }
        canvas.drawCircle(Offset(cx, cy), 1.6 * s, Paint()..color = _amberInner);
    }
  }

  void _drawFourPointStar(
    Canvas canvas,
    Offset center,
    double r,
    Color color,
  ) {
    final p = Path()
      ..moveTo(center.dx, center.dy - r)
      ..quadraticBezierTo(center.dx, center.dy, center.dx + r, center.dy)
      ..quadraticBezierTo(center.dx, center.dy, center.dx, center.dy + r)
      ..quadraticBezierTo(center.dx, center.dy, center.dx - r, center.dy)
      ..quadraticBezierTo(center.dx, center.dy, center.dx, center.dy - r)
      ..close();
    canvas.drawPath(p, Paint()..color = color);
  }

  @override
  bool shouldRepaint(covariant XiaoCaiPainter oldDelegate) {
    return oldDelegate.mood != mood ||
        oldDelegate.accentColor != accentColor ||
        oldDelegate.darkMode != darkMode ||
        oldDelegate.blinkProgress != blinkProgress ||
        oldDelegate.isPurring != isPurring ||
        oldDelegate.isPuffed != isPuffed;
  }
}
