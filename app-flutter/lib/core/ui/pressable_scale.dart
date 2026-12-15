/// 2.4.10 附录 B ②：按压四段反馈——通用按压组件。
/// 按下即有微反馈（scale 0.97，快速档 120ms），手指未松持续保持
///（进行中/落点确认两段由宿主的 loading/结果反馈承担，与
/// SubmitMorph/HoldToConfirm 等既有组件拼成完整四段）。
/// 动画只动 transform；[motion]=false 时退化为直接 tap（总开关门控）。
library;

import 'package:flutter/material.dart';

import 'package:love_space/core/theme/glass_theme.dart';
import 'package:love_space/core/theme/motion.dart';

class PressableScale extends StatefulWidget {
  const PressableScale({
    super.key,
    required this.child,
    required this.onTap,
  });

  final Widget child;
  final VoidCallback? onTap;

  @override
  State<PressableScale> createState() => _PressableScaleState();
}

class _PressableScaleState extends State<PressableScale> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final reduceMotion = GlassThemeExtension.of(context).effectiveReduceMotion(context);
    return GestureDetector(
      onTapDown: widget.onTap == null ? null : (_) => setState(() => _down = true),
      onTapUp: (_) => setState(() => _down = false),
      onTapCancel: () => setState(() => _down = false),
      onTap: widget.onTap,
      child: AnimatedOpacity(
        opacity: (reduceMotion && _down) ? 0.72 : 1.0,
        duration: reduceMotion ? Duration.zero : Motion.fast,
        child: AnimatedScale(
          scale: reduceMotion ? 1.0 : (_down ? 0.97 : 1.0),
          duration: reduceMotion ? Duration.zero : Motion.fast,
          curve: _down ? Curves.easeOut : Curves.easeOutBack,
          child: widget.child,
        ),
      ),
    );
  }
}

/// 不参与手势竞技场的纯按压微缩放反馈（基于 [Listener]，与内部 [InkWell] 完全零冲突）。
class GlassTapScale extends StatefulWidget {
  const GlassTapScale({
    super.key,
    required this.child,
    this.enabled = true,
    this.pressedScale = 0.94,
  });

  final Widget child;
  final bool enabled;
  final double pressedScale;

  @override
  State<GlassTapScale> createState() => _GlassTapScaleState();
}

class _GlassTapScaleState extends State<GlassTapScale> {
  bool _down = false;

  void _setDown(bool next) {
    if (_down == next || !mounted) return;
    setState(() => _down = next);
  }

  @override
  Widget build(BuildContext context) {
    final reduceMotion =
        GlassThemeExtension.of(context).effectiveReduceMotion(context);
    final active = widget.enabled && _down;
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: widget.enabled ? (_) => _setDown(true) : null,
      onPointerUp: (_) => _setDown(false),
      onPointerCancel: (_) => _setDown(false),
      child: AnimatedScale(
        scale: reduceMotion ? 1.0 : (active ? widget.pressedScale : 1.0),
        duration: reduceMotion ? Duration.zero : Motion.fast,
        curve: active ? Curves.easeOut : Curves.easeOutBack,
        child: widget.child,
      ),
    );
  }
}
