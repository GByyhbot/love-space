#version 460 core
#include <flutter/runtime_effect.glsl>

// Impeller ImageFilter.shader required first uniform (physical pixel size).
uniform vec2 uSize;
// Physical pixel parameters (pre-scaled by devicePixelRatio from Dart).
uniform float uRadius;
uniform float uBevel;
uniform float uRefraction;
uniform float uDispersion;
uniform float uSpecular;
uniform float uDark;
uniform float uBlurPx;
uniform float uSaturation;

uniform sampler2D uTexture;

out vec4 fragColor;

float sdRoundedBox(vec2 p, vec2 b, float r) {
  vec2 q = abs(p) - b + vec2(r);
  return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

vec2 sdNormal(vec2 p, vec2 b, float r) {
  float eps = 1.0;
  float dx = sdRoundedBox(p + vec2(eps, 0.0), b, r) - sdRoundedBox(p - vec2(eps, 0.0), b, r);
  float dy = sdRoundedBox(p + vec2(0.0, eps), b, r) - sdRoundedBox(p - vec2(0.0, eps), b, r);
  vec2 g = vec2(dx, dy);
  float len = length(g);
  return len > 1e-5 ? g / len : vec2(0.0, -1.0);
}

// Safe backdrop sample: falls back to un-displaced pixel if alpha < 0.95 (never black).
vec3 sampleSafe(vec2 px, vec3 fallbackRgb) {
  vec2 clamped = clamp(px, vec2(1.0), max(uSize - vec2(1.0), vec2(1.0)));
  vec4 c = texture(uTexture, clamped / uSize);
  if (c.a < 0.05) return fallbackRgb;
  vec3 rgb = c.a < 0.999 ? clamp(c.rgb / c.a, 0.0, 1.0) : c.rgb;
  return mix(fallbackRgb, rgb, smoothstep(0.05, 0.95, c.a));
}

// Lightweight 9-tap crystal blur in a single pass (zero ImageFilter.compose coverage shift).
vec3 sampleBlurred(vec2 px, float r, vec3 fallbackRgb) {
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

vec3 adjustSaturation(vec3 rgb, float sat) {
  float luma = dot(rgb, vec3(0.2126, 0.7152, 0.0722));
  return clamp(mix(vec3(luma), rgb, sat), 0.0, 1.0);
}

void main() {
  vec2 pos = FlutterFragCoord().xy;
#ifdef IMPELLER_TARGET_OPENGLES
  pos.y = uSize.y - pos.y;
#endif

  // Center un-displaced backdrop pixel used as alpha-safe fallback.
  vec4 centerTex = texture(uTexture, clamp(pos, vec2(0.5), uSize - vec2(0.5)) / uSize);
  vec3 fallbackRgb = centerTex.a > 0.05
      ? (centerTex.a < 0.999 ? clamp(centerTex.rgb / centerTex.a, 0.0, 1.0) : centerTex.rgb)
      : mix(vec3(0.94, 0.95, 0.97), vec3(0.14, 0.15, 0.18), uDark);

  vec2 halfSize = uSize * 0.5;
  vec2 p = pos - halfSize;
  float minHalf = max(min(halfSize.x, halfSize.y), 1.0);
  float radius = min(uRadius, minHalf);
  float bevel = clamp(uBevel, 2.0, minHalf * 0.55);

  float d = sdRoundedBox(p, halfSize, radius);
  float depth = max(-d, 0.0);

  // t = 0 at outer rim, t = 1 on crystal-clear center plateau.
  float t = clamp(depth / bevel, 0.0, 1.0);
  float edgeMask = 1.0 - t;

  // Smooth quarter-circle convex glass meniscus profile.
  float invT = 1.0 - t;
  float domeHeight = sqrt(max(1.0 - invT * invT, 0.08));
  float slope = min(invT / max(domeHeight, 0.30), 2.2);
  float rimFactor = smoothstep(0.0, 1.0, edgeMask) * slope;

  vec2 outNormal = sdNormal(p, halfSize, radius);
  vec2 refractDir = -outNormal;

  // Gentle convex magnification across crystal center + strong curved-rim refraction.
  vec2 centerBulge = -p * 0.014 * (1.0 - edgeMask * 0.5);
  vec2 rimOffset = refractDir * (uRefraction * rimFactor * 0.50);
  vec2 totalOffset = rimOffset + centerBulge;

  // RGB chromatic dispersion along the thick curved glass rim.
  float dispAmt = uDispersion * rimFactor;
  vec2 dispVec = refractDir * (uRefraction * dispAmt * 0.28);

  vec3 colG = sampleBlurred(pos + totalOffset, uBlurPx, fallbackRgb);
  vec3 colR = sampleSafe(pos + totalOffset + dispVec, colG);
  vec3 colB = sampleSafe(pos + totalOffset - dispVec, colG);
  // Blend crisp refracted R/B channels with blurred G for smooth prism edge.
  vec3 color = vec3(mix(colG.r, colR.r, 0.75), colG.g, mix(colG.b, colB.b, 0.75));
  color = adjustSaturation(color, uSaturation);

  // Clean physical glass lighting: top-left key specular + bottom-right internal caustic + Fresnel rim.
  vec2 lightDir = normalize(vec2(-0.55, -0.83));
  float ndl = dot(outNormal, lightDir);
  float topSpec = pow(max(ndl, 0.0), 2.0) * pow(edgeMask, 1.75);
  float counterGlow = pow(max(-ndl, 0.0), 2.2) * pow(edgeMask, 2.0) * 0.55;
  float fresnel = pow(edgeMask, 3.2) * 0.48;
  float innerCaustic = exp(-pow((t - 0.70) / 0.22, 2.0)) * (0.10 + 0.14 * max(ndl, 0.0));

  float specStrength = uSpecular * mix(1.0, 0.76, uDark);
  float lightAdd = (topSpec * 0.54 + counterGlow * 0.36 + fresnel * 0.34 + innerCaustic * 0.18) * specStrength;

  vec3 specTint = mix(vec3(1.0, 1.0, 1.0), vec3(0.93, 0.97, 1.0), 0.18);
  color = clamp(color + specTint * lightAdd, 0.0, 1.0);

  fragColor = vec4(color, 1.0);
}
