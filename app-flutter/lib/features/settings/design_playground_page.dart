/// Liquid Glass 设计系统隔离预览页（3.0.0 A1）：
/// 不挂入主导航与业务路由，专供 5 档材质、高光描边、无障碍降级与帧耗时基准验证。
library;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import 'package:love_space/core/theme/glass_theme.dart';
import 'package:love_space/core/theme/glass_tokens.dart';
import 'package:love_space/core/theme/tokens.dart';
import 'package:love_space/core/ui/apple_ui.dart';
import 'package:love_space/core/ui/glass_button.dart';
import 'package:love_space/core/ui/glass_dialog.dart';
import 'package:love_space/core/ui/glass_search_bar.dart';
import 'package:love_space/core/ui/liquid_glass.dart';
import 'package:love_space/core/ui/pressable_scale.dart';
import 'package:love_space/main.dart' show buildAppTheme;

class DesignPlaygroundPage extends StatefulWidget {
  const DesignPlaygroundPage({super.key});

  @override
  State<DesignPlaygroundPage> createState() => _DesignPlaygroundPageState();
}

class _DesignPlaygroundPageState extends State<DesignPlaygroundPage> {
  bool _reduceTransparency = false;
  bool _reduceMotion = false;
  bool _enableSpecular = true;
  bool _forceDark = false;
  int _pressCount = 0;
  double? _lastUiMs;
  double? _lastRasterMs;
  bool _timingsAttached = false;
  final TextEditingController _searchCtrl = TextEditingController();

  late final TimingsCallback _timingsCallback = _onTimings;

  @override
  void initState() {
    super.initState();
    SchedulerBinding.instance.addTimingsCallback(_timingsCallback);
    _timingsAttached = true;
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    if (_timingsAttached) {
      SchedulerBinding.instance.removeTimingsCallback(_timingsCallback);
      _timingsAttached = false;
    }
    super.dispose();
  }

  void _onTimings(List<FrameTiming> timings) {
    if (!mounted || timings.isEmpty) return;
    final latest = timings.last;
    final uiMs = latest.buildDuration.inMicroseconds / 1000.0;
    final rasterMs = latest.rasterDuration.inMicroseconds / 1000.0;
    if ((_lastUiMs != null && (uiMs - _lastUiMs!).abs() < 0.05) &&
        (_lastRasterMs != null && (rasterMs - _lastRasterMs!).abs() < 0.05)) {
      return;
    }
    setState(() {
      _lastUiMs = uiMs;
      _lastRasterMs = rasterMs;
    });
  }

  ThemeData _buildPreviewTheme(BuildContext context) {
    final base = Theme.of(context);
    final brightness = _forceDark ? Brightness.dark : base.brightness;
    final ext = GlassThemeExtension.fromBrightness(
      brightness,
      reduceTransparency: _reduceTransparency,
      reduceMotion: _reduceMotion,
    );
    return buildAppTheme(
      base.colorScheme.primary,
      brightness,
      motion: !_reduceMotion,
    ).copyWith(
      extensions: <ThemeExtension<dynamic>>[ext],
    );
  }

