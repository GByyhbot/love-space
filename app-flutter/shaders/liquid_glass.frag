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

// Exact signed distance to a rounded box centered at origin.
float sdRoundedBox(vec2 p, vec2 b, float r) {
  vec2 q = abs(p) - b + vec2(r);
  return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

// Analytical outward unit normal of rounded box SDF.
vec2 sdNormal(vec2 p, vec2 b, float r) {
  float eps = 1.0;
  float dx = sdRoundedBox(p + vec2(eps, 0.0), b, r) - sdRoundedBox(p - vec2(eps, 0.0), b, r);
  float dy = sdRoundedBox(p + vec2(0.0, eps), b, r) - sdRoundedBox(p - vec2(0.0, eps), b, r);
  vec2 g = vec2(dx, dy);
  float len = length(g);
  return len > 1e-5 ? g / len : vec2(0.0, -1.0);
}

vec4 sampleBackdrop(vec2 px) {
  vec2 clamped = clamp(px, vec2(0.5), uSize - vec2(0.5));
  return texture(uTexture, clamped / uSize);
}

void main() {
  vec2 pos = FlutterFragCoord().xy;
#ifdef IMPELLER_TARGET_OPENGLES
  // Normalize to top-left origin so both lighting and texture UV match Vulkan/Metal.
  pos.y = uSize.y - pos.y;
#endif

  vec2 halfSize = uSize * 0.5;
  vec2 p = pos - halfSize;
  float minHalf = max(min(halfSize.x, halfSize.y), 1.0);
  float radius = min(uRadius, minHalf);
  float bevel = clamp(uBevel, 2.0, minHalf * 0.52);

  float d = sdRoundedBox(p, halfSize, radius);
  // Depth inward from outer rim (0 at rim, >0 inside).
  float depth = max(-d, 0.0);

  // Normalized position across the thick curved glass bevel:
  // t = 0 at outer edge, t = 1 on the flat crystal center plateau.
  float t = clamp(depth / bevel, 0.0, 1.0);
  float edgeMask = 1.0 - t;

  // Quarter-circle convex glass meniscus slope:
  // steep near the outer rim (strong bending), smoothly flattening to 0 in center.
  float invT = 1.0 - t;
  float domeHeight = sqrt(max(1.0 - invT * invT, 0.04));
  float slope = invT / max(domeHeight, 0.22);
  // Smooth falloff so transition to center plateau has zero seam.
  float rimFactor = smoothstep(0.0, 1.0, edgeMask) * slope;

  // Outward normal points from center toward edge; inward refraction pulls
  // background samples inward along -n (magnifying & bending like thick glass).
  vec2 outNormal = sdNormal(p, halfSize, radius);
  vec2 refractDir = -outNormal;

  // Subtle convex lens magnification across the whole slab + strong curved-rim bending.
  vec2 centerBulge = -p * 0.018 * (1.0 - edgeMask * 0.5);
  vec2 rimOffset = refractDir * (uRefraction * rimFactor * 0.58);
  vec2 totalOffset = rimOffset + centerBulge;

  // Chromatic dispersion (RGB prism split) concentrated on the thick curved bevel.
  float dispAmt = uDispersion * rimFactor;
  vec2 dispVec = refractDir * (uRefraction * dispAmt * 0.34);

  vec4 colR = sampleBackdrop(pos + totalOffset + dispVec);
  vec4 colG = sampleBackdrop(pos + totalOffset);
  vec4 colB = sampleBackdrop(pos + totalOffset - dispVec);
  vec3 color = vec3(colR.r, colG.g, colB.b);

  // Subtle internal glass absorption/depth band just inside the outer edge
  // (gives unmistakable physical wall thickness).
  float wallBand = exp(-pow((t - 0.14) / 0.11, 2.0));
  float depthShadow = wallBand * mix(0.075, 0.14, uDark);
  color *= (1.0 - depthShadow);

  // Directional top-left key specular + bottom-right internal caustic counter-glow.
  vec2 lightDir = normalize(vec2(-0.58, -0.81));
  float ndl = dot(outNormal, lightDir);
  float topSpec = pow(max(ndl, 0.0), 2.2) * pow(edgeMask, 1.65);
  float counterGlow = pow(max(-ndl, 0.0), 2.4) * pow(edgeMask, 2.1) * 0.62;

  // Fresnel grazing rim reflection around the entire thick perimeter.
  float fresnel = pow(edgeMask, 3.4) * 0.55;

  // Subtle bright inner caustic ridge where the thick bevel meets the flat plateau.
  float innerCaustic = exp(-pow((t - 0.72) / 0.22, 2.0)) * (0.14 + 0.18 * max(ndl, 0.0));

  float specStrength = uSpecular * mix(1.0, 0.78, uDark);
  float lightAdd = (topSpec * 0.62 + counterGlow * 0.42 + fresnel * 0.38 + innerCaustic * 0.22) * specStrength;

  // Slight cool-crystal tint on specular highlights.
  vec3 specTint = mix(vec3(1.0, 1.0, 1.0), vec3(0.92, 0.96, 1.0), 0.22);
  color = clamp(color + specTint * lightAdd, 0.0, 1.0);

  fragColor = vec4(color, 1.0);
}
