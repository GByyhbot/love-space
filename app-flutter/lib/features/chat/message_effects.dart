part of 'messages_page.dart';

// ── 2.4.10 第 09 项：双击爱心回应（动画件）────────────────────────
// 五颗大小不一的爱心从手指落点弹出，先交错散开，再沿同一条弧线
// 一起拐向顶栏对方头像，越靠近越小，最后被头像吸入；全程路径连续
// 无接点回跳。到达后 [onArrive] 触发头像缩放回弹。
// 动画只动 transform/opacity；总时长 1.2s 为命名常量。
const Duration kHeartFlightDuration = Duration(milliseconds: 1200);

class _HeartFlight extends StatefulWidget {
  const _HeartFlight({
    required this.start,
    required this.end,
    required this.onArrive,
  });

  final Offset start;
  final Offset end;
  final VoidCallback onArrive;

  @override
  State<_HeartFlight> createState() => _HeartFlightState();
}

class _HeartFlightState extends State<_HeartFlight>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
      vsync: this, duration: kHeartFlightDuration)
    ..addStatusListener((s) {
      // 到达只回调一次（原实现同步 + microtask 各调一次，共两次）；
      // OverlayEntry 由页面在 onArrive 内摘除。
      if (s == AnimationStatus.completed && mounted) widget.onArrive();
    });

  // 五颗：大小不一 + 错峰出发（提示词钦定交错散开）。
  static const _hearts = <(double, double)>[
    (20, 0.00), (13, 0.10), (17, 0.06), (11, 0.14), (15, 0.03),
  ];

  @override
  void initState() {
    super.initState();
    _c.forward();
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  // 同一条弧线：二次贝塞尔，控制点 = 起终点中点沿法线上抬。
  Offset _bezier(Offset a, Offset b, double t) {
    final mid = (a + b) / 2;
    final d = b - a;
    final n = Offset(-d.dy, d.dx);
    final ctrl = mid + n * 0.35;
    final q1 = a + (ctrl - a) * t;
    final q2 = ctrl + (b - ctrl) * t;
    return q1 + (q2 - q1) * t;
  }

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: Stack(children: [
        for (final (size, delay) in _hearts)
          AnimatedBuilder(
            animation: _c,
            builder: (context, _) {
              final p = ((_c.value - delay) / (1 - delay)).clamp(0.0, 1.0);
              final travel = Curves.easeInOutCubic.transform(p);
              final spread = math.sin(math.pi * p) * math.pow(1 - p, 2);
              final scatter = Offset(math.cos(size) * 34, math.sin(size) * 28)
                  * spread.toDouble();
              final pos = _bezier(widget.start, widget.end, travel) + scatter;
              final scale = 1.0 - 0.74 * travel;
              final opacity = (p / 0.08).clamp(0.0, 1.0) *
                  ((1 - p) / 0.12).clamp(0.0, 1.0);
              return Positioned(
                left: pos.dx - size / 2,
                top: pos.dy - size / 2,
                child: Transform.scale(
                  scale: scale,
                  child: Opacity(
                    opacity: opacity.clamp(0.0, 1.0),
                    child: Icon(Icons.favorite_rounded,
                        size: size,
                        color: Theme.of(context).colorScheme.primary),
                  ),
                ),
              );
            },
          ),
      ]),
    );
  }
}

/// 顶栏头像脉冲包装：爱心到达时缩一下再弹回原尺寸（tick 变化触发）。
class _PulsingAvatar extends StatefulWidget {
  const _PulsingAvatar({super.key, required this.pulse, required this.child});
  final int pulse;
  final Widget child;

  @override
  State<_PulsingAvatar> createState() => _PulsingAvatarState();
}

class _PulsingAvatarState extends State<_PulsingAvatar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 320));

  @override
  void didUpdateWidget(covariant _PulsingAvatar old) {
    super.didUpdateWidget(old);
    if (old.pulse != widget.pulse && context.motionOn) _c.forward(from: 0);
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      builder: (context, child) {
        final t = _c.value;
        // 缩一下（0.8）再弹回 1（easeOutBack 回弹）。
        final scale = t < 0.28
            ? 1 - 0.18 * Curves.easeOut.transform(t / 0.28)
            : 0.82 + 0.18 * Curves.easeOutBack.transform((t - 0.28) / 0.72);
        return Transform.scale(scale: scale, child: child);
      },
      child: widget.child,
    );
  }
}

// ── 2.4.10 第 08 项：正在输入胶囊 ────────────────────────────────
/// 「正在输入」胶囊：从右侧滑入盖住副标题区（标题行完整露出，主人
/// 裁定形态），三点依次错峰跳动；停止输入后带回弹滑出（由
/// AnimatedSwitcher 反向 transition 承担）。显隐以服务端信号为准，
/// 本地不自造假状态。
class _TypingPill extends StatefulWidget {
  const _TypingPill({super.key, this.immersive = false});
  final bool immersive;

  @override
  State<_TypingPill> createState() => _TypingPillState();
}

class _TypingPillState extends State<_TypingPill>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 900));

  // 动效关闭时不跑循环（三点静止）；开关变化经主题/MediaQuery 依赖自动同步。
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (context.motionOn) {
      if (!_c.isAnimating) _c.repeat();
    } else {
      _c.stop();
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final darkChrome = widget.immersive;
    final fg = darkChrome ? Colors.white : cs.primary;
    final bg = darkChrome
        ? Colors.white.withValues(alpha: 0.22)
        : cs.primary.withValues(alpha: 0.12);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(99),
        border: darkChrome
            ? Border.all(
                color: Colors.white.withValues(alpha: 0.36),
                width: 0.8,
              )
            : null,
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Text('正在输入',
            style: Theme.of(context)
                .textTheme
                .labelSmall
                ?.copyWith(color: fg, fontWeight: FontWeight.w600)),
        const SizedBox(width: 4),
        AnimatedBuilder(
          animation: _c,
          builder: (context, _) {
            final motion = context.motionOn;
            return Row(mainAxisSize: MainAxisSize.min, children: [
            for (var i = 0; i < 3; i++)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 1.5),
                child: Transform.translate(
                  // 三点依次错峰跳动（相位差 0.33）；动效关闭时静止在基线。
                  offset: Offset(0,
                      motion ? -3 * _bounce((_c.value - i * 0.33) % 1.0) : 0),
                  child: Container(
                    width: 4,
                    height: 4,
                    decoration: BoxDecoration(color: fg, shape: BoxShape.circle),
                  ),
                ),
              ),
          ]);
          },
        ),
      ]),
    );
  }

  // 单点跳动曲线：0→1 内先升后落（sin 半周期）。
  double _bounce(double t) {
    final x = t.clamp(0.0, 1.0);
    return x <= 0 ? 0 : math.sin(math.pi * x).clamp(0.0, 1.0);
  }
}
