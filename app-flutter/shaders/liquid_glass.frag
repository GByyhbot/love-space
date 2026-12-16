#version 460 core
#include <flutter/runtime_effect.glsl>

// True Liquid Glass Single-Pass Fragment Shader for Flutter Impeller.
// Synthesizes:
// - Kyant0/AndroidLiquidGlass: exact rounded-rect SDF, circleMap lens, 7-band energy-conserving dispersion, vibrancy
// - AVF-BTN-007 LiquidGlass-Pack-v2: steep thick-glass bevel pow(1 - t^0.32, 2), low-blur crystal clarity, top sheen
// - CoolApk Liquid Glass Dock (dock-gl.js): interactive magnifying glass lens with edge refraction & chromatic fringe
// - Liquid Glass Drag Lab (液态玻璃高光.glsl): directional Fresnel rim + velocity-stretched warm-white touch glow
// - Waterdrop / 6-Layer Glass: hairline light-mode inner dark meniscus for crisp glass thickness on white pages
// - Dual Adaptive Legibility Engine: per-pixel background luminance floor/ceiling + high-frequency busy-text
//   softening inside the text plateau, guaranteeing crisp WCAG contrast over dark photos, bright cards & busy text
//   while keeping smooth matching backgrounds 100% crystal-clear transparent.
//
// Impeller coordinate contract (verified against runtime_effect_filter_contents.cc):
// - uSize (slots 0, 1): automatically filled by Impeller with full backdrop texture size (physical px).
// - FlutterFragCoord().xy: physical pixel coordinate in that backdrop texture (top-left origin on all backends).
// - uRect (slots 2..5): exact widget screen rect (left, top, width, height) in physical px.
// - uLensRect (slots 14..17): interactive sliding lens (centerX, centerY, halfW, halfH) in physical px.
// - uLensParams (slots 18..21): (activeAmount 0..1, magnify 1.0..1.35, velXNorm -1..1, stretch 0..0.35).
// - uAutoContrast (slot 22): automatic background-adaptive text visibility strength (0.0 off .. 1.0 full).

uniform vec2 uSize;                 // slots 0, 1 (auto-filled by Impeller)
uniform vec4 uRect;                 // slots 2, 3, 4, 5 (left, top, width, height in physical px)
uniform float uRadius;              // slot 6 (corner radius in physical px)
uniform float uRefractionHeight;    // slot 7 (glass bevel thickness in physical px)
uniform float uRefractionAmount;    // slot 8 (lens displacement in physical px)
uniform float uDepthEffect;         // slot 9 (3D spherical curvature blend, 0..1)
uniform float uChromaticAberration; // slot 10 (7-band rainbow dispersion strength)
uniform float uBlurPx;              // slot 11 (crystal micro-blur radius in physical px, keep low!)
uniform float uSaturation;          // slot 12 (vibrancy multiplier, e.g. 1.45 - 1.50)
uniform float uDark;                // slot 13 (0.0 light, 1.0 dark)
uniform vec4 uLensRect;             // slots 14, 15, 16, 17 (centerX, centerY, halfW, halfH in physical px)
uniform vec4 uLensParams;           // slots 18, 19, 20, 21 (activeAmount, magnify, velXNorm, stretch)
uniform float uAutoContrast;        // slot 22 (0.0..1.0 adaptive background contrast protection)

uniform sampler2D uTexture;

out vec4 fragColor;

vec2 toTexUv(vec2 px) {
  vec2 safeSize = max(uSize, vec2(2.0));
  vec2 clamped = clamp(px, vec2(1.0), safeSize - vec2(1.0));
  vec2 uv = clamped / safeSize;
#ifdef IMPELLER_TARGET_OPENGLES
  uv.y = 1.0 - uv.y;
#endif
  return uv;
}

float lumaOf(vec3 rgb) {
  return dot(rgb, vec3(0.2126, 0.7152, 0.0722));
}

float sdRoundedRect(vec2 coord, vec2 halfSize, float radius) {
  vec2 cornerCoord = abs(coord) - (halfSize - vec2(radius));
  float outside = length(max(cornerCoord, 0.0)) - radius;
  float inside = min(max(cornerCoord.x, cornerCoord.y), 0.0);
  return outside + inside;
}

