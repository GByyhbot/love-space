/// 首页纪念日历和四个手账页签共用的标题布局。
library;

import 'package:flutter/material.dart';

/// 以 24 为基准，根据插画占用和可用宽度调整。
const double pageHeadingTitleSize = 24;

/// 大标题与副标题间距（五页同一数值）。
const double pageHeadingInnerGap = 6;

/// 标题行距顶栏间距（时光页原 12 收紧约 1/3 → 8，五页同一数值）。
const double pageHeadingTopGap = 8;

/// 共享大标题样式（五页引用同一处，禁止各页手写）。
TextStyle pageTitleStyle(ThemeData theme) => theme.textTheme.headlineSmall!
    .copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.3);

/// 共享副标题样式（同一字号、同一颜色）。
TextStyle pageSubtitleStyle(ThemeData theme) => theme.textTheme.bodySmall!
    .copyWith(color: theme.colorScheme.onSurfaceVariant, fontSize: 13);

/// 四幅插画共用一张本地图，切页复用同一解码结果。
enum JournalChapter {
  timeline(Alignment.topLeft),
  album(Alignment.topRight),
  together(Alignment.bottomLeft),
  personal(Alignment.bottomRight);

  const JournalChapter(this.corner);
  final Alignment corner;
}

class PageHeading extends StatelessWidget {
  const PageHeading({
    super.key,
    required this.title,
    required this.subtitle,
    this.chapter,
    this.trailing,
    this.embedded = false,
  });

  final String title;
  final String subtitle;
  final JournalChapter? chapter;
  final Widget? trailing;
  final bool embedded;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final section = chapter;
    final now = DateTime.now();
    final compact =
        MediaQuery.sizeOf(context).width < 365 ||
        MediaQuery.textScalerOf(context).scale(14) > 17;
    final side = compact ? 64.0 : 86.0;
    return Padding(
      padding: embedded
          ? const EdgeInsets.only(top: pageHeadingTopGap)
          : const EdgeInsets.fromLTRB(16, pageHeadingTopGap, 16, 0),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Semantics(
                  header: true,
                  child: Text(
                    title,
                    style: pageTitleStyle(theme).copyWith(
                      fontSize: section == null
                          ? pageHeadingTitleSize + 3
                          : (compact
                                ? pageHeadingTitleSize - 5
                                : pageHeadingTitleSize - 2),
                      height: 1.24,
                    ),
                  ),
                ),
                if (subtitle.trim().isNotEmpty) ...[
                  const SizedBox(height: pageHeadingInnerGap),
                  Text(subtitle, style: pageSubtitleStyle(theme)),
                ],
              ],
            ),
          ),
          const SizedBox(width: 10),
          if (section == null && trailing == null)
            ExcludeSemantics(
              child: Container(
                padding: const EdgeInsets.only(left: 14, right: 4),
                decoration: BoxDecoration(
                  border: Border(left: BorderSide(color: cs.outlineVariant)),
                ),
                child: Column(
                  children: [
                    Text(
                      '${now.month} 月',
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: cs.primary,
                      ),
                    ),
                    Text(
                      now.day.toString().padLeft(2, '0'),
                      style: theme.textTheme.headlineSmall?.copyWith(
                        height: 1.12,
                        fontWeight: FontWeight.w700,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ),
            )
          else if (section != null)
            Stack(
              clipBehavior: Clip.none,
              children: [
                Padding(
                  padding: EdgeInsets.only(
                    right: trailing == null ? 0 : 12,
                    bottom: trailing == null ? 0 : 6,
                  ),
                  child: Transform.rotate(
                    angle: section == JournalChapter.album ? -.055 : .045,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: cs.surface,
                        borderRadius: BorderRadius.circular(12),
                        boxShadow: [
                          BoxShadow(
                            color: cs.shadow.withValues(alpha: .13),
                            blurRadius: 7,
                            offset: const Offset(0, 3),
                          ),
                        ],
                      ),
                      child: Padding(
                        padding: const EdgeInsets.all(4),
                        child: SizedBox.square(
                          dimension: side,
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(9),
                            child: FractionallySizedBox(
                              widthFactor: 2.02,
                              heightFactor: 2.02,
                              alignment: section.corner,
                              child: Image.asset(
                                'assets/journal/chapters.png',
                                cacheWidth: 640,
                                excludeFromSemantics: true,
                                fit: BoxFit.cover,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                if (trailing != null)
                  Positioned(right: 0, bottom: 0, child: trailing!),
              ],
            )
          else
            trailing!,
        ],
      ),
    );
  }
}
