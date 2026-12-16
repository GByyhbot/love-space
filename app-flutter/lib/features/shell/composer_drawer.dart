/// 2.3.6 发布抽屉（主人构想、效果图已拍板）：Dock 上滑 / 点把手唤出，
/// 标题「记录此刻」+ 副题；类型快捷格 3 列 × 2 行。
///
/// 2026-12-03 改版（机主定稿）：不再以底部弹层（showModalBottomSheet）
/// 呈现——内容改由 WebDock 本体原地向上长高展开（同宽同留白、底行即
/// Dock 导航本体、停稳后同 Dock 玻璃材质），本文件只提供展开区内容
/// [ComposerDrawerContent]，展开/收起动画与表面材质由 WebDock 承担。
///
/// 🔴 目标映射以现行入口实读为唯一事实（composer 弹层唯一 kind=post + 媒体
/// 入口；mood 需 emoji 选择器、surprise 需 publish_at、ledger 结构独立——
/// composer 表单不兼容）：
/// · 发动态/传照片 → composer 弹层原链（传照片自动触发图/视频选择）；
/// · 记心情/写日记/留惊喜/记一笔 → 各自既有入口页（数据流/请求零变化）。
/// 抽屉只在壳层出现（五个 tab 均可唤出），二级页不出现（由调用方位置保证）。
/// 关闭：点关闭钮 / 点遮罩 / Dock 下滑 / 系统返回（壳层 PopScope），
/// 与原弹层行为一一对应。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/theme/glass_theme.dart';
import '../../core/theme/glass_tokens.dart';
import '../../core/theme/motion.dart';
import '../../core/theme/tokens.dart';
import '../../core/ui/apple_ui.dart';
import '../../core/ui/pressable_scale.dart';
import 'web_chrome.dart';

/// 六个类型快捷项（名称/图标/emoji/图标徽章色系语义对齐）。
enum ComposerDrawerAction {
  post('发动态', '📝', Icons.edit_note_rounded, AppleIconTone.rose),
  photo('传照片', '📷', Icons.photo_camera_rounded, AppleIconTone.sky),
  mood('记心情', '🌤', Icons.wb_sunny_rounded, AppleIconTone.amber),
  diary('写日记', '📖', Icons.menu_book_rounded, AppleIconTone.purple),
  surprise('留惊喜', '🎁', Icons.card_giftcard_rounded, AppleIconTone.pink),
  ledger('记一笔', '💰', Icons.account_balance_wallet_rounded, AppleIconTone.emerald);

  const ComposerDrawerAction(this.label, this.emoji, this.icon, this.tone);
  final String label;
  final String emoji;
  final IconData icon;
  final AppleIconTone tone;
}

/// 「记录此刻」展开区内容：标题行（标题/副题/关闭钮）+ 六格 3×2 +
/// 底部分隔线。表面（玻璃/圆角/阴影）由 WebDock 的 Dock 表面统一提供，
/// 本组件不自带容器装饰。点格直接回调 [onPick]（壳层先收起再执行跳转，
/// 与原弹层「先关后跳」行为一致）。
class ComposerDrawerContent extends StatelessWidget {
  const ComposerDrawerContent({
    super.key,
    required this.onPick,
    required this.onClose,
  });

  final ValueChanged<ComposerDrawerAction> onPick;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final colors = ChromeColors.of(theme);
    final glass = GlassThemeExtension.of(context);
    final overDark = glass.adaptiveIsOverDark(context);
    final textShadows = glass.adaptiveGlassTextShadows(
      context,
      darkOverride: overDark,
    );
    final actions = ComposerDrawerAction.values;
    // 3 列 × 2 行：前 3 一行、后 3 一行。
    final rows = <List<ComposerDrawerAction>>[
      actions.sublist(0, 3),
      actions.sublist(3),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 标题 + 副题 + 右侧关闭圆钮
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '记录此刻',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: glass.adaptiveGlassForeground(
                          cs,
                          darkOverride: overDark,
                        ),
                        shadows: textShadows,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '选一种方式，把它留下来。',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: glass.adaptiveGlassForeground(
                          cs,
                          emphasis: false,
                          darkOverride: overDark,
                        ),
                        shadows: textShadows,
                      ),
                    ),
                  ],
                ),
              ),
              AppleSheetCloseButton(onPressed: onClose),
            ],
          ),
          const SizedBox(height: 14),
          // 3 列 × 2 行类型格
          for (final row in rows) ...[
            Row(
              children: [
                for (final a in row)
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: _ActionCard(action: a, onPick: onPick),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 10),
          ],
          // 与 Dock 把手行之间的分隔（展开体与 Dock 本体同属一个表面，
          // 仅以细线分区，不另起容器）。
          Divider(
            height: 1,
            thickness: 0.8,
            color: overDark
                ? Colors.white.withValues(alpha: 0.18)
                : colors.dockLine,
          ),
          const SizedBox(height: 6),
        ],
      ),
    );
  }
}

class _ActionCard extends StatelessWidget {
  const _ActionCard({required this.action, required this.onPick});

  final ComposerDrawerAction action;
  final ValueChanged<ComposerDrawerAction> onPick;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final glass = GlassThemeExtension.of(context);
    final reduced = glass.effectiveReduceTransparency(context);
    final dark = glass.adaptiveIsOverDark(context);
    return GlassTapScale(
      pressedScale: 0.95,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: Key('drawer-item-${action.name}'),
          borderRadius: BorderRadius.circular(AppRadius.medium),
          onTap: () {
            HapticFeedback.lightImpact();
            onPick(action);
          },
          child: AnimatedContainer(
            duration: Motion.fast,
            padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 6),
            decoration: BoxDecoration(
              color: reduced
                  ? (dark ? cs.surfaceContainerHigh : cs.surface)
                  : null,
              gradient: reduced
                  ? null
                  : LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      stops: const <double>[0.0, 0.5, 1.0],
                      colors: dark
                          ? <Color>[
                              Colors.white.withValues(alpha: 0.24),
                              Colors.white.withValues(alpha: 0.14),
                              Colors.white.withValues(alpha: 0.20),
                            ]
                          : <Color>[
                              Colors.white.withValues(alpha: 0.68),
                              Colors.white.withValues(alpha: 0.48),
                              Colors.white.withValues(alpha: 0.58),
                            ],
                    ),
              borderRadius: BorderRadius.circular(AppRadius.medium),
              border: Border.all(
                color: reduced
                    ? cs.outlineVariant
                    : Colors.white.withValues(alpha: dark ? 0.30 : 0.84),
                width: GlassStrokeTokens.cardRimWidth,
              ),
              boxShadow: reduced
                  ? null
                  : <BoxShadow>[
                      BoxShadow(
                        blurStyle: BlurStyle.outer,
                        color: Colors.black.withValues(alpha: dark ? 0.20 : 0.055),
                        blurRadius: 8,
                        offset: const Offset(0, 2),
                      ),
                    ],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                AppleIconBadge(icon: action.icon, tone: action.tone, size: 38),
                const SizedBox(height: 8),
                Text(
                  action.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: glass.adaptiveGlassForeground(cs, darkOverride: dark),
                    fontWeight: FontWeight.w600,
                    shadows: glass.adaptiveGlassTextShadows(
                      context,
                      darkOverride: dark,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
