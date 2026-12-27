/// 报备中心四页签一壳（主要页面真改版式令 · 对齐心邻 V3 原型）。
///
/// 一屏四页签：`今日 / 轨迹 / 手机 / 设置`，使用 [IndexedStack] 常驻状态：
/// · 顶栏：固定真毛玻璃 [AppleGlassAppBar]（返回键 + 当前页签标题 + 右侧副题）；
/// Bottom navigation shares the canvas. Only the selected tab paints glass.
/// · 悬浮 `+` 互动钮：今日 / 轨迹 / 手机三页可见（设置页隐藏，与 V3 原型一致），
///   点开「想 TA 一下」互动抽屉 [showPeerPokeSheet]。
///
/// 旧路由 `/together/peer-report`、`/together/peer-report/track`、
/// `/together/peer-report/phone`、`/settings/peer-share` 全部映射到本壳对应
/// [initialTab]（0..3），保证所有既有入口零失效。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/theme/glass_luminance.dart';
import '../../core/theme/glass_theme.dart';
import '../../core/theme/tokens.dart';
import '../../core/ui/apple_ui.dart';
import '../../core/ui/motion_indexed_stack.dart';
import '../../core/ui/pressable_scale.dart';
import '../settings/peer_share_settings_page.dart';
import '../shell/web_chrome.dart'
    show ChromeMetrics, DockSelectionTrack, WebBackButton;
import 'peer_phone_page.dart';
import 'peer_poke_sheet.dart';
import 'peer_report_page.dart';
import 'peer_track_page.dart';

class PeerHubPage extends ConsumerStatefulWidget {
  const PeerHubPage({super.key, this.initialTab = 0});

  /// 0 = 今日，1 = 轨迹，2 = 手机，3 = 设置。
  final int initialTab;

  @override
  ConsumerState<PeerHubPage> createState() => _PeerHubPageState();
}

class _PeerHubPageState extends ConsumerState<PeerHubPage> {
  late int _tab = widget.initialTab.clamp(0, 3);

  /// 懒建保活集合：仅首次切到的页签才创建实体树，建后由 IndexedStack 保活，
  /// 避免在今日/设置等非地图页签时提前创建轨迹页 AndroidView。
  late final Set<int> _activated = <int>{_tab};

  static const List<({String title, String sub, IconData icon, String label})>
  _tabs = [
    (
      title: '今日',
      sub: '实时状态 · 双方透明',
      icon: Icons.schedule_rounded,
      label: '今日',
    ),
    (
      title: '轨迹',
      sub: '实时路线 · 时间轴回放',
      icon: Icons.location_on_rounded,
      label: '轨迹',
    ),
    (
      title: '手机使用',
      sub: '24h 分布 · 软件时间流',
      icon: Icons.smartphone_rounded,
      label: '手机',
    ),
    (
      title: '报备设置',
      sub: '随时可关 · 双方透明',
      icon: Icons.verified_user_rounded,
      label: '设置',
    ),
  ];

  /// 轨迹页是否处于全屏（全屏时隐藏本壳的返回栏 / 底栏 / 悬浮 +）。
  bool _trackFullscreen = false;

  void _setTab(int index) {
    final next = index.clamp(0, 3);
    if (next == _tab) return;
    setState(() {
      _tab = next;
      _activated.add(next);
      if (next != 1) _trackFullscreen = false; // 离开轨迹页自动收回全屏态
    });
  }