vec2 gradSdRoundedRect(vec2 coord, vec2 halfSize, float radius) {
  vec2 cornerCoord = abs(coord) - (halfSize - vec2(radius));
  if (cornerCoord.x >= 0.0 || cornerCoord.y >= 0.0) {
    vec2 m = max(cornerCoord, 0.0);
    float len = length(m);
    vec2 n = len > 1e-5 ? (m / len) : vec2(0.0, 1.0);
    return sign(coord) * n;
  } else {
    float gradX = step(cornerCoord.y, cornerCoord.x);
    return sign(coord) * vec2(gradX, 1.0 - gradX);
  }
}

float circleMap(float x) {
  float c = clamp(x, 0.0, 1.0);
  return 1.0 - sqrt(max(1.0 - c * c, 0.0));
}

// Alpha-safe backdrop sample: never produces black border on padded/clipped edges.
vec3 sampleSafe(vec2 px, vec3 fallbackRgb) {
  vec4 c = texture(uTexture, toTexUv(px));
  if (c.a < 0.05) return fallbackRgb;
  vec3 rgb = c.a < 0.999 ? clamp(c.rgb / c.a, 0.0, 1.0) : c.rgb;
  return mix(fallbackRgb, rgb, smoothstep(0.05, 0.95, c.a));
}

// Ultra-clean 5-tap crystal micro-blur (per AVF-BTN-007: <= 1.2dp keeps glass truly clear, never milky).
vec3 sampleCrystalBlur(vec2 px, float r, vec3 fallbackRgb) {
  if (r <= 0.25) return sampleSafe(px, fallbackRgb);
  vec3 sum = sampleSafe(px, fallbackRgb) * 0.36;
  sum += sampleSafe(px + vec2( r,  0.0), fallbackRgb) * 0.16;
  sum += sampleSafe(px + vec2(-r,  0.0), fallbackRgb) * 0.16;
  sum += sampleSafe(px + vec2( 0.0,  r), fallbackRgb) * 0.16;
  sum += sampleSafe(px + vec2( 0.0, -r), fallbackRgb) * 0.16;
  return sum;
}

vec3 applyVibrancy(vec3 rgb, float sat) {
  float luma = dot(rgb, vec3(0.213, 0.715, 0.072));
  return clamp(mix(vec3(luma), rgb, sat), 0.0, 1.0);
}

