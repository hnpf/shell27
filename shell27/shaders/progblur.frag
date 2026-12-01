#version 440
// Variable-radius progressive blur (macOS / iOS toolbar scroll-under effect).
// Build from shell27/: /usr/lib/qt6/bin/qsb --qt6 -o shaders/progblur.frag.qsb shaders/progblur.frag
layout(location = 0) in vec2 qt_TexCoord0;
layout(location = 0) out vec4 fragColor;

layout(std140, binding = 0) uniform buf {
    mat4 qt_Matrix;
    float qt_Opacity;
    vec2 texelSize;
    float heightFrac;
    float maxRadius;
    vec4 bgColor;
    float tintStart;
    float solidTop;
};

layout(binding = 1) uniform sampler2D source;

void main()
{
    float y = qt_TexCoord0.y;
    vec2 uv = vec2(qt_TexCoord0.x, y * heightFrac);

    // Smoothly ramp blur radius from 0px at the bottom edge (y = 1.0) to maxRadius at the top.
    float t = clamp(1.0 - y, 0.0, 1.0);
    float curve = t * t * (3.0 - 2.0 * t);
    float radius = maxRadius * pow(curve, 1.45);

    vec4 col;
    if (radius < 0.25) {
        col = texture(source, uv);
    } else {
        const int SAMPLES = 36;
        const float GOLDEN_ANGLE = 2.39996323;
        vec4 acc = vec4(0.0);
        float wsum = 0.0;
        vec2 halfTexel = texelSize * 0.5;
        for (int i = 0; i < SAMPLES; ++i) {
            float fi = float(i) + 0.5;
            float rNorm = sqrt(fi / float(SAMPLES));
            float theta = fi * GOLDEN_ANGLE;
            vec2 off = vec2(cos(theta), sin(theta)) * (rNorm * radius) * texelSize;
            vec2 suv = clamp(uv + off, halfTexel, vec2(1.0) - halfTexel);
            float w = exp(-1.8 * rNorm * rNorm);
            acc += texture(source, suv) * w;
            wsum += w;
        }
        col = acc / wsum;
    }

    // Composite premultiplied blurred content over opaque bgColor so sharp items underneath never show through.
    vec3 compositedRgb = col.rgb + bgColor.rgb * (1.0 - col.a);

    // Gentle tint ramp in the upper toolbar zone, melting smoothly into bgColor at the very top.
    float tintT = smoothstep(tintStart, solidTop, y);
    vec3 finalRgb = mix(compositedRgb, bgColor.rgb, tintT * 0.90);

    fragColor = vec4(finalRgb, 1.0) * qt_Opacity;
}
