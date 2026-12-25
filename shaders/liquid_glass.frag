#include <flutter/runtime_effect.glsl>

uniform vec2 uSize;
uniform float uCornerRadius;
uniform float uRefraction;
uniform float uGlassStrength;
uniform float uInteractive;
uniform float uDpr;
uniform float uDarkMode;
uniform vec4 uTintColor;

uniform sampler2D uTexture;

out vec4 fragColor;

float sdRoundedBox(vec2 p, vec2 b, float r) {
  vec2 q = abs(p) - b + vec2(r);
  return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

float smootherstep(float t) {
  float c = clamp(t, 0.0, 1.0);
  return c * c * c * (c * (c * 6.0 - 15.0) + 10.0);
}

vec2 sampleCoord(vec2 uv) {
  return clamp(uv, vec2(0.002), vec2(0.998));
}

void main() {
  vec2 fragCoord = FlutterFragCoord().xy;
  vec2 safeSize = max(uSize, vec2(1.0));
  vec2 uv = fragCoord / safeSize;

  vec2 halfBox = safeSize * 0.5;
  vec2 centerPos = fragCoord - halfBox;
  float r = clamp(uCornerRadius, 1.0, min(halfBox.x, halfBox.y));
  float dist = sdRoundedBox(centerPos, halfBox, r);

  if (dist > 0.75) {
    fragColor = texture(uTexture, clamp(uv, vec2(0.001), vec2(0.999)));
    return;
  }

  float dpr = max(uDpr, 1.0);
  float bezel = clamp(min(halfBox.x, halfBox.y) * 0.72, 10.0 * dpr, 28.0 * dpr);
  float depth = max(0.0, -dist);
  float edgeT = clamp(1.0 - (depth / bezel), 0.0, 1.0);

  vec2 eps = vec2(dpr * 0.85, 0.0);
  float dx = sdRoundedBox(centerPos + eps.xy, halfBox, r) -
             sdRoundedBox(centerPos - eps.xy, halfBox, r);
  float dy = sdRoundedBox(centerPos + eps.yx, halfBox, r) -
             sdRoundedBox(centerPos - eps.yx, halfBox, r);
  vec2 grad = normalize(vec2(dx, dy) + vec2(1e-5));

  // iOS 27.3 continuous interior-to-bezel surface curvature for Snell's Law refract()
  float centerCurve = smoothstep(0.0, 1.0, length(centerPos / max(halfBox, vec2(1.0)))) * 0.24;
  float domeSlope = mix(centerCurve, 1.0, smootherstep(edgeT));
  float tilt = clamp(domeSlope * mix(0.68, 1.0, uInteractive), 0.0, 0.96);
  vec3 normal = normalize(vec3(grad * tilt, max(0.18, 1.0 - tilt * 0.56)));

  vec3 incident = vec3(0.0, 0.0, -1.0);
  float baseIor = mix(1.44, 1.52, uInteractive);
  float dispDelta = mix(0.016, 0.038, uInteractive) * smootherstep(edgeT);

  float opticalDepthPx = uRefraction * dpr * mix(1.0, 1.75, uInteractive);
  vec2 pxToUv = 1.0 / safeSize;

  // Real chromatic dispersion via per-wavelength Snell's Law rays
  vec3 rR = refract(incident, normal, 1.0 / (baseIor - dispDelta));
  vec3 rG = refract(incident, normal, 1.0 / baseIor);
  vec3 rB = refract(incident, normal, 1.0 / (baseIor + dispDelta));

  vec2 offR = (rR.xy / max(0.32, abs(rR.z))) * opticalDepthPx * pxToUv;
  vec2 offG = (rG.xy / max(0.32, abs(rG.z))) * opticalDepthPx * pxToUv;
  vec2 offB = (rB.xy / max(0.32, abs(rB.z))) * opticalDepthPx * pxToUv;

  float chR = texture(uTexture, sampleCoord(uv - offR)).r;
  float chG = texture(uTexture, sampleCoord(uv - offG)).g;
  float chB = texture(uTexture, sampleCoord(uv - offB)).b;
  vec3 refracted = vec3(chR, chG, chB);

  // Measure real underlying luminance to adapt glass density & specular highlights
  float bgLuma = dot(refracted, vec3(0.2126, 0.7152, 0.0722));
  float adaptiveLightness = mix(bgLuma, 1.0 - bgLuma * 0.65, uDarkMode);

  // Vibrancy saturation boost matching Apple iOS 27.3 Liquid Glass optics
  float vibrancy = mix(1.28, 1.68, uGlassStrength * (1.0 - uInteractive * 0.25));
  refracted = clamp(mix(vec3(bgLuma), refracted, vibrancy), 0.0, 1.0);

  // Adaptive milky ceramic rest vs clear crystal touch/transit melt
  vec3 restTint = mix(
    vec3(0.97, 0.985, 1.0),
    vec3(0.08, 0.11, 0.18),
    uDarkMode * 0.88
  );
  vec3 blendedTint = mix(restTint, uTintColor.rgb, clamp(uTintColor.a, 0.0, 0.85));

  float restMix = mix(0.28 * uGlassStrength, 0.05, uInteractive);
  // Boost readability tint slightly over very contrasting underlying regions
  restMix *= mix(0.88, 1.18, adaptiveLightness);
  vec3 col = mix(refracted, blendedTint, clamp(restMix, 0.02, 0.56));

  // Schlick Fresnel + wet-edge saturated backdrop catch
  float cosTheta = clamp(normal.z, 0.0, 1.0);
  float f0 = pow((baseIor - 1.0) / (baseIor + 1.0), 2.0);
  float schlick = f0 + (1.0 - f0) * pow(max(0.0001, 1.0 - cosTheta), 3.6);
  float rimFactor = exp(-(depth / dpr) * 0.42);

  // -60 deg directional light source for upper-left specular crescent
  float theta = atan(grad.y, grad.x);
  float specAlign = pow(max(0.0001, cos(theta + 1.0471975)), 2.2);
  float wetAlign = pow(max(0.0001, cos(theta - 2.0943951)), 1.6);

  vec3 saturatedWet = clamp(refracted * 1.65 + uTintColor.rgb * 0.25, 0.0, 1.0);
  float highlightStrength = mix(0.30, 0.72, uInteractive) * mix(1.0, 0.78, uDarkMode * 0.45);
  col += vec3(1.0) * (specAlign * rimFactor * highlightStrength);
  col += saturatedWet * (wetAlign * rimFactor * mix(0.16, 0.42, uInteractive));
  col += mix(vec3(1.0), saturatedWet, 0.45) * (schlick * mix(0.22, 0.48, uInteractive));

  float edgeAA = smoothstep(-0.75, 0.75, -dist);
  vec3 bgPassthrough = texture(uTexture, clamp(uv, vec2(0.001), vec2(0.999))).rgb;
  vec3 finalRgb = mix(bgPassthrough, clamp(col, 0.0, 1.0), edgeAA);
  fragColor = vec4(finalRgb, 1.0);
}
