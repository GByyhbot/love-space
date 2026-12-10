import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/theme/glass_theme.dart' show MotionPolicyX;
import '../../core/theme/glass_tokens.dart' show GlassRole;
import '../../core/ui/liquid_glass.dart';

Future<String?> showMessageActionMenu(
  BuildContext context, {
  required Rect anchor,
  required Color background,
  required List<({String value, IconData icon, String label, Color color})>
  items,
}) {
  final motion = context.motionOn;
  return showGeneralDialog<String>(
    context: context,
    useRootNavigator: false,
    requestFocus: false,
    barrierDismissible: true,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: Colors.transparent,
    transitionDuration: motion
        ? const Duration(milliseconds: 180)
        : Duration.zero,
    pageBuilder: (context, _, _) {
      final media = MediaQuery.of(context);
      final width = math.min(media.size.width - 16, items.length * 66.0);
      final left = (anchor.center.dx - width / 2).clamp(
        8.0,
        media.size.width - width - 8,
      );
      final minTop = media.padding.top + 8;
      final maxTop = math.max(
        minTop,
        media.size.height -
            math.max(media.viewInsets.bottom, media.padding.bottom) -
            64,
      );
      final above = anchor.top - 64;
      final top = (above >= minTop ? above : anchor.bottom + 8).clamp(
        minTop,
        maxTop,
      );
      return Stack(
        children: [
          Positioned(
            top: top,
            left: left,
            width: width,
            child: TextFieldTapRegion(
              child: LiquidGlassSurface(
                role: GlassRole.floatingGroup,
                borderRadius: BorderRadius.circular(16),
                accentTint: background,
                child: Material(
                  type: MaterialType.transparency,
                  child: Row(
                    children: [
                      for (final item in items)
                        Expanded(
                          child: InkWell(
                            key: ValueKey('message-action-${item.value}'),
                            canRequestFocus: false,
                            onTap: () => Navigator.pop(context, item.value),
                            child: SizedBox(
                              height: 56,
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Icon(item.icon, color: item.color, size: 20),
                                  const SizedBox(height: 4),
                                  Text(
                                    item.label,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: item.color,
                                      fontSize: 12,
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
              ),
            ),
          ),
        ],
      );
    },
    transitionBuilder: (_, animation, _, child) => FadeTransition(
      opacity: animation.drive(CurveTween(curve: Curves.easeOutCubic)),
      child: SlideTransition(
        position: animation.drive(
          Tween(
            begin: const Offset(0, 0.008),
            end: Offset.zero,
          ).chain(CurveTween(curve: Curves.easeOutCubic)),
        ),
        child: child,
      ),
    ),
  );
}