  @override
  Widget build(BuildContext context) {
    final previewTheme = _buildPreviewTheme(context);
    final uiText = _lastUiMs == null ? '--' : _lastUiMs!.toStringAsFixed(1);
    final rasterText =
        _lastRasterMs == null ? '--' : _lastRasterMs!.toStringAsFixed(1);

    return AnimatedTheme(
      duration: Duration.zero,
      data: previewTheme,
      child: Builder(
        builder: (context) {
          final cs = Theme.of(context).colorScheme;
          return Scaffold(
            appBar: const AppleGlassAppBar(
              collapsedTitle: 'Liquid Glass Playground',
            ),
            body: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: <Color>[
                    cs.primaryContainer.withValues(alpha: 0.72),
                    cs.secondaryContainer.withValues(alpha: 0.64),
                    cs.surface,
                  ],
                ),
              ),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(
                  Spacing.pagePad,
                  Spacing.lg,
                  Spacing.pagePad,
                  Spacing.pageBottom,
                ),
                children: <Widget>[
                  LiquidGlassCard(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          '实时控制与帧率监控',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        const SizedBox(height: Spacing.xs),
                        Text(
                          'UI: $uiText ms · Raster: $rasterText ms（目标 < 16.6 ms）',
                          key: const Key('playground-frame-stats'),
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        const Divider(height: Spacing.lg),
                        SwitchListTile.adaptive(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('降透明模式'),
                          value: _reduceTransparency,
                          onChanged: (v) =>
                              setState(() => _reduceTransparency = v),
                        ),
                        SwitchListTile.adaptive(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('减弱动效'),
                          value: _reduceMotion,
                          onChanged: (v) => setState(() => _reduceMotion = v),
                        ),
                        SwitchListTile.adaptive(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('镜面高光'),
                          value: _enableSpecular,
                          onChanged: (v) =>
                              setState(() => _enableSpecular = v),
                        ),
                        SwitchListTile.adaptive(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('暗色预览'),
                          value: _forceDark,
                          onChanged: (v) => setState(() => _forceDark = v),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: Spacing.lg),
                  for (final tier in GlassTier.values) ...<Widget>[
                    _TierSpecimen(
                      tier: tier,
                      enableSpecular: _enableSpecular,
                    ),
                    const SizedBox(height: Spacing.md),
                  ],
                  LiquidGlassSurface(
                    key: const Key('playground-crystal-role-dock'),
                    role: GlassRole.dock,
                    enableSpecular: _enableSpecular,
                    borderRadius: BorderRadius.circular(AppRadius.xl),
                    padding: const EdgeInsets.all(Spacing.cardPad),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          '极清透液态玻璃（定稿：0.06 / σ2 / 0.26 / 0.48）',
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        const SizedBox(height: Spacing.xs),
                        Text(
                          '壳层 role=dock（alpha 0.06, σ=2.0, sat=1.28, rim=0.48）',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: Spacing.md),
                  LiquidGlassCard(
                    key: const Key('playground-crystal-role-content'),
                    role: GlassRole.content,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          '清透内容卡片（role=content）',
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        const SizedBox(height: Spacing.xs),
                        Text(
                          '静态零 BackdropFilter，浅底 0.26 / 暗底 0.28 + 定向折射亮边 0.48',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: Spacing.sm),
                  PressableScale(
                    onTap: () => setState(() => _pressCount += 1),
                    child: LiquidGlassCard(
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: <Widget>[
                          Text(
                            '按压反馈测试（触发 $_pressCount 次）',
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                          const Icon(Icons.touch_app_rounded),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: Spacing.lg),
                  LiquidGlassCard(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        Text(
                          'A2 共享玻璃组件示例',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        const SizedBox(height: Spacing.md),
                        GlassSearchBar(
                          capsuleKey: const Key('playground-a2-search'),
                          controller: _searchCtrl,
                          hintText: '搜索玻璃组件或记忆…',
                          enableBlur: true,
                          onClear: _searchCtrl.clear,
                        ),
                        const SizedBox(height: Spacing.md),
                        Wrap(
                          spacing: Spacing.sm,
                          runSpacing: Spacing.sm,
                          children: <Widget>[
                            GlassButton(
                              label: '主按钮',
                              variant: GlassButtonVariant.primary,
                              onPressed: () {},
                            ),
                            GlassButton(
                              label: '次按钮',
                              variant: GlassButtonVariant.secondary,
                              onPressed: () {},
                            ),
                            GlassButton(
                              key: const Key('playground-a2-open-dialog'),
                              label: '弹窗过渡预览',
                              variant: GlassButtonVariant.pill,
                              icon: Icons.open_in_new_rounded,
                              enableBlur: true,
                              onPressed: () => showGlassDialog<void>(
                                context: context,
                                builder: (ctx) => GlassDialog(
                                  title: const Text('A2 玻璃弹窗示例'),
                                  content: const Text(
                                    '弹窗组合复用 LiquidGlassSurface，并随无障碍设置自动退化透明与过渡动画。',
                                  ),
                                  actions: <Widget>[
                                    GlassButton(
                                      label: '知道了',
                                      variant: GlassButtonVariant.primary,
                                      onPressed: () => Navigator.pop(ctx),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class _TierSpecimen extends StatelessWidget {
  const _TierSpecimen({
    required this.tier,
    required this.enableSpecular,
  });

  final GlassTier tier;
  final bool enableSpecular;

  @override
  Widget build(BuildContext context) {
    final spec = GlassTierSpec.of(tier);
    return LiquidGlassSurface(
      tier: tier,
      sigma: spec.sigma,
      enableSpecular: enableSpecular,
      borderRadius: BorderRadius.circular(AppRadius.large),
      padding: const EdgeInsets.all(Spacing.cardPad),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: <Widget>[
          Text(
            tier.name,
            style: Theme.of(context).textTheme.titleSmall,
          ),
          Text(
            'sigma=${spec.sigma.toStringAsFixed(0)} · sat=${spec.saturation}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }
}
