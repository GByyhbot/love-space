/// 2.4.10 第 01 项「点赞爆粒子」（Like Burst）统一组件：
/// 点击点赞：爱心 1→0.8→1.2→1（带回弹）+ 由灰变红，周围炸开 8 个
/// 彩色小圆点向外飞散淡出；总时长约 600ms。取消点赞：只做颜色/缩放
/// 的简洁反向（1→0.85→1），不放粒子（数字滚动由宿主 LikeCountLabel 承担）。
///
/// 🔴 动画只跟随已确认状态呈现：触发时机 = 点击（乐观期即刻），
/// 服务端失败回滚时 liked 翻回，走「取消」同款简洁反向——与现行
/// 「成功通知在服务端确认后」纪律一致，不引入假成功状态。
/// 粒子挂在按钮局部 Stack（Icon 区）内，不铺卡片级覆盖层（冻结教训）。
/// 动画只动 transform/opacity；时长 600ms 为命名常量。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'package:love_space/core/theme/glass_theme.dart' show MotionPolicyX;

/// 点赞爆粒子总时长（提示词钦定约 600ms）。
const Duration kLikeBurstDuration = Duration(milliseconds: 600);

/// 爆点数量（提示词钦定 8 个）。
const int kLikeBurstCount = 8;

/// 点赞按钮爱心（含爆粒子动画）：[liked] 为真源（Record.likes），
/// [onTap] 由宿主接现行点赞切换（乐观翻转 → 服务端确认 → 失败回滚）。
class LikeBurstIcon extends StatefulWidget {
  const LikeBurstIcon({
    super.key,
    required this.liked,
    required this.onTap,
    this.size = 18,
    this.color,
    this.idleColor,
  });

  final bool liked;
  final VoidCallback onTap;
  final double size;
  final Color? color;
  final Color? idleColor;

  @override
  State<LikeBurstIcon> createState() => _LikeBurstIconState();
}

