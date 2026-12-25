#version 460 core
precision highp float;

#include <flutter/runtime_effect.glsl>

// ---------------------------------------------------------------------------
// Liquid-glass refraction shader (adapted from liquid_glass_lab/shaders/glass.frag).
// Supports sub-region rendering via uOrigin so a floating dock or pill can
// refract the captured scene underneath it on every Flutter backend (Web
// Skwasm/CanvasKit, Impeller, Skia).
// ---------------------------------------------------------------------------

uniform vec2 uSize;      // 0,1    size of the captured scene (logical px)
uniform vec2 uOrigin;    // 2,3    top-left of this glass widget in scene coords
uniform vec2 uCenter;    // 4,5    shape A centre (scene coords)
uniform vec2 uHalf;      // 6,7    shape A half width / half height
uniform float uRadius;   // 8      shape A corner radius
uniform vec2 uCenter2;   // 9,10   shape B centre (scene coords)
uniform vec2 uHalf2;     // 11,12  shape B half size (x <= 0 means no shape B)
uniform float uRadius2;  // 13     shape B corner radius
uniform float uMerge;    // 14     smooth-union radius in px (0 = separate)
uniform float uBezel;    // 15     bevel width in px (rim band that refracts)
uniform float uHeight;   // 16     glass thickness in px (refraction strength)
uniform float uIor;      // 17     index of refraction (about 1.3 to 1.8)
uniform float uDisp;     // 18     dispersion amount (0 = none)
uniform float uFrost;    // 19     frost blur radius in px
uniform float uSpec;     // 20     rim highlight strength
uniform float uShade;    // 21     body shading for solid coloured glass
uniform float uLight;    // 22     light direction angle in radians
uniform float uZoom;     // 23     centre magnification (0.3 is about 1.4x)
uniform vec3 uTouch;     // 24..26 touch x, touch y, touch strength (0..1)
uniform vec4 uTint;      // 27..30 tint colour (rgb) and amount (a)
uniform float uSoft;     // 31     0 = circular bevel, 1 = smooth inner slope
uniform vec2 uBackSize;  // 32,33  optional full-page backdrop size (<= 0 disables)
uniform vec2 uBackOrigin;// 34,35  offset of uSize canvas in uBackSize coords

uniform sampler2D uTex;     // 0: primary captured scene underneath the glass
uniform sampler2D uBackTex; // 1: optional full-page backdrop for transparent gutters

out vec4 fragColor;

vec2 gFrag;

float sdRoundBox(vec2 p, vec2 b, float r) {
  vec2 q = abs(p) - b + r;
  vec2 k = max(q, 0.0);
  float kd = dot(k, k);
  float outside = kd > 1e-8 ? sqrt(kd) : 0.0;
  return min(max(q.x, q.y), 0.0) + outside - r;
}

float smin(float a, float b, float k) {
  if (k <= 0.0) return min(a, b);
  float h = max(k - abs(a - b), 0.0) / k;
  return min(a, b) - h * h * k * 0.25;
}

float sceneSd(vec2 q) {
  float a = sdRoundBox(q - uCenter, uHalf, uRadius);
  if (uHalf2.x <= 0.0) return a;
  float b = sdRoundBox(q - uCenter2, uHalf2, uRadius2);
  return smin(a, b, uMerge);
}

vec3 tap(vec2 pos) {
  vec4 fg = texture(uTex, clamp(pos / uSize, 0.0, 1.0));
  if (uBackSize.x <= 0.0 || fg.a >= 0.999) {
    return fg.rgb;
  }
  vec2 bpos = pos + uBackOrigin;
  vec3 bg = texture(uBackTex, clamp(bpos / uBackSize, 0.0, 1.0)).rgb;
  return fg.rgb + bg * (1.0 - fg.a);
}

vec2 refrOffset(vec3 n, float ior) {
  vec3 r = refract(vec3(0.0, 0.0, -1.0), n, 1.0 / ior);
  return r.xy / max(-r.z, 0.2) * uHeight;
}

