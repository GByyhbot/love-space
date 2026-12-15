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

// Sample backdrop safely with un-premultiply guard so edge pixels never darken.
vec3 sampleBackdrop(vec2 px) {
  vec2 margin = min(vec2(2.0), uSize * 0.05);
  vec2 clamped = clamp(px, margin, uSize - margin);
  vec4 c = texture(uTexture, clamped / uSize);
  if (c.a > 0.001 && c.a < 0.999) {
    return clamp(c.rgb / c.a, 0.0, 1.0);
  }
  return c.rgb;
}

void main() {
  vec2 pos = FlutterFragCoord().xy;
#ifdef IMPELLER_TARGET_OPENGLES
  pos.y = uSize.y - pos.y;
#endif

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
  float domeHeight = sqrt(max(1.0 - invT * invT, 0.06));
  float slope = min(invT / max(domeHeight, 0.28), 2.4);
  float rimFactor = smoothstep(0.0, 1.0, edgeMask) * slope;

  vec2 outNormal = sdNormal(p, halfSize, radius);
  vec2 refractDir = -outNormal;

  // Gentle convex magnification across the crystal center + strong edge refraction.
  vec2 centerBulge = -p * 0.016 * (1.0 - edgeMask * 0.5);
  vec2 rimOffset = refractDir * (uRefraction * rimFactor * 0.52);
  vec2 totalOffset = rimOffset + centerBulge;

  // RGB chromatic dispersion concentrated on the thick curved glass rim.
  float dispAmt = uDispersion * rimFactor;
  vec2 dispVec = refractDir * (uRefraction * dispAmt * 0.30);

  vec3 colR = sampleBackdrop(pos + totalOffset + dispVec);
  vec3 colG = sampleBackdrop(pos + totalOffset);
  vec3 colB = sampleBackdrop(pos + totalOffset - dispVec);
  vec3 color = vec3(colR.r, colG.g, colB.b);

  // Clean physical glass lighting: top-left key specular + bottom-right internal caustic + Fresnel rim.
  vec2 lightDir = normalize(vec2(-0.55, -0.83));
  float ndl = dot(outNormal, lightDir);
  float topSpec = pow(max(ndl, 0.0), 2.0) * pow(edgeMask, 1.7);
  float counterGlow = pow(max(-ndl, 0.0), 2.2) * pow(edgeMask, 2.0) * 0.58;
  float fresnel = pow(edgeMask, 3.2) * 0.52;
  float innerCaustic = exp(-pow((t - 0.70) / 0.22, 2.0)) * (0.12 + 0.16 * max(ndl, 0.0));

  float specStrength = uSpecular * mix(1.0, 0.76, uDark);
  float lightAdd = (topSpec * 0.58 + counterGlow * 0.38 + fresnel * 0.36 + innerCaustic * 0.20) * specStrength;

  vec3 specTint = mix(vec3(1.0, 1.0, 1.0), vec3(0.93, 0.97, 1.0), 0.20);
  color = clamp(color + specTint * lightAdd, 0.0, 1.0);

  fragColor = vec4(color, 1.0);
}
