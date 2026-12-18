/// Liquid Glass（极清透液态透明玻璃）主题扩展（v3.1 晶透版）：
/// 提供按用途角色（GlassRole）与五档阶梯（GlassTier）的晶透底色、定向水滴折射亮边、
/// 极轻镜面高光、悬浮阴影与父级取样作用域（避免嵌套重复背景滤镜）。
library;

import 'dart:ui' as ui show ImageFilter;
import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';

import 'glass_luminance.dart';
import 'glass_tokens.dart';
import 'liquid_glass_shader.dart';

/// 统一动效门控入口：App 动效开关（space.motion，经主题 [GlassThemeExtension.reduceMotion]
/// 注入）或系统「移除动画」任一开启即视为关闭。组件一律经此判断，不再各自读
/// `spaceAppearanceProvider.motion`（后者看不到系统开关）。
extension MotionPolicyX on BuildContext {
  bool get motionOn =>
      !GlassThemeExtension.of(this).effectiveReduceMotion(this);
}

/// 标记当前子树是否已位于实时背景滤镜玻璃壳层内。
/// 父级已取样时，子级玻璃控件自动退化为无模糊透明底，避免双重取样叠灰与掉帧。
class GlassBackdropScope extends InheritedWidget {
  const GlassBackdropScope({
    super.key,
    required this.sampled,
    required super.child,
  });

  final bool sampled;

  static bool isSampledOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<GlassBackdropScope>()?.sampled ??
      false;

  @override
  bool updateShouldNotify(GlassBackdropScope oldWidget) =>
      sampled != oldWidget.sampled;
}

/// 标记当前弹窗/抽屉嵌套层级（0=主页面，1=一级弹窗/抽屉，2+=二级及以上嵌套弹窗）。
/// 用于让二级弹窗在一级抽屉/弹窗之上呈现更清晰的悬浮纵深、高光描边与可读对比度。
class GlassModalDepthScope extends InheritedWidget {
  const GlassModalDepthScope({
    super.key,
    required this.depth,
    required super.child,
  });

  final int depth;

  static int depthOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<GlassModalDepthScope>()?.depth ??
      0;

  @override
  bool updateShouldNotify(GlassModalDepthScope oldWidget) =>
      depth != oldWidget.depth;
}

@immutable
class GlassThemeExtension extends ThemeExtension<GlassThemeExtension> {
  const GlassThemeExtension({
    required this.brightness,
    this.reduceTransparency = false,
    this.reduceMotion = false,
    this.autoContrast = true,
    this.toastFallbackAlpha = GlassStrokeTokens.toastFallbackAlpha,
  });

  factory GlassThemeExtension.fromBrightness(
    Brightness brightness, {
    bool reduceTransparency = false,
    bool reduceMotion = false,
    bool autoContrast = true,
  }) =>
      GlassThemeExtension(
        brightness: brightness,
        reduceTransparency: reduceTransparency,
        reduceMotion: reduceMotion,
        autoContrast: autoContrast,
      );

  final Brightness brightness;
  final bool reduceTransparency;
  final bool reduceMotion;
  final bool autoContrast;
  final double toastFallbackAlpha;

  bool get isDark => brightness == Brightness.dark;

  /// 读取主题内的玻璃扩展；独立单测未注入时自动按当前亮度回落默认值。
  static GlassThemeExtension of(BuildContext context) {
    final theme = Theme.of(context);
    return theme.extension<GlassThemeExtension>() ??
        GlassThemeExtension.fromBrightness(theme.brightness);
  }

  /// 是否启用透明降级（应用内开关或系统高对比度）。
  bool effectiveReduceTransparency(BuildContext context) =>
      reduceTransparency || (MediaQuery.maybeHighContrastOf(context) ?? false);

  /// 是否启用动效减弱（应用内开关或系统 Reduce Motion）。
  bool effectiveReduceMotion(BuildContext context) =>
      reduceMotion || MediaQuery.disableAnimationsOf(context);

  /// 解析当前玻璃前景文字应遵循的背景极性（true = 玻璃下为暗背景，应显示亮白文字；
  /// false = 玻璃下为亮背景，应显示深墨文字）。
  bool adaptiveIsOverDark(
    BuildContext context, {
    bool forceDark = false,
  }) {
    if (forceDark) return true;
    if (!autoContrast || effectiveReduceTransparency(context)) {
      return isDark;
    }
    return GlassAdaptiveContentScope.isOverDarkOf(context) ?? isDark;
  }