  Widget _buildTab(int index) {
    if (!_activated.contains(index)) {
      return const SizedBox.shrink();
    }
    return switch (index) {
      0 => PeerReportPage(embedded: true, onSwitchTab: _setTab),
      1 => PeerTrackPage(
        embedded: true,
        onSwitchTab: _setTab,
        onFullscreenChanged: (v) {
          if (_trackFullscreen != v) setState(() => _trackFullscreen = v);
        },
      ),
      2 => PeerPhonePage(embedded: true, onSwitchTab: _setTab),
      3 => const PeerShareSettingsPage(embedded: true),
      _ => const SizedBox.shrink(),
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final bottomPad = MediaQuery.paddingOf(context).bottom;
    final topInset = MediaQuery.paddingOf(context).top + kToolbarHeight;
    final meta = _tabs[_tab];
    final hideChrome = _trackFullscreen && _tab == 1;

    final dockHeight = bottomPad + ChromeMetrics.dockInset +
        ChromeMetrics.navItemHeight + ChromeMetrics.dockPadding * 2;
    final canvas = ApplePageBackground.gradientFor(theme);
    final bodyHeight = MediaQuery.sizeOf(context).height;
    final edge = Color.lerp(
      canvas.colors[1],
      canvas.colors.last,
      (1 - dockHeight / (bodyHeight * (1 - canvas.stops![1]))).clamp(0.0, 1.0),
    )!;
    return GlassBackdropHost(
      trigger: _tab,
      fallbackColor: appleCanvasColor(theme),
      child: Scaffold(
        backgroundColor: appleCanvasColor(theme),
        extendBodyBehindAppBar: true,
        appBar: hideChrome
            ? null
            : AppleGlassAppBar(
                clearCapsules: true,
                collapsedTitle: meta.title,
                collapseProgress: 1.0,
                leading: WebBackButton(
                  key: const Key('peer-hub-back'),
                  onPressed: () {
                    if (context.canPop()) {
                      context.pop();
                    } else {
                      Navigator.of(context).maybePop();
                    }
                  },
                ),
                actions: [
                  Padding(
                    padding: const EdgeInsets.only(right: Spacing.lg),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 164),
                      child: Center(
                        child: Builder(
                          builder: (barCtx) {
                            final g = GlassThemeExtension.of(barCtx);
                            final overDark = g.adaptiveIsOverDark(barCtx);
                            return Text(
                              meta.sub,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: g.adaptiveGlassForeground(
                                  cs,
                                  emphasis: false,
                                  darkOverride: overDark,
                                ),
                                shadows: g.adaptiveGlassTextShadows(
                                  barCtx,
                                  darkOverride: overDark,
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                  ),
                ],
              ),
        body: Stack(
          children: [
            Positioned.fill(
              child: GlassBackdropContent(
                child: ApplePageBackground(
                  child: Padding(
                    padding: EdgeInsets.only(
                      top: hideChrome ? 0 : topInset,
                      bottom: hideChrome ? 0 : dockHeight,
                    ),
                    child: ClipRect(
                      key: const Key('peer-hub-viewport'),
                      child: ShellChromeScope(
                        topInset: 0,
                        child: MotionIndexedStack(
                          index: _tab,
                          motion: _tab != 1,
                          children: [for (var i = 0; i < 4; i++) _buildTab(i)],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (!hideChrome &&
                !GlassThemeExtension.of(context).effectiveReduceTransparency(context))
              Positioned(
                left: 0,
                right: 0,
                bottom: dockHeight,
                height: 20,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          edge.withValues(alpha: 0),
                          edge,
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            // V3 悬浮 `+` 互动按钮（今日 / 轨迹 / 手机三页展示，设置页隐藏）
            if (_tab != 3 && !hideChrome)
              Positioned(
                right: 18,
                bottom: bottomPad + 92,
                child: GlassTapScale(
                  pressedScale: 0.92,
                  child: Container(
                    key: const Key('peer-hub-fab'),
                    width: 50,
                    height: 50,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: cs.primary,
                      boxShadow: [
                        BoxShadow(
                          color: cs.primary.withValues(
                            alpha: dark ? 0.45 : 0.34,
                          ),
                          blurRadius: 16,
                          offset: const Offset(0, 6),
                        ),
                      ],
                    ),
                    child: Material(
                      type: MaterialType.transparency,
                      shape: const CircleBorder(),
                      child: InkWell(
                        customBorder: const CircleBorder(),
                        onTap: () => showPeerPokeSheet(context, ref),
                        child: Icon(
                          Icons.add_rounded,
                          size: 26,
                          color: cs.onPrimary,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            // Keep the dock clear even when list text scrolls to its edge.
            if (!hideChrome)
              Positioned(
                left: ChromeMetrics.dockInset,
                right: ChromeMetrics.dockInset,
                bottom: bottomPad + ChromeMetrics.dockInset,
                child: Padding(
                  key: const Key('peer-hub-tabbar'),
                  padding: const EdgeInsets.all(ChromeMetrics.dockPadding),
                  child: DockSelectionTrack(
                    count: _tabs.length,
                    selection: _tab,
                    onSelect: _setTab,
                    child: Row(
                      children: [
                        for (var i = 0; i < _tabs.length; i++)
                          Expanded(
                            child: GlassAdaptiveToneProbe(
                              defaultDark: dark,
                              disabled: GlassThemeExtension.of(context)
                                      .effectiveReduceTransparency(context) ||
                                  !GlassThemeExtension.of(context).autoContrast,
                              child: _HubTabItem(
                                key: Key('peer-hub-tab-$i'),
                                icon: _tabs[i].icon,
                                label: _tabs[i].label,
                                selected: _tab == i,
                                onTap: () => _setTab(i),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _HubTabItem extends StatelessWidget {
  const _HubTabItem({
    super.key,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final glass = GlassThemeExtension.of(context);
    final overDark = glass.adaptiveIsOverDark(context);
    final reduceMotion = glass.effectiveReduceMotion(context);
    final textShadows = glass.adaptiveGlassTextShadows(
      context,
      darkOverride: overDark,
    );
    final fg = selected
        ? glass.adaptiveGlassAccent(cs, darkOverride: overDark)
        : (overDark
            ? Colors.white.withValues(alpha: 0.88)
            : (glass.isDark
                ? const Color(0xFF14161B).withValues(alpha: 0.78)
                : Color.lerp(cs.onSurfaceVariant, cs.onSurface, 0.55)!));

    return Semantics(
      selected: selected,
      button: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: SizedBox(
          height: ChromeMetrics.navItemHeight,
          child: TweenAnimationBuilder<Color?>(
            tween: ColorTween(end: fg),
            duration: reduceMotion
                ? Duration.zero
                : const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
            builder: (context, animatedFg, _) {
              final color = animatedFg ?? fg;
              return Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    icon,
                    size: ChromeMetrics.navIconSize,
                    color: color,
                    shadows: textShadows,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    label,
                    maxLines: 1,
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontSize: ChromeMetrics.navLabelSize,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
                      color: color,
                      shadows: textShadows,
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}