void main() {
  vec2 coord = FlutterFragCoord().xy;

  vec4 centerTex = texture(uTexture, toTexUv(coord));
  vec3 fallbackRgb = centerTex.a > 0.05
      ? (centerTex.a < 0.999 ? clamp(centerTex.rgb / centerTex.a, 0.0, 1.0) : centerTex.rgb)
      : mix(vec3(0.95, 0.96, 0.98), vec3(0.12, 0.13, 0.16), uDark);

  // Guard: degenerate rect -> clean crystal micro-blur + vibrancy.
  if (uRect.z < 4.0 || uRect.w < 4.0) {
    vec3 safeColor = applyVibrancy(sampleCrystalBlur(coord, uBlurPx, fallbackRgb), uSaturation);
    fragColor = vec4(safeColor, 1.0);
    return;
  }

  vec2 halfSize = uRect.zw * 0.5;
  vec2 rectCenter = uRect.xy + halfSize;
  vec2 centeredCoord = coord - rectCenter;
  float minHalf = max(min(halfSize.x, halfSize.y), 1.0);
  float radius = min(uRadius, minHalf);
  float refHeight = clamp(uRefractionHeight, 2.0, minHalf * 0.78);

  float sd = sdRoundedRect(centeredCoord, halfSize, radius);
  float gradRadius = min(radius * 1.5, minHalf);
  vec2 rawGrad = gradSdRoundedRect(centeredCoord, halfSize, gradRadius);

  // Smooth attenuation outside uRect prevents stray white artifacts on AA/transition edges.
  float insideMask = smoothstep(2.0, -0.5, sd);
  float outerDecay = smoothstep(14.0, 1.5, sd);
  float edgeDepth = max(-sd, 0.0);
  float textZone = insideMask * smoothstep(2.0, max(refHeight * 0.55, 8.0), edgeDepth);

  // Per-pixel local background luminance & detail variance probe (9-tap dual-ring neighborhood):
  // - Outer cardinal ring catches macro photo/card brightness changes.
  // - Inner diagonal ring (~2-4dp) catches thin scrolling text strokes to prevent "字叠字".
  float autoStrength = clamp(uAutoContrast, 0.0, 1.0);
  float localLuma = lumaOf(fallbackRgb);
  float localSpread = 0.0;
  vec3 wideAvg = fallbackRgb;
  if (autoStrength > 0.001) {
    float probeR = clamp(minHalf * 0.36, 12.0, 26.0);
    float probeM = probeR * 0.45;
    vec3 p0 = fallbackRgb;
    vec3 p1 = sampleSafe(coord + vec2( probeR,  0.0), fallbackRgb);
    vec3 p2 = sampleSafe(coord + vec2(-probeR,  0.0), fallbackRgb);
    vec3 p3 = sampleSafe(coord + vec2( 0.0,  probeR), fallbackRgb);
    vec3 p4 = sampleSafe(coord + vec2( 0.0, -probeR), fallbackRgb);
    vec3 q1 = sampleSafe(coord + vec2( probeM,  probeM), fallbackRgb);
    vec3 q2 = sampleSafe(coord + vec2(-probeM,  probeM), fallbackRgb);
    vec3 q3 = sampleSafe(coord + vec2( probeM, -probeM), fallbackRgb);
    vec3 q4 = sampleSafe(coord + vec2(-probeM, -probeM), fallbackRgb);
    float l0 = lumaOf(p0);
    float l1 = lumaOf(p1);
    float l2 = lumaOf(p2);
    float l3 = lumaOf(p3);
    float l4 = lumaOf(p4);
    float m1 = lumaOf(q1);
    float m2 = lumaOf(q2);
    float m3 = lumaOf(q3);
    float m4 = lumaOf(q4);
    localLuma = l0 * 0.20 + (l1 + l2 + l3 + l4) * 0.10 + (m1 + m2 + m3 + m4) * 0.10;
    float lMax = max(l0, max(max(max(l1, l2), max(l3, l4)), max(max(m1, m2), max(m3, m4))));
    float lMin = min(l0, min(min(min(l1, l2), min(l3, l4)), min(min(m1, m2), min(m3, m4))));
    localSpread = lMax - lMin;
    wideAvg = p0 * 0.16 + (p1 + p2 + p3 + p4) * 0.11 + (q1 + q2 + q3 + q4) * 0.10;
  }

  // High-frequency detail / competing-text detector: zero over smooth backgrounds, softens colliding text.
  float busy = smoothstep(0.12, 0.48, localSpread) * textZone * autoStrength;

  vec3 color;
  if (-sd >= refHeight) {
    // Crystal-clear flat center plateau: zero geometric distortion on text/icons;
    // dynamically softens ONLY when sharp competing background text passes behind.
    float adaptiveBlur = uBlurPx + busy * max(uBlurPx * 2.8, 5.5);
    color = sampleCrystalBlur(coord, adaptiveBlur, fallbackRgb);
    if (busy > 0.001) {
      color = mix(color, wideAvg, busy * 0.52);
    }
  } else {
    float clampedSd = min(sd, 0.0);
    float t = clamp(-clampedSd / refHeight, 0.0, 1.0);
    // Steep convex crystal bevel blending Kyant0 circleMap with AVF-BTN-007 pow(1 - t^0.32, 2).
    float steepCurve = pow(max(1.0 - pow(t, 0.32), 0.0), 2.0);
    float bevelFactor = mix(circleMap(1.0 - t), steepCurve, 0.55);
    float d = -bevelFactor * uRefractionAmount * outerDecay;

    vec2 centerDir = length(centeredCoord) > 1e-4 ? normalize(centeredCoord) : vec2(0.0);
    vec2 gradVec = rawGrad + uDepthEffect * centerDir;
    vec2 grad = length(gradVec) > 1e-4 ? normalize(gradVec) : rawGrad;

    vec2 refractedCoord = coord + d * grad;

    if (uChromaticAberration > 0.001) {
      // Full-perimeter 7-band energy-conserving rainbow dispersion (stronger at curved corners).
      vec2 normCentered = clamp(centeredCoord / max(halfSize, vec2(1.0)), vec2(-1.0), vec2(1.0));
      float cornerBoost = 0.45 + 0.55 * abs(normCentered.x * normCentered.y);
      float dispersionIntensity = uChromaticAberration * cornerBoost * 0.42;
      vec2 dispersedCoord = d * grad * dispersionIntensity;

      vec3 col = vec3(0.0);
      vec3 cRed    = sampleSafe(refractedCoord + dispersedCoord, fallbackRgb);
      vec3 cOrange = sampleSafe(refractedCoord + dispersedCoord * (2.0 / 3.0), fallbackRgb);
      vec3 cYellow = sampleSafe(refractedCoord + dispersedCoord * (1.0 / 3.0), fallbackRgb);
      vec3 cGreen  = sampleCrystalBlur(refractedCoord, uBlurPx * 0.65, fallbackRgb);
      vec3 cCyan   = sampleSafe(refractedCoord - dispersedCoord * (1.0 / 3.0), fallbackRgb);
      vec3 cBlue   = sampleSafe(refractedCoord - dispersedCoord * (2.0 / 3.0), fallbackRgb);
      vec3 cPurple = sampleSafe(refractedCoord - dispersedCoord, fallbackRgb);

      col.r = cRed.r / 3.5 + cOrange.r / 3.5 + cYellow.r / 3.5 + cPurple.r / 7.0;
      col.g = cOrange.g / 7.0 + cYellow.g / 3.5 + cGreen.g / 3.5 + cCyan.g / 3.5;
      col.b = cCyan.b / 3.0 + cBlue.b / 3.0 + cPurple.b / 3.0;
      color = col;
    } else {
      color = sampleCrystalBlur(refractedCoord, uBlurPx * 0.75, fallbackRgb);
    }
  }

  // Vibrancy makes refracted colors pop like real crystal.
  color = applyVibrancy(color, uSaturation);

  // Adaptive per-pixel background legibility cushion:
  // - Light mode (dark text): zero change over light areas; smoothly lifts dark photos into luminous crystal.
  // - Dark mode (white text): zero change over dark areas; smoothly deepens bright photos into smoky crystal.
  // Outer bevel keeps stronger raw color refraction while center text plateau maintains WCAG AA/AAA contrast.
  if (autoStrength > 0.001) {
    if (uDark < 0.5) {
      float needLift = smoothstep(0.68, 0.12, localLuma) * autoStrength;
      float liftStrength = clamp(needLift * (0.26 + 0.48 * textZone) + busy * 0.24, 0.0, 0.78);
      vec3 lightCushion = mix(vec3(0.94, 0.95, 0.97), clamp(color * 0.42 + vec3(0.58), 0.0, 1.0), 0.35);
      color = mix(color, lightCushion, liftStrength);
    } else {
      float needDim = smoothstep(0.32, 0.86, localLuma) * autoStrength;
      float dimStrength = clamp(needDim * (0.28 + 0.48 * textZone) + busy * 0.26, 0.0, 0.80);
      vec3 darkCushion = mix(vec3(0.09, 0.10, 0.13), color * 0.30, 0.30);
      color = mix(color, darkCushion, dimStrength);
    }
  }

  // Subtle top-down internal optical depth sheen (AVF-BTN-007 line 24).
  float topSheen = smoothstep(halfSize.y * 0.35, -halfSize.y, centeredCoord.y);
  color = clamp(color * mix(1.02, 1.0, uDark) + topSheen * mix(vec3(0.025, 0.032, 0.045), vec3(0.035, 0.045, 0.06), uDark), 0.0, 1.0);

  // Hairline inner dark meniscus on light mode (Waterdrop v2 / 6-Layer Glass) for crisp physical edge on white backgrounds.
  float meniscus = insideMask * smoothstep(0.0, 2.5, edgeDepth) * (1.0 - smoothstep(2.5, max(refHeight * 0.34, 7.0), edgeDepth));
  color *= 1.0 - meniscus * mix(0.055, 0.0, uDark);

  // Directional Fresnel dual-specular rim (top-left key light + subtle bottom-right bounce, per 液态玻璃高光.glsl).
  float rimBand = insideMask * (1.0 - smoothstep(0.0, max(refHeight * 0.28, 4.5), edgeDepth));
  vec2 keyLight = normalize(vec2(-0.65, -0.76));
  float keySpec = pow(max(dot(rawGrad, keyLight), 0.0), 2.0);
  float bounceSpec = 0.42 * pow(max(dot(rawGrad, -keyLight), 0.0), 3.0);
  float fresnelHighlight = rimBand * (keySpec + bounceSpec) * mix(0.32, 0.24, uDark);
  float ambientRim = insideMask * (1.0 - smoothstep(0.0, max(refHeight * 0.14, 2.5), edgeDepth)) * mix(0.07, 0.08, uDark);
  color = clamp(color + vec3(fresnelHighlight + ambientRim), 0.0, 1.0);

  // Interactive sliding magnifying glass lens & velocity-stretched warm touch glow (CoolApk Dock + Drag Lab).
  float lensA = clamp(uLensParams.x, 0.0, 1.0);
  if (lensA > 0.001 && uLensRect.z >= 4.0 && uLensRect.w >= 4.0) {
    vec2 lensHalf = uLensRect.zw;
    vec2 lensCoord = coord - uLensRect.xy;
    float lensRad = min(lensHalf.x, lensHalf.y);
    float lensSd = sdRoundedRect(lensCoord, lensHalf, lensRad);

    // Velocity-stretched warm-white touch glow (液态玻璃高光.glsl: warm white avoids cold gray cast).
    float stretchAmt = clamp(uLensParams.w, 0.0, 0.45);
    vec2 glowD = vec2(lensCoord.x / (1.0 + stretchAmt * 1.4), lensCoord.y);
    float glowR = max(lensHalf.y * 1.15, 16.0);
    float glowW = exp(-dot(glowD, glowD) / (glowR * glowR));
    float rimCatch = exp(-dot(glowD, glowD) / (glowR * glowR * 4.5));
    color = mix(color, vec3(1.0, 0.96, 0.89), clamp(lensA * glowW * mix(0.16, 0.22, uDark), 0.0, 0.28) * insideMask);
    color = clamp(color + vec3(1.0, 0.97, 0.92) * (lensA * 0.22 * rimBand * rimCatch), 0.0, 1.0);

    if (lensSd < 2.0) {
      vec2 lensGrad = gradSdRoundedRect(lensCoord, lensHalf, lensRad);
      float lensBevel = max(lensRad * 0.46, 6.0);
      float lt = clamp(-min(lensSd, 0.0) / lensBevel, 0.0, 1.0);
      float lk = pow(1.0 - lt, 2.4);

      // 1) Magnify: pull backdrop coordinates toward lens center
      float mag = mix(1.0, max(uLensParams.y, 1.0), lensA);
      vec2 magCoord = uLensRect.xy + lensCoord / mag;
      // 2) Lens edge convex refraction + 3) RGB chromatic fringe
      vec2 lRefr = -lensGrad * lk * (uRefractionAmount * 0.52) * lensA;
      vec2 lCa = -lensGrad * lk * (uRefractionAmount * 0.14) * lensA;
      vec2 samplePos = magCoord + lRefr;

      vec3 lensCol = vec3(
        sampleSafe(samplePos + lCa, fallbackRgb).r,
        sampleSafe(samplePos, fallbackRgb).g,
        sampleSafe(samplePos - lCa, fallbackRgb).b
      );
      lensCol = applyVibrancy(lensCol, uSaturation * 1.04);
      // Keep text readable inside the active sliding lens too.
      if (autoStrength > 0.001) {
        if (uDark < 0.5) {
          float lensLift = smoothstep(0.66, 0.12, lumaOf(lensCol)) * autoStrength * 0.58;
          lensCol = mix(lensCol, vec3(0.95, 0.96, 0.98), lensLift);
        } else {
          float lensDim = smoothstep(0.34, 0.86, lumaOf(lensCol)) * autoStrength * 0.62;
          lensCol = mix(lensCol, vec3(0.10, 0.11, 0.14), lensDim);
        }
      }
      lensCol = clamp(lensCol * mix(1.03, 1.05, uDark) + vec3(0.025) * lensA, 0.0, 1.0);

      // Directional rim highlight on moving glass droplet
      float lRim = 1.0 - smoothstep(0.0, max(lensBevel * 0.25, 3.0), max(-lensSd, 0.0));
      float lKey = pow(max(dot(lensGrad, keyLight), 0.0), 1.8);
      float lBounce = 0.45 * pow(max(dot(lensGrad, -keyLight), 0.0), 2.5);
      lensCol = clamp(lensCol + vec3(1.0) * (lRim * lensA * (0.14 + 0.42 * lKey + 0.24 * lBounce)), 0.0, 1.0);

      float lensMask = (1.0 - smoothstep(-1.0, 1.0, lensSd)) * smoothstep(0.0, 0.22, lensA) * insideMask;
      color = mix(color, lensCol, lensMask);
    }
  }

  fragColor = vec4(color, 1.0);
}