  /// 液态玻璃前景文字/图标的轻量对比微光晕（保持清晰边缘，不做重雾涂抹）。
  List<Shadow> adaptiveGlassTextShadows(
    BuildContext context, {
    bool? darkOverride,
  }) {
    if (!autoContrast || effectiveReduceTransparency(context)) {
      return const <Shadow>[];
    }
    final dark = darkOverride ?? adaptiveIsOverDark(context);
    return <Shadow>[
      Shadow(
        color: dark
            ? Colors.black.withValues(alpha: 0.42)
            : Colors.white.withValues(alpha: 0.68),
        blurRadius: 4,
      ),
    ];
  }

  /// 液态玻璃表面上的背景自适应前景色（主/次文字与图标）：
  /// 玻璃下方为暗照片时自动切亮白，亮背景时自动切深墨（跨明暗主题均保持高对比）。
  Color adaptiveGlassForeground(
    ColorScheme cs, {
    bool emphasis = true,
    bool? darkOverride,
  }) {
    final overDark = darkOverride ?? isDark;
    if (overDark) {
      return Colors.white.withValues(alpha: emphasis ? 0.96 : 0.86);
    }
    if (isDark) {
      // 深色主题下遇到纯白/高光背景时强制回落深墨，避免 cs.onSurface 仍是白色导致看不见。
      return const Color(0xFF14161B).withValues(alpha: emphasis ? 0.94 : 0.78);
    }
    return emphasis
        ? cs.onSurface
        : Color.lerp(cs.onSurfaceVariant, cs.onSurface, 0.55)!;
  }

  /// 液态玻璃表面上的自适应强调色（选中 Tab / 勾选图标）：暗底提亮、亮底压深。
  Color adaptiveGlassAccent(
    ColorScheme cs, {
    bool? darkOverride,
  }) {
    final overDark = darkOverride ?? isDark;
    final luma = cs.primary.computeLuminance();
    if (overDark) {
      return luma < 0.38
          ? Color.lerp(cs.primary, Colors.white, 0.62)!
          : cs.primary;
    }
    return luma > 0.36
        ? Color.lerp(cs.primary, const Color(0xFF14161B), 0.35)!
        : cs.primary;
  }