class _LikeBurstIconState extends State<LikeBurstIcon>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: kLikeBurstDuration,
  );
  bool _burst = false; // 本次动画是否爆粒子（点赞方向）

  void _tap() {
    // 动效关闭：只翻转点赞（颜色跟随 liked），不缩放、不放粒子。
    if (!context.motionOn) {
      widget.onTap();
      return;
    }
    setState(() => _burst = !widget.liked);
    _c.forward(from: 0);
    widget.onTap();
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final motion = context.motionOn;
    final fill = widget.liked
        ? (widget.color ?? cs.error)
        : (widget.idleColor ?? cs.outline);
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: _tap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        child: SizedBox(
          width: widget.size + kLikeBurstCount,
          height: widget.size + 8,
          child: Stack(
            clipBehavior: Clip.none,
            alignment: Alignment.center,
            children: [
              // 8 个彩色小圆点（仅点赞方向放粒子）
              if (motion && _burst)
                Positioned.fill(
                  child: IgnorePointer(
                    child: CustomPaint(
                      painter: _LikeParticlePainter(_c, [
                        fill,
                        cs.tertiary,
                        Colors.orangeAccent,
                        Colors.lightBlueAccent,
                      ]),
                    ),
                  ),
                ),
              ScaleTransition(
                scale: !motion
                    ? const AlwaysStoppedAnimation(1.0)
                    : _burst
                    ? _burstScale
                    : _cancelScale,
                child: TweenAnimationBuilder<Color?>(
                  tween: ColorTween(end: fill),
                  duration: context.motionOn
                      ? const Duration(milliseconds: 240)
                      : Duration.zero,
                  builder: (_, color, _) => Icon(
                    Icons.favorite_rounded,
                    size: widget.size,
                    color: color,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // 点赞序列：1→0.8（快）→1.2（回弹过冲）→1。
  Animation<double> get _burstScale => TweenSequence<double>([
    TweenSequenceItem(
      tween: Tween(
        begin: 1.0,
        end: 0.8,
      ).chain(CurveTween(curve: Curves.easeOut)),
      weight: 25,
    ),
    TweenSequenceItem(
      tween: Tween(
        begin: 0.8,
        end: 1.2,
      ).chain(CurveTween(curve: Curves.easeOutBack)),
      weight: 45,
    ),
    TweenSequenceItem(
      tween: Tween(
        begin: 1.2,
        end: 1.0,
      ).chain(CurveTween(curve: Curves.easeOut)),
      weight: 30,
    ),
  ]).animate(_c);

  // 取消序列（简洁反向）：1→0.85→1，不放粒子。
  Animation<double> get _cancelScale => TweenSequence<double>([
    TweenSequenceItem(
      tween: Tween(
        begin: 1.0,
        end: 0.85,
      ).chain(CurveTween(curve: Curves.easeOut)),
      weight: 40,
    ),
    TweenSequenceItem(
      tween: Tween(
        begin: 0.85,
        end: 1.0,
      ).chain(CurveTween(curve: Curves.easeOutBack)),
      weight: 60,
    ),
  ]).animate(_c);
}

class _LikeParticlePainter extends CustomPainter {
  _LikeParticlePainter(this.animation, this.colors) : super(repaint: animation);

  final Animation<double> animation;
  final List<Color> colors;

  @override
  void paint(Canvas canvas, Size size) {
    final p = ((animation.value - 0.16) / 0.84).clamp(0.0, 1.0);
    if (p <= 0 || p >= 1) return;
    final center = size.center(Offset.zero);
    final paint = Paint();
    final travel = Curves.easeOutCubic.transform(p);
    final alpha = (p / 0.12).clamp(0.0, 1.0) * (1 - p * p);
    for (var i = 0; i < kLikeBurstCount; i++) {
      final angle = (i + 0.5) * 2 * math.pi / kLikeBurstCount;
      final radius = size.shortestSide * 0.26 + (16 + i % 3 * 3) * travel;
      paint.color = colors[i % colors.length].withValues(alpha: alpha);
      canvas.drawCircle(
        center + Offset(math.cos(angle), math.sin(angle)) * radius,
        (2.8 - 1.9 * p) * (i.isEven ? 1.0 : 0.82),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _LikeParticlePainter old) =>
      old.animation != animation || old.colors != colors;
}

/// 点赞数标签（数字滚动 +1）：点赞方向新值从下方滚入（向上滚动），
/// 取消方向只淡切（提示词：取消不滚数）。其余文案/口径不变。
class LikeCountLabel extends StatelessWidget {
  const LikeCountLabel({
    super.key,
    required this.liked,
    required this.count,
    this.style,
    this.minWidth,
  });

  final bool liked;
  final int count;
  final TextStyle? style;
  final double? minWidth;

  @override
  Widget build(BuildContext context) {
    final fontSize =
        style?.fontSize ?? Theme.of(context).textTheme.bodyMedium?.fontSize ?? 14;
    // 占位保留「喜欢」两字宽度（约 2.3 个字宽），0↔1 切换时图标与右侧按钮零位移。
    final reservedWidth = minWidth ?? (fontSize * 2.3).ceilToDouble();
    return ConstrainedBox(
      constraints: BoxConstraints(minWidth: reservedWidth),
      child: AnimatedSwitcher(
        duration: context.motionOn
            ? const Duration(milliseconds: 220)
            : Duration.zero,
        switchInCurve: Curves.easeOut,
        switchOutCurve: Curves.easeIn,
        layoutBuilder: (current, previous) => ClipRect(
          child: Stack(
            alignment: Alignment.centerLeft,
            children: [...previous, ?current],
          ),
        ),
        transitionBuilder: (child, anim) => AnimatedBuilder(
          animation: anim,
          child: child,
          builder: (_, child) => FractionalTranslation(
            translation: Offset(
              0,
              liked
                  ? (anim.status == AnimationStatus.reverse ? -1 : 1) *
                        (1 - anim.value)
                  : 0,
            ),
            child: FadeTransition(opacity: anim, child: child),
          ),
        ),
        child: Text(
          count <= 0 ? '喜欢' : '$count',
          key: ValueKey('like-count-$count'),
          style: style,
        ),
      ),
    );
  }
}
