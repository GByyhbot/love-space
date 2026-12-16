import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/theme/glass_theme.dart'
    show GlassThemeExtension, MotionPolicyX;
import '../../core/theme/glass_tokens.dart' show GlassRole;
import '../../core/theme/liquid_glass_shader.dart' show LiquidGlassOptics;
import '../../core/ui/liquid_glass.dart';
import '../../core/ui/pressable_scale.dart';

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
        ? const Duration(milliseconds: 220)
        : Duration.zero,
    pageBuilder: (context, anim, _) {
      final media = MediaQuery.of(context);
      final width = math.min(media.size.width - 16, items.length * 68.0);
      final left = (anchor.center.dx - width / 2).clamp(
        8.0,
        media.size.width - width - 8,
      );
      final minTop = media.padding.top + 8;
      final maxTop = math.max(
        minTop,
        media.size.height -
            math.max(media.viewInsets.bottom, media.padding.bottom) -
            66,
      );
      final above = anchor.top - 66;
      final top = (above >= minTop ? above : anchor.bottom + 8).clamp(
        minTop,
        maxTop,
      );
      final inheritedGlass = GlassThemeExtension.of(context);
      final menuIsDark = background.computeLuminance() < 0.45;
      final menuGlass = menuIsDark != inheritedGlass.isDark
          ? GlassThemeExtension.fromBrightness(
              menuIsDark ? Brightness.dark : Brightness.light,
              reduceTransparency: inheritedGlass.reduceTransparency,
              reduceMotion: inheritedGlass.reduceMotion,
              autoContrast: inheritedGlass.autoContrast,
            )
          : inheritedGlass;
      final textShadows = menuGlass.adaptiveGlassTextShadows(
        context,
        darkOverride: menuIsDark,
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
                borderRadius: BorderRadius.circular(18),
                accentTint: background,
                opticsOverride: LiquidGlassOptics.menu,
                glassOverride: menuGlass,
                child: Material(
                  type: MaterialType.transparency,
                  child: FadeTransition(
                    opacity: !motion
                        ? const AlwaysStoppedAnimation<double>(1.0)
                        : anim.drive(
                            CurveTween(
                              curve: const Interval(
                                0.12,
                                1.0,
                                curve: Curves.easeOut,
                              ),
                            ),
                          ),
                    child: Row(
                    children: [
                      for (final item in items)
                        Expanded(
                          child: GlassTapScale(
                            pressedScale: 0.90,
                            child: InkWell(
                              key: ValueKey('message-action-${item.value}'),
                              borderRadius: BorderRadius.circular(14),
                              canRequestFocus: false,
                              onTap: () {
                                HapticFeedback.selectionClick();
                                Navigator.pop(context, item.value);
                              },
                              child: SizedBox(
                                height: 58,
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Icon(
                                      item.icon,
                                      color: item.color,
                                      size: 20,
                                      shadows: textShadows,
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      item.label,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: item.color,
                                        fontSize: 12,
                                        fontWeight: FontWeight.w500,
                                        shadows: textShadows,
                                      ),
                                    ),
                                  ],
                                ),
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
          ),
        ],
      );
    },
    transitionBuilder: (_, animation, _, child) => !motion
        ? child
        : ScaleTransition(
            scale: animation.drive(
              Tween<double>(begin: 0.90, end: 1.0).chain(
                CurveTween(curve: Curves.easeOutCubic),
              ),
            ),
            child: child,
          ),
  );
}
