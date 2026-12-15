#version 460 core
#include <flutter/runtime_effect.glsl>

// Ported from Kyant0/AndroidLiquidGlass (RoundedRectRefractionWithDispersion + DefaultHighlight + Vibrancy)
// Adapted for Flutter Impeller single-pass ImageFilter.shader.
//
// Impeller coordinate contract (verified against runtime_effect_filter_contents.cc):
// - uSize (slots 0, 1): automatically set by Impeller to the full backdrop texture size (physical px).
// - FlutterFragCoord().xy: physical pixel coordinate in that backdrop texture (top-left origin on all backends).
// - uRect (slots 2, 3, 4, 5): exact widget bounding box (left, top, width, height) in physical screen px.
//   SDF & refraction are evaluated strictly in uRect-local coordinates so the thick lens bevel follows
//   the real navigation bar capsule/dock perimeter; uSize is used solely for normalized texture sampling.

uniform vec2 uSize;                 // slots 0, 1 (auto-filled by Impeller)
uniform vec4 uRect;                 // slots 2, 3, 4, 5 (left, top, width, height in physical px)
uniform float uRadius;              // slot 6 (corner radius in physical px)
uniform float uRefractionHeight;    // slot 7 (glass bevel thickness in physical px)
uniform float uRefractionAmount;    // slot 8 (lens displacement in physical px)
uniform float uDepthEffect;         // slot 9 (3D spherical curvature blend, 0..1)
uniform float uChromaticAberration; // slot 10 (7-band rainbow dispersion strength)
uniform float uBlurPx;              // slot 11 (subtle crystal blur radius in physical px)
uniform float uSaturation;          // slot 12 (vibrancy multiplier, e.g. 1.45 - 1.50)
uniform float uDark;                // slot 13 (0.0 light, 1.0 dark)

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

// Lightweight 9-tap crystal blur in the same pass (preserves 1:1 uSize, zero edge shift).
vec3 sampleCrystalBlur(vec2 px, float r, vec3 fallbackRgb) {
  if (r <= 0.25) return sampleSafe(px, fallbackRgb);
  vec2 d = vec2(r);
  vec3 sum = sampleSafe(px, fallbackRgb) * 0.28;
  sum += sampleSafe(px + vec2( d.x,  0.0), fallbackRgb) * 0.11;
  sum += sampleSafe(px + vec2(-d.x,  0.0), fallbackRgb) * 0.11;
  sum += sampleSafe(px + vec2( 0.0,  d.y), fallbackRgb) * 0.11;
  sum += sampleSafe(px + vec2( 0.0, -d.y), fallbackRgb) * 0.11;
  sum += sampleSafe(px + vec2( d.x,  d.y) * 0.72, fallbackRgb) * 0.07;
  sum += sampleSafe(px + vec2(-d.x,  d.y) * 0.72, fallbackRgb) * 0.07;
  sum += sampleSafe(px + vec2( d.x, -d.y) * 0.72, fallbackRgb) * 0.07;
  sum += sampleSafe(px + vec2(-d.x, -d.y) * 0.72, fallbackRgb) * 0.07;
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

  // Guard: if widget rect is degenerate, render clean crystal blur with vibrancy.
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

  // Smoothly attenuate outside uRect (prevents stray white wedges on 1px AA or transition frames).
  float insideMask = smoothstep(2.0, -0.5, sd);
  float outerDecay = smoothstep(14.0, 1.5, sd);

  vec3 color;
  if (-sd >= refHeight) {
    // Crystal-clear flat center plateau: zero distortion on text/icons.
    color = sampleCrystalBlur(coord, uBlurPx, fallbackRgb);
  } else {
    float clampedSd = min(sd, 0.0);
    // Kyant0 exact circleMap refraction (negative amount pulls backdrop inward like thick convex lens).
    float d = circleMap(1.0 - (-clampedSd / refHeight)) * (-uRefractionAmount) * outerDecay;
    vec2 centerDir = length(centeredCoord) > 1e-4 ? normalize(centeredCoord) : vec2(0.0);
    vec2 gradVec = rawGrad + uDepthEffect * centerDir;
    vec2 grad = length(gradVec) > 1e-4 ? normalize(gradVec) : rawGrad;

    vec2 refractedCoord = coord + d * grad;

    if (uChromaticAberration > 0.001) {
      // Kyant0 exact 7-band corner-weighted rainbow chromatic dispersion.
      vec2 normCentered = clamp(centeredCoord / max(halfSize, vec2(1.0)), vec2(-1.0), vec2(1.0));
      float dispersionIntensity = uChromaticAberration * (normCentered.x * normCentered.y);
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

  // Kyant0 vibrancy makes refracted colors pop like real crystal.
  color = applyVibrancy(color, uSaturation);

  // Subtle internal 45 deg dual-specular optical sheen + thin bevel glow (harmonizes with LiquidGlassRimPainter).
  float edgeDepth = max(-sd, 0.0);
  float rimBand = insideMask * (1.0 - smoothstep(0.0, max(refHeight * 0.28, 4.0), edgeDepth));
  vec2 lightNormal = vec2(0.70710678, 0.70710678); // 45 deg
  float diagHighlight = pow(abs(dot(rawGrad, lightNormal)), 1.5);
  float highlightAlpha = rimBand * diagHighlight * mix(0.26, 0.20, uDark);

  float ambientRim = insideMask * (1.0 - smoothstep(0.0, max(refHeight * 0.14, 2.5), edgeDepth)) * mix(0.08, 0.08, uDark);

  color = clamp(color + vec3(highlightAlpha + ambientRim), 0.0, 1.0);
  fragColor = vec4(color, 1.0);
}
