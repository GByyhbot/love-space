/// 统一空态（「UI/布局优化」章段 C 2.3.0/VC230）。
/// 对齐 2.1 三段式基线：图标 size 44 + colorScheme.outline、titleMedium 主句、
/// bodySmall + colorScheme.outline 副句；页内空态统一纵向留白 48
/// （收编 quest 32 / ledger 24 两种散值，G8 留白归档）。
/// 文案由调用方各自传入，本组件不改任何页面文案。
library;

import 'package:flutter/material.dart';
import '../../core/theme/tokens.dart';
import '../../core/theme/typography.dart';

class AppEmptyView extends StatelessWidget {
  const AppEmptyView({
    super.key,
    required this.icon,
    required this.title,
    required this.hint,
    this.padding = const EdgeInsets.symmetric(vertical: 48),
  });

  final IconData icon;
  final String title;
  final String hint;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final contrast = MediaQuery.highContrastOf(context);
    final content = Padding(
      padding: padding,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: Spacing.lg),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            ExcludeSemantics(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: cs.primaryContainer.withValues(alpha: contrast ? 1 : 0.42),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(Spacing.md),
                  child: Icon(icon, size: 44, color: contrast ? cs.onPrimaryContainer : cs.primary),
                ),
              ),
            ),
            const SizedBox(height: Spacing.md),
            Semantics(
              header: true,
              child: Text(title, textAlign: TextAlign.center,
                  style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
            ),
            if (hint.trim().isNotEmpty) ...[
              const SizedBox(height: Spacing.gap),
              Text(hint, textAlign: TextAlign.center,
                  style: AppType.caption(theme, color: contrast ? cs.onSurface : cs.onSurfaceVariant)),
            ],
          ]),
        ),
      ),
    );
    // 已有纵向列表负责滚动时，不创建嵌套的滚动区域。
    final inList = Scrollable.maybeOf(context, axis: Axis.vertical) != null;
    return Center(
      heightFactor: 1,
      child: inList
          ? content
          : SingleChildScrollView(primary: false, child: content),
    );
  }
}
