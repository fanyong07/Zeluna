#include <flutter/runtime_effect.glsl>

uniform vec2 uSize;
uniform float uTime;
uniform float uPixel;
uniform sampler2D uContours;
out vec4 fragColor;

float gaussian(float x) {
    return exp(-0.5 * x * x);
}

float coverage(float d) {
    return clamp(0.5 + d / uPixel, 0.0, 1.0);
}

void main() {
    // The data texture describes the six Instrument Serif outlines, not
    // animation frames. Read in local coordinates at the current window size.
    vec2 uv = FlutterFragCoord().xy / uSize;
    vec3 map = texture(uContours, uv).rgb * 255.0;
    // R stores signed distance, with finer precision near the edge.
    float d = map.r - 128.0;
    float r = min(abs(d), 64.0) / 16.0 + max(abs(d) - 64.0, 0.0) / 1.75;
    float fill = coverage(sign(d) * r);
    // B stores the glyph index in bands of 42 and the projected position
    // within it. G follows each branch of the contour around the serifs.
    float glyph = floor(map.b / 42.0);
    float front = clamp((map.b - 42.0 * glyph - 1.0) / 39.0, 0.0, 1.0);
    float show = smoothstep(0.0, 0.19, uTime - 0.047 * glyph);
    float local = (uTime - 0.095 - 0.143 * glyph) / 0.493;
    float t = local - map.g / 255.0;
    float solid = smoothstep(0.21, 0.99, local - 0.40 * front);
    vec3 face = mix(vec3(33.06, 36.86, 43.0), vec3(243.0), solid) * fill;
    float rim = (0.8 + 0.2 * front) * coverage(1.04 - r) * (1.0 - solid) * 114.0;
    float ray = gaussian((t - 0.045) / 0.135);
    float glint = gaussian(t / 0.037);
    float weight = 1.0 - smoothstep(1.0, 1.21, local);
    float edge = coverage(1.15 + 1.3 * ray - r) * (115.0 * ray + 120.0 * glint)
               + coverage(1.05 - r) * 146.0 * gaussian(t / 0.084);
    float halo = gaussian(r / 3.9) * (61.0 * ray + 59.0 * glint)
               + gaussian(r / 11.0) * (26.0 * ray + 34.0 * glint);
    vec3 silver = face + vec3(0.89, 0.95, 1.0) * rim
                + weight * (vec3(edge) + vec3(0.68, 0.84, 1.0) * halo);
    fragColor = vec4(clamp(silver * (show / 255.0), 0.0, 1.0), 1.0);
}