vec3 glassSample(vec2 oR, vec2 oG, vec2 oB) {
  if (uFrost <= 0.01) {
    return vec3(
      tap(gFrag + oR).r,
      tap(gFrag + oG).g,
      tap(gFrag + oB).b
    );
  }
  vec2 dR = oR - oG;
  vec2 dB = oB - oG;
  if (dot(dR, dR) + dot(dB, dB) < 1e-4) {
    vec3 acc = vec3(0.0);
    for (int i = 0; i < 16; i++) {
      float fi = float(i);
      float rr = sqrt((fi + 0.5) / 16.0) * uFrost;
      float a = fi * 2.399963;
      vec2 o = vec2(cos(a), sin(a)) * rr;
      acc += tap(gFrag + oG + o);
    }
    return acc / 16.0;
  }
  vec3 acc = vec3(0.0);
  for (int i = 0; i < 16; i++) {
    float fi = float(i);
    float rr = sqrt((fi + 0.5) / 16.0) * uFrost;
    float a = fi * 2.399963;
    vec2 o = vec2(cos(a), sin(a)) * rr;
    acc.r += tap(gFrag + oR + o).r;
    acc.g += tap(gFrag + oG + o).g;
    acc.b += tap(gFrag + oB + o).b;
  }
  return acc / 16.0;
}

void main() {
  gFrag = FlutterFragCoord().xy + uOrigin;

  float sd = sceneSd(gFrag);
  float mask = 1.0 - smoothstep(-0.75, 0.75, sd);
  if (mask <= 0.0) {
    fragColor = vec4(0.0);
    return;
  }

  float depth = max(-sd, 0.0);
  float bezel = max(uBezel, 1.0);
  float t = clamp(depth / bezel, 0.0, 1.0);

  // Outward direction of the shape edge (gradient of the distance field).
  vec2 g = vec2(
    sceneSd(gFrag + vec2(1.0, 0.0)) - sceneSd(gFrag - vec2(1.0, 0.0)),
    sceneSd(gFrag + vec2(0.0, 1.0)) - sceneSd(gFrag - vec2(0.0, 1.0)));
  float gl2 = dot(g, g);
  g = gl2 > 1e-8 ? g * inversesqrt(gl2) : vec2(0.0);

  // Circular-arc bevel vs smooth inner slope controlled by uSoft.
  float h = sqrt(max(2.0 * t - t * t, 1e-6));
  float u1 = 1.0 - t;
  float slopeCirc = u1 / max(h, 0.03);
  float slopeSmooth = 1.7 * u1 * u1 * u1;
  float slope = t >= 1.0 ? 0.0 : mix(slopeCirc, slopeSmooth, clamp(uSoft, 0.0, 1.0));
  vec3 nv = vec3(g * slope, 1.0);
  float n2 = dot(nv, nv);
  vec3 n = n2 > 1e-8 ? nv * inversesqrt(n2) : vec3(0.0, 0.0, 1.0);

  // Dispersion: each colour channel sees a slightly different index.
  float d = uDisp * 0.05;
  vec2 oR = refrOffset(n, uIor - d);
  vec2 oG = refrOffset(n, uIor);
  vec2 oB = refrOffset(n, uIor + d);

  // Magnify: sample closer to the centre of the nearest shape, fading out
  // across the rim.
  vec2 zc = uCenter;
  if (uHalf2.x > 0.0) {
    float sa = sdRoundBox(gFrag - uCenter, uHalf, uRadius);
    float sb = sdRoundBox(gFrag - uCenter2, uHalf2, uRadius2);
    zc = sb < sa ? uCenter2 : uCenter;
  }
  vec2 zoomOff = (zc - gFrag) * uZoom * smoothstep(0.0, 1.0, t);
  oR += zoomOff;
  oG += zoomOff;
  oB += zoomOff;

  vec3 col = glassSample(oR, oG, oB);
  col = mix(col, uTint.rgb, uTint.a);

  // Light that follows the touch point.
  float gr = max(min(uHalf.x, uHalf.y) * 1.3, 8.0);
  vec2 td = gFrag - uTouch.xy;
  float glow = uTouch.z * exp(-dot(td, td) / (gr * gr));
  col += glow * 0.22;

  // Lighting.
  vec2 L = vec2(cos(uLight), sin(uLight));
  float facing = dot(g, L);
  float lit = max(facing, 0.0);
  float away = max(-facing, 0.0);

  float line = 1.0 - smoothstep(0.0, 2.4, depth);
  float spec = line * (0.22 + 0.78 * (lit * lit) + 0.30 * (away * away * away));
  col += uSpec * spec * (1.0 + 1.2 * glow);

  float nz = max(1.0 - n.z, 0.0);
  float fres = nz > 1e-5 ? pow(nz, 2.4) : 0.0;
  col += uSpec * 0.45 * fres * (0.6 + 0.4 * facing);

  float band = 1.0 - t;
  col *= 1.0 - uShade * 0.55 * band * away;
  float litShade = lit > 1e-5 ? pow(lit, 1.5) : 0.0;
  col += uShade * 0.30 * band * litShade;

  col = clamp(col, 0.0, 1.0);
  fragColor = vec4(col * mask, mask);
}