  /// 菜单 / 弹窗 / 抽屉共用的「液态水晶玻璃」表面渐变（与 [LiquidGlassPopupMenuButton] 完全同口径）：
  /// 浅色 0.62→0.50→0.58 晶透白光，深色 0.66→0.56→0.64 烟熏晶面，兼顾厚边折射通透与高可读性；
  /// 弹窗与底抽屉可通过 [alphaBoost] 微提 0.12–0.16，压住底层密集图文干扰。
  LinearGradient menuGlassSurfaceGradient(
    ColorScheme cs, {
    bool? darkOverride,
    double alphaBoost = 0.0,
  }) {
    final dark = darkOverride ?? isDark;
    final live = LiquidGlassShader.isReady;
    double a(double base) => (base + alphaBoost).clamp(0.0, 0.94);
    return LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      stops: const <double>[0.0, 0.5, 1.0],
      colors: dark
          ? <Color>[
              cs.surfaceContainerHigh.withValues(alpha: a(live ? 0.66 : 0.80)),
              cs.surfaceContainerLow.withValues(alpha: a(live ? 0.56 : 0.74)),
              cs.surfaceContainerHigh.withValues(alpha: a(live ? 0.64 : 0.78)),
            ]
          : <Color>[
              Colors.white.withValues(alpha: a(live ? 0.62 : 0.76)),
              Colors.white.withValues(alpha: a(live ? 0.50 : 0.68)),
              Colors.white.withValues(alpha: a(live ? 0.58 : 0.72)),
            ],
    );
  }

  /// 菜单 / 弹窗 / 抽屉共用的外扩清透阴影（`BlurStyle.outer`，绝不往透明玻璃内侧透灰）。
  List<BoxShadow> menuGlassShadows({
    bool? darkOverride,
    bool reduced = false,
    bool elevated = false,
  }) {
    final dark = darkOverride ?? isDark;
    if (reduced) {
      return <BoxShadow>[
        BoxShadow(
          color: Colors.black.withValues(alpha: dark ? 0.42 : 0.14),
          blurRadius: 18,
          offset: const Offset(0, 8),
        ),
      ];
    }
    return <BoxShadow>[
      BoxShadow(
        blurStyle: BlurStyle.outer,
        color: Colors.black.withValues(alpha: dark ? 0.34 : 0.08),
        blurRadius: 6,
        offset: const Offset(0, 2),
      ),
      BoxShadow(
        blurStyle: BlurStyle.outer,
        color: Colors.black.withValues(
          alpha: dark ? (elevated ? 0.50 : 0.46) : (elevated ? 0.18 : 0.14),
        ),
        blurRadius: elevated ? 30 : 24,
        spreadRadius: -3,
        offset: Offset(0, elevated ? 12 : 10),
      ),
    ];
  }

  /// 按用途角色解析填充底色（自动遵守降透明、高对比与滚动插值）。
  Color roleFillColor(
    BuildContext context,
    ColorScheme cs,
    GlassRole role, {
    double scrollProgress = 0.0,
    Color? accentTint,
  }) {
    final spec = GlassRoleSpec.of(role);
    final reduced = effectiveReduceTransparency(context);
    if (role == GlassRole.protected || reduced) {
      if (accentTint != null && role != GlassRole.protected) {
        return accentTint.withValues(alpha: 0.96);
      }
      final base = isDark ? cs.surfaceContainerHigh : cs.surface;
      return base.withValues(alpha: spec.fallbackAlpha);
    }

    if (accentTint != null) {
      final baseFill = Color.alphaBlend(
        accentTint.withValues(alpha: isDark ? 0.34 : 0.42),
        (isDark ? cs.surfaceContainerHigh : Colors.white)
            .withValues(alpha: isDark ? 0.16 : 0.14),
      );
      return baseFill.withValues(alpha: isDark ? 0.42 : 0.48);
    }

    final t = scrollProgress.clamp(0.0, 1.0);
    var alpha = isDark
        ? lerpDouble(spec.darkAlpha, spec.scrolledDarkAlpha, t)!
        : lerpDouble(spec.lightAlpha, spec.scrolledLightAlpha, t)!;
    // 仅在顶部/底部导航栏（dock / chromeTop）启用真液态超低遮盖（第20期真玻璃原则：中心不加白发雾，靠边折射显厚度）。
    final isNavGlass = role == GlassRole.dock || role == GlassRole.chromeTop;
    if (LiquidGlassShader.isReady && isNavGlass) {
      alpha = switch (role) {
        GlassRole.dock => alpha * (isDark ? 0.42 : 0.22),
        GlassRole.chromeTop => alpha * (isDark ? 0.44 : 0.24),
        _ => alpha,
      };
    }
    final neutral = isDark ? cs.surfaceContainerHigh : Colors.white;
    final tint = isDark ? cs.primaryContainer : cs.primary;
    final tinted = spec.tintStrength > 0
        ? Color.alphaBlend(tint.withValues(alpha: spec.tintStrength), neutral)
        : neutral;
    return tinted.withValues(alpha: alpha);
  }

  /// 按用途角色解析斜向水晶折光表面渐变（浅色下呈现左上高光 → 中段极清透 → 右下柔反光，告别死白卡片）。
  LinearGradient? roleSurfaceGradient(
    BuildContext context,
    ColorScheme cs,
    GlassRole role, {
    double scrollProgress = 0.0,
  }) {
    if (role == GlassRole.protected || effectiveReduceTransparency(context)) {
      return null;
    }
    final t = scrollProgress.clamp(0.0, 1.0);
    // Keep text legible across the entire panel, including over bright photos.
    LinearGradient readableSurface() {
      final spec = GlassRoleSpec.of(role);
      var opacity = lerpDouble(
        isDark ? spec.darkAlpha : spec.lightAlpha,
        isDark ? spec.scrolledDarkAlpha : spec.scrolledLightAlpha,
        t,
      )!;
      if (LiquidGlassShader.isReady && role == GlassRole.chromeTop) {
        opacity *= isDark ? 0.42 : 0.24;
      } else if (LiquidGlassShader.isReady && role == GlassRole.sheet) {
        // 真液态着色器就绪时适度降低白雾遮盖，让弹窗/抽屉透出真实折射纹理；
        // 单测环境 isReady=false 保持原像素零变化（守卫 golden 0.00% diff）。
        opacity *= isDark ? 0.82 : 0.74;
      }
      final base = isDark ? cs.surfaceContainerLow : Colors.white;
      final tint = Color.alphaBlend(cs.primary.withValues(alpha: spec.tintStrength), base);
      final navShader = LiquidGlassShader.isReady && role == GlassRole.chromeTop;
      return LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        stops: const [0.0, 0.52, 1.0],
        colors: [
          base.withValues(alpha: (opacity + (navShader ? 0.05 : 0.10)).clamp(0.0, 1.0)),
          tint.withValues(alpha: opacity),
          base.withValues(alpha: (opacity + (navShader ? 0.02 : 0.04)).clamp(0.0, 1.0)),
        ],
      );
    }
    // 照片亮度与主题相反时，仅加深内容衬底，不在滚动列表叠加实时滤镜。
    if ((role == GlassRole.content || role == GlassRole.field) &&
        autoContrast && adaptiveIsOverDark(context) != isDark) {
      final base = isDark ? cs.surfaceContainerHigh : cs.surface;
      final tinted = Color.alphaBlend(cs.primary.withValues(alpha: 0.045), base);
      return LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [
          base.withValues(alpha: 0.94),
          tinted.withValues(alpha: 0.88),
          base.withValues(alpha: 0.91),
        ],
      );
    }
    if (isDark) {
      final base = cs.surfaceContainerHigh;
      return switch (role) {
        GlassRole.chromeTop || GlassRole.sheet => readableSurface(),
        GlassRole.dock || GlassRole.floatingGroup =>
          LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            stops: const <double>[0.0, 0.5, 1.0],
            colors: <Color>[
              Colors.white.withValues(alpha: 0.12 + 0.04 * t),
              base.withValues(alpha: 0.22 + 0.08 * t),
              Colors.white.withValues(alpha: 0.08 + 0.03 * t),
            ],
          ),
        GlassRole.content || GlassRole.field => LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            stops: const <double>[0.0, 0.48, 1.0],
            colors: <Color>[
              Color.alphaBlend(Colors.white.withValues(alpha: 0.06), base)
                  .withValues(alpha: 0.64),
              base.withValues(alpha: 0.54),
              base.withValues(alpha: 0.60),
            ],
          ),
        GlassRole.protected => null,
      };
    }

    // 浅色模式：围绕角色目标不透明度构建极清透斜向折光（壳层均值≈0.06，内容卡均值≈0.18）
    final spec = GlassRoleSpec.of(role);
    final targetAlpha = lerpDouble(spec.lightAlpha, spec.scrolledLightAlpha, t)!;
    return switch (role) {
      GlassRole.chromeTop || GlassRole.sheet => readableSurface(),
      GlassRole.dock || GlassRole.floatingGroup =>
        LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          stops: const <double>[0.0, 0.48, 1.0],
          colors: <Color>[
            Colors.white.withValues(alpha: (targetAlpha * 1.65).clamp(0.06, 0.32)),
            Colors.white.withValues(alpha: (targetAlpha * 0.55).clamp(0.02, 0.18)),
            Colors.white.withValues(alpha: (targetAlpha * 1.15).clamp(0.05, 0.24)),
          ],
        ),
      GlassRole.content || GlassRole.field => LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          stops: const <double>[0.0, 0.46, 1.0],
          colors: <Color>[
            Colors.white.withValues(alpha: (targetAlpha * 1.45).clamp(0.14, 0.42)),
            Colors.white.withValues(alpha: (targetAlpha * 0.65).clamp(0.08, 0.28)),
            Colors.white.withValues(alpha: (targetAlpha * 1.05).clamp(0.12, 0.34)),
          ],
        ),
      GlassRole.protected => null,
    };
  }

  /// 当前上下文是否允许对该角色挂载实时背景滤镜。
  bool shouldUseBackdrop(BuildContext context, GlassRole role) {
    final spec = GlassRoleSpec.of(role);
    if (!spec.usesBackdrop) return false;
    if (effectiveReduceTransparency(context)) return false;
    if (GlassBackdropScope.isSampledOf(context)) return false;
    return true;
  }

  /// 按用途角色构建带着色器资源句柄的滤镜（供 [LiquidGlassBackdrop] 缓存与释放）。
  LiquidGlassShaderHandle? roleImageFilterHandle(
    BuildContext context,
    GlassRole role, {
    double? sigmaOverride,
    double radius = 24.0,
    Rect? widgetRect,
    LiquidGlassLensState? lens,
    LiquidGlassOptics? opticsOverride,
  }) {
    if (!shouldUseBackdrop(context, role)) return null;
    final spec = GlassRoleSpec.of(role);
    final sigma = sigmaOverride ?? spec.sigma;
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 3.0;
    final optics = opticsOverride ?? LiquidGlassOptics.forRole(role);
    final handle = LiquidGlassShader.buildFilterHandle(
      sigma: sigma,
      saturation: spec.saturation,
      radius: radius,
      devicePixelRatio: dpr,
      isDark: isDark,
      optics: optics,
      widgetRect: widgetRect,
      lens: lens,
      reduceTransparency: false,
    );
    if (handle == null) return null;
    final shaderActive = handle.shader != null;
    final isNavRole = role == GlassRole.chromeTop || role == GlassRole.dock;
    if (!autoContrast || !isNavRole || shaderActive) {
      return handle;
    }
    // 非着色器回退路径：限制导航栏背后照片的极暗或极亮通道，中灰保持原样。
    return LiquidGlassShaderHandle(
      filter: ui.ImageFilter.compose(
        outer: isDark
            ? const ColorFilter.mode(Color(0xff808080), BlendMode.darken)
            : const ColorFilter.mode(Color(0xff626262), BlendMode.lighten),
        inner: handle.filter,
      ),
    );
  }

  /// 按用途角色解析实时背景滤镜（降透明 / 受保护 / 父级已取样时返回 null）。
  ///
  /// 导航栏（[GlassRole.dock] / [GlassRole.chromeTop]）传入 [widgetRect] 后自动激活
  /// 真液态折射着色器；未传 [widgetRect] 或非导航角色回落标准毛玻璃滤镜。
  ui.ImageFilter? roleImageFilter(
    BuildContext context,
    GlassRole role, {
    double? sigmaOverride,
    double radius = 24.0,
    Rect? widgetRect,
    LiquidGlassLensState? lens,
    LiquidGlassOptics? opticsOverride,
  }) =>
      roleImageFilterHandle(
        context,
        role,
        sigmaOverride: sigmaOverride,
        radius: radius,
        widgetRect: widgetRect,
        lens: lens,
        opticsOverride: opticsOverride,
      )?.filter;

  /// 按用途角色解析定向水滴折射亮边（左上高光 → 中段清透 → 右下柔反光）。
  LinearGradient roleRimGradient(
    ColorScheme cs,
    GlassRole role,
  ) {
    final spec = GlassRoleSpec.of(role);
    final peak = isDark ? spec.rimDarkAlpha : spec.rimLightAlpha;
    if (peak <= 0) {
      return const LinearGradient(
        colors: <Color>[Colors.transparent, Colors.transparent],
      );
    }
    final midAlpha = (peak * 0.26).clamp(0.06, 0.24);
    final bottomAlpha = (peak * (isDark ? 0.64 : 0.72)).clamp(0.12, 0.56);
    final bottomColor = isDark
        ? Color.alphaBlend(
            cs.primary.withValues(alpha: 0.24),
            Colors.white,
          ).withValues(alpha: bottomAlpha)
        : Colors.white.withValues(alpha: bottomAlpha);
    return LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      stops: const <double>[0.0, 0.32, 0.62, 1.0],
      colors: <Color>[
        Colors.white.withValues(alpha: peak),
        Colors.white.withValues(alpha: midAlpha),
        Colors.white.withValues(alpha: midAlpha * 0.85),
        bottomColor,
      ],
    );
  }

  /// 按用途角色解析清透玻璃阴影（轻盈托底，不脏不重）。
  List<BoxShadow> roleShadows(GlassRole role, {Color? glowColor}) {
    final shadows = switch (role) {
      GlassRole.dock || GlassRole.floatingGroup => <BoxShadow>[
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.34 : 0.08),
            blurRadius: 5,
            offset: const Offset(0, 1.5),
          ),
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.42 : 0.13),
            blurRadius: 22,
            spreadRadius: -3,
            offset: const Offset(0, 8),
          ),
        ],
      GlassRole.content || GlassRole.field => <BoxShadow>[
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.22 : 0.045),
            blurRadius: 4,
            offset: const Offset(0, 1),
          ),
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.28 : 0.075),
            blurRadius: 16,
            spreadRadius: -2,
            offset: const Offset(0, 5),
          ),
        ],
      GlassRole.sheet => <BoxShadow>[
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.42 : 0.12),
            blurRadius: 26,
            spreadRadius: -4,
            offset: const Offset(0, -4),
          ),
        ],
      GlassRole.chromeTop || GlassRole.protected => const <BoxShadow>[],
    };
    if (glowColor == null) return shadows;
    return <BoxShadow>[
      ...shadows,
      BoxShadow(
        color: glowColor.withValues(alpha: isDark ? 0.24 : 0.18),
        blurRadius: 16,
        spreadRadius: -3,
        offset: const Offset(0, 6),
      ),
    ];
  }

  /// Liquid 口径极清透底色（含轻微主题色调，支持 [accentTint] 染色玻璃）。
  Color liquidTintColor(
    ColorScheme cs,
    GlassTier tier, {
    Color? accentTint,
  }) {
    final spec = GlassTierSpec.of(tier);
    if (accentTint != null) {
      final baseFill = Color.alphaBlend(
        accentTint.withValues(alpha: isDark ? 0.36 : 0.44),
        (isDark ? cs.surfaceContainerHigh : Colors.white)
            .withValues(alpha: isDark ? 0.16 : 0.14),
      );
      return baseFill.withValues(alpha: isDark ? 0.44 : 0.50);
    }
    final neutral = isDark ? cs.surfaceContainerHigh : Colors.white;
    final tintedNeutral = Color.alphaBlend(
      cs.primary.withValues(alpha: isDark ? 0.03 : 0.015),
      neutral,
    );
    return tintedNeutral.withValues(
      alpha: isDark ? spec.darkFillAlpha : spec.lightFillAlpha,
    );
  }

  /// 兼容旧接口：转发到 [liquidTintColor]。
  Color tintColor(ColorScheme cs, GlassTier tier) =>
      liquidTintColor(cs, tier);

  /// Material 口径静态清透分档底色（Thin 0.26 < Regular 0.34 < Thick 0.88）。
  Color materialFillColor(ColorScheme cs, GlassTier tier) {
    final spec = GlassTierSpec.of(tier);
    final base = isDark ? cs.surfaceContainerHigh : Colors.white;
    final tint = isDark ? cs.primaryContainer : cs.primary;
    final tinted = Color.alphaBlend(
      tint.withValues(alpha: spec.materialTintStrength),
      base,
    );
    return tinted.withValues(
      alpha: isDark ? spec.materialDarkAlpha : spec.materialLightAlpha,
    );
  }

  /// 高不透明度降级底色（开启透明降级或高对比度时关闭透底与模糊）。
  Color fallbackColor(
    ColorScheme cs,
    GlassTier tier, {
    Color? accentTint,
  }) {
    final spec = GlassTierSpec.of(tier);
    if (accentTint != null) {
      return accentTint.withValues(alpha: 0.96);
    }
    final base = isDark ? cs.surfaceContainerHigh : cs.surface;
    return base.withValues(alpha: spec.fallbackAlpha);
  }

  /// 极轻左上斜向液态晶面高光（避免大面积泛白发雾，仅在左上角形成细腻玻璃反光）。
  LinearGradient topSpecularSheen(
    GlassTier tier, {
    bool isLiquid = true,
  }) {
    final spec = GlassTierSpec.of(tier);
    final peak = isDark ? spec.specularTopDarkAlpha : spec.specularTopLightAlpha;
    final alpha = isLiquid
        ? (peak * 0.34).clamp(0.06, 0.22)
        : (peak * 0.26).clamp(0.04, 0.16);
    return LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      stops: const <double>[0.0, 0.24, 0.62, 1.0],
      colors: <Color>[
        Colors.white.withValues(alpha: alpha),
        Colors.white.withValues(alpha: alpha * 0.22),
        Colors.white.withValues(alpha: 0.0),
        Colors.white.withValues(alpha: alpha * 0.36),
      ],
    );
  }

  /// 定向水滴 3D 折射亮线渐变（左上高光 0.48 → 中段清透 → 右下柔反光）。
  LinearGradient rimRefractionGradient(
    ColorScheme cs,
    GlassTier tier, {
    bool isLiquid = true,
  }) {
    final spec = GlassTierSpec.of(tier);
    final peak = isDark
        ? spec.refractionRimDarkAlpha
        : spec.refractionRimLightAlpha;
    final topAlpha = isLiquid
        ? peak.clamp(0.24, 0.84)
        : (peak * 0.94).clamp(0.20, 0.78);
    final midAlpha = (topAlpha * 0.26).clamp(0.10, 0.26);
    final bottomAlpha = (topAlpha * (isDark ? 0.62 : 0.70)).clamp(0.14, 0.60);
    final bottomTint = isDark
        ? Color.alphaBlend(
            cs.primary.withValues(alpha: 0.24),
            Colors.white,
          ).withValues(alpha: bottomAlpha)
        : Colors.white.withValues(alpha: bottomAlpha);
    return LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      stops: const <double>[0.0, 0.32, 0.62, 1.0],
      colors: <Color>[
        Colors.white.withValues(alpha: topAlpha),
        Colors.white.withValues(alpha: midAlpha),
        Colors.white.withValues(alpha: midAlpha * 0.85),
        bottomTint,
      ],
    );
  }

  /// 自适应精细描边色（向后兼容静态 Border.all 调用点）。
  Color borderColor(ColorScheme cs) {
    if (isDark) {
      return Colors.white.withValues(alpha: GlassStrokeTokens.darkBorderAlpha);
    }
    return Colors.white.withValues(alpha: GlassStrokeTokens.lightBorderAlpha);
  }

  /// 对角线镜面高光渐变（保留兼容）。
  LinearGradient specularGradient() {
    final startAlpha = isDark
        ? GlassStrokeTokens.specularStartDarkAlpha
        : GlassStrokeTokens.specularStartLightAlpha;
    return LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: <Color>[
        Colors.white.withValues(alpha: startAlpha),
        Colors.white.withValues(alpha: 0),
      ],
    );
  }

  /// 轻盈清透玻璃阴影（移除重浊双层影，保留干净悬浮层次）。
  List<BoxShadow> glassShadows(
    GlassTier tier, {
    bool elevated = false,
    Color? glowColor,
  }) {
    final factor = switch (tier) {
      GlassTier.clear => 0.72,
      GlassTier.ultraThin => 0.80,
      GlassTier.thin => 0.88,
      GlassTier.regular => 1.0,
      GlassTier.thick => 1.18,
    };
    final mult = elevated ? factor * 1.15 : factor;
    return <BoxShadow>[
      BoxShadow(
        color: Colors.black.withValues(alpha: (isDark ? 0.28 : 0.045) * mult),
        blurRadius: 14 * mult,
        spreadRadius: -2,
        offset: Offset(0, 5 * mult),
      ),
      if (elevated)
        BoxShadow(
          color: Colors.black.withValues(alpha: (isDark ? 0.34 : 0.08) * mult),
          blurRadius: 22 * mult,
          spreadRadius: -4,
          offset: Offset(0, 8 * mult),
        ),
      if (glowColor != null)
        BoxShadow(
          color: glowColor.withValues(alpha: isDark ? 0.24 : 0.18),
          blurRadius: 16,
          spreadRadius: -3,
          offset: const Offset(0, 6),
        ),
    ];
  }

  @override
  GlassThemeExtension copyWith({
    Brightness? brightness,
    bool? reduceTransparency,
    bool? reduceMotion,
    bool? autoContrast,
    double? toastFallbackAlpha,
  }) {
    return GlassThemeExtension(
      brightness: brightness ?? this.brightness,
      reduceTransparency: reduceTransparency ?? this.reduceTransparency,
      reduceMotion: reduceMotion ?? this.reduceMotion,
      autoContrast: autoContrast ?? this.autoContrast,
      toastFallbackAlpha: toastFallbackAlpha ?? this.toastFallbackAlpha,
    );
  }

  @override
  GlassThemeExtension lerp(
    covariant ThemeExtension<GlassThemeExtension>? other,
    double t,
  ) {
    if (other is! GlassThemeExtension) return this;
    return GlassThemeExtension(
      brightness: t < 0.5 ? brightness : other.brightness,
      reduceTransparency: t < 0.5 ? reduceTransparency : other.reduceTransparency,
      reduceMotion: t < 0.5 ? reduceMotion : other.reduceMotion,
      autoContrast: t < 0.5 ? autoContrast : other.autoContrast,
      toastFallbackAlpha:
          lerpDouble(toastFallbackAlpha, other.toastFallbackAlpha, t) ??
              toastFallbackAlpha,
    );
  }
}
