/// The Metal source of the stage. SwiftPM does not compile `.metal` files for
/// an executable target, so it is compiled once when the stage starts.
///
/// Colours are premultiplied. Light is written with less alpha than colour,
/// which the window server adds to the desktop behind the window. It skips a
/// pixel without any alpha, light or not, so light always carries a little.
enum StageShader {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Vertex { float2 position; float2 uv; float2 local; float2 extra; float4 color; };
    struct View { float2 origin; float2 size; float pixel; float time; };
    struct Draw {
        float4 rimLeft; float4 rimRight; float4 a; float4 b;
        float2 clip; uint kind; float opacity;
    };
    struct Varying {
        float4 position [[position]];
        float2 stage; float2 uv; float2 local; float2 extra; float4 color;
    };

    static float hash(float2 p) {
        float3 q = fract(float3(p.xyx) * 0.1031);
        q += dot(q, q.yzx + 33.33);
        return fract((q.x + q.y) * q.z);
    }
    static float noise(float2 p) {
        float2 i = floor(p), f = fract(p);
        f = f * f * (3.0 - 2.0 * f);
        return mix(mix(hash(i), hash(i + float2(1, 0)), f.x),
                   mix(hash(i + float2(0, 1)), hash(i + float2(1, 1)), f.x), f.y);
    }

    static float4 shown(float4 c) {
        float most = max3(c.r, c.g, c.b);
        return float4(c.rgb, max(c.a, step(0.5 / 255.0, most) / 255.0));
    }

    vertex Varying stage_vertex(uint id [[vertex_id]],
                                const device Vertex *vertices [[buffer(0)]],
                                constant View &view [[buffer(1)]]) {
        Vertex v = vertices[id];
        Varying o;
        o.position = float4((v.position - view.origin) / view.size * 2.0 - 1.0, 0, 1);
        o.stage = v.position; o.uv = v.uv; o.local = v.local; o.extra = v.extra; o.color = v.color;
        return o;
    }

    constexpr sampler smooth_sampler(filter::linear, mip_filter::linear, address::clamp_to_zero);

    /// The shape of a picture, far out of focus. A small mipmap has few pixels, and
    /// straight lines between them show as steps, so this draws a curve (B-spline).
    static float blurred(texture2d<float> t, float2 uv, uint mip) {
        float2 size = float2(t.get_width(mip), t.get_height(mip));
        float2 p = uv * size - 0.5, f = fract(p), at = p - f + 0.5;
        float2 w0 = (1.0 - f) * (1.0 - f) * (1.0 - f) / 6.0, w3 = f * f * f / 6.0;
        float2 w1 = (4.0 - 6.0 * f * f + 3.0 * f * f * f) / 6.0;
        float2 near = w0 + w1, far = 1.0 - near;
        float2 a = (at - 1.0 + w1 / near) / size, b = (at + 1.0 + w3 / far) / size;
        level mipmap = level(float(mip));
        return mix(mix(t.sample(smooth_sampler, b, mipmap).a,
                       t.sample(smooth_sampler, float2(a.x, b.y), mipmap).a, near.x),
                   mix(t.sample(smooth_sampler, float2(b.x, a.y), mipmap).a,
                       t.sample(smooth_sampler, a, mipmap).a, near.x), near.y);
    }

    /// A felt disc with a pupil, and lids that take the disc away so the fur
    /// underneath shows. `a`: pupil offset, how open, how happy. `b`: size of
    /// the disc and the pupil.
    static float4 eye(Varying v, constant Draw &d, texture2d<float> white, texture2d<float> pupil) {
        const float radius = 90.5;
        float2 p = v.local;
        float2 w = p / (191.0 * d.b.x);
        float4 c = white.sample(smooth_sampler, float2(w.x, -w.y) + 0.5, bias(-0.5));
        float2 q = (p - d.a.xy) / d.b.y;
        float4 k = pupil.sample(smooth_sampler, float2(q.x / 93.0, -q.y / 96.0) + 0.5, bias(-0.5)) * c.a;
        c = k + c * (1.0 - k.a);

        float open = d.a.z, happy = d.a.w;
        float x = clamp(p.x / radius, -1.0, 1.0);
        float bow = 1.0 - x * x;
        // Closed, the lids meet in a bowl when she blinks and in an arch when she smiles.
        float seam = radius * mix(-0.24 - 0.26 * bow, -0.30 + 0.52 * bow, happy);
        float slope = 2.0 * x * mix(0.26, -0.52, happy);
        float early = smoothstep(0.0, 0.4, open);
        float upper = mix(seam, radius * 1.2, mix(open, early, happy));
        float lower = mix(seam, -radius * 1.2, mix(early, open, happy));
        float aa = max(fwidth(p.y), 0.001);
        c *= smoothstep(-aa, aa, upper - p.y) * smoothstep(-aa, aa, p.y - lower);
        // The lid throws a little shade on the eye.
        float shut = 1.0 - smoothstep(0.55, 0.98, open);
        c.rgb *= 1.0 - 0.32 * shut * exp(-max(mix(upper - p.y, p.y - lower, happy), 0.0) / 16.0);

        // The stitched line runs along the lid that moves: the upper one when she
        // blinks, the lower one when she smiles.
        float reach = saturate((0.95 - abs(p.x / radius)) / 0.22);
        float thick = mix(5.0, 8.2, happy) * sqrt(reach);
        float fuzz = (noise(p * 0.55) - 0.5) * 2.0;
        float even = 1.0 / sqrt(1.0 + slope * slope);
        float line = mix(smoothstep(aa, -aa, abs(p.y - upper) * even - thick + fuzz),
                         smoothstep(aa, -aa, abs(p.y - lower) * even - thick + fuzz), happy);
        line *= step(0.001, reach) * shut;
        return float4(float3(0.075, 0.07, 0.065) * line, line) + c * (1.0 - line);
    }

    /// The stitched smile. `a`: half its width, how deep it hangs, half its thickness.
    static float4 smile(Varying v, constant Draw &d) {
        float2 p = v.local;
        float half_width = d.a.x, depth = d.a.y;
        float x = clamp(p.x, -half_width, half_width);
        float t = x / half_width;
        float y = depth * (0.5 - (1.0 - t * t));
        float slope = 2.0 * depth * t / half_width;
        float off = abs(p.x) <= half_width ? abs(p.y - y) / sqrt(1.0 + slope * slope)
                                            : length(p - float2(x, y));
        float aa = max(fwidth(p.y), 0.001);
        float fuzz = (noise(p * 0.6) - 0.5) * 1.8;
        float line = smoothstep(aa, -aa, off - d.a.z + fuzz);
        return float4(float3(0.075, 0.07, 0.065) * line, line);
    }

    fragment float4 stage_fragment(Varying v [[stage_in]],
                                   constant Draw &d [[buffer(0)]],
                                   constant View &view [[buffer(1)]],
                                   texture2d<float> first [[texture(0)]],
                                   texture2d<float> second [[texture(1)]]) {
        float4 c;
        if (d.kind == 0) {
            c = first.sample(smooth_sampler, v.uv, bias(-0.6));
            if (d.a.y > 0.0) {
                float around = first.sample(smooth_sampler, v.uv, level(d.a.x)).a;
                float rim = pow(saturate(1.45 * (1.0 - around)), 1.7);
                float side = smoothstep(-0.5, 0.5, v.local.x / d.a.z);
                float4 light = mix(d.rimLeft, d.rimRight, side);
                c.rgb += light.rgb * light.a * rim * (c.a - c.rgb * 0.55);
                c.rgb = min(c.rgb, float3(c.a));
            }
        } else if (d.kind == 1) {
            c = eye(v, d, first, second);
        } else if (d.kind == 2) {
            c = smile(v, d);
        } else if (d.kind == 3) {
            // extra.x softens the letters, extra.y is how solid they are.
            float a = first.sample(smooth_sampler, v.uv, bias(v.extra.x)).r * v.color.a;
            c = float4(v.color.rgb * a, a * v.extra.y);
        } else {
            c = float4(0, 0, 0, blurred(first, v.uv, uint(d.a.x)));
        }
        float above = v.stage.y - d.clip.x;
        c *= saturate(above / view.pixel + 0.5) * d.opacity;
        c.rgb *= 1.0 - d.clip.y * exp(-max(above, 0.0) / 14.0);
        return shown(c);
    }

    struct Light {
        float2 origin; float2 size; float2 center; float2 ring_center;
        float height; float time; float bloom; float flash;
        float ring; float ring_light; float dim; float solid;
    };
    struct Screen { float4 position [[position]]; float2 uv; };

    vertex Screen light_vertex(uint id [[vertex_id]]) {
        float2 p = float2((id << 1) & 2, id & 2);
        Screen o;
        o.position = float4(p * 2.0 - 1.0, 0, 1);
        o.uv = p;
        return o;
    }

    /// The app's own light (SPEC 6.2): blue, violet, pink, orange.
    static float3 tone(float x) {
        const float3 a = float3(0.310, 0.549, 1.000), b = float3(0.702, 0.420, 1.000);
        const float3 c = float3(1.000, 0.435, 0.694), d = float3(1.000, 0.702, 0.361);
        x = saturate(x) * 3.0;
        return x < 1.0 ? mix(a, b, smoothstep(0.0, 1.0, x))
             : x < 2.0 ? mix(b, c, smoothstep(0.0, 1.0, x - 1.0))
                       : mix(c, d, smoothstep(0.0, 1.0, x - 2.0));
    }

    fragment float4 light_fragment(Screen v [[stage_in]], constant Light &l [[buffer(0)]]) {
        float2 stage = l.origin + v.uv * l.size;
        float2 p = (stage - l.center) / l.height;
        float3 rgb = float3(0);

        float lit = l.bloom + l.flash;
        if (lit > 0.001) {
            // A low, wide light that lies on the bottom edge, with soft rays.
            float drift = noise(float2(p.x * 2.6 + l.time * 0.30, p.y * 2.0 - l.time * 0.45));
            float3 hue = tone(0.44 + p.x * 0.95 + (drift - 0.5) * 0.42);
            float r = length(p * float2(0.40, 1.0));
            float grow = mix(0.45, 1.0, saturate(l.bloom)) + 0.25 * l.flash;
            float core = exp(-pow(r / (0.085 * grow), 2.0));
            float halo = exp(-pow(r / (0.235 * grow), 1.25));
            float turn = atan2(p.x, p.y + 0.10);
            float ray = 0.70 + 0.62 * noise(float2(turn * 5.5 + 9.0, l.time * 0.55));
            rgb = hue * halo * ray * 0.95 + mix(hue, float3(1), 0.80) * core * 0.95;
            rgb *= l.bloom * 1.05 + l.flash * 1.5;
        }

        if (l.ring_light > 0.001) {
            // One ring that opens like a lens: each colour bends a little differently.
            float2 q = (stage - l.ring_center) / l.height;
            float d = length(q), turn = atan2(q.y, q.x);
            float width = 0.012 + 0.052 * l.ring;
            float3 at = l.ring + float3(0.016, 0.0, -0.016) * (0.5 + 1.5 * l.ring);
            float3 band = exp(-pow((d - at) / width, 2.0));
            band += 0.22 * exp(-pow((d - at * 0.80) / (width * 1.7), 2.0));
            float3 film = 0.5 + 0.5 * cos(6.2831 * (turn / 6.2831 * 2.0 + d * 1.6 + float3(0.0, 0.33, 0.67)));
            // By direction and not by angle: an angle has a seam on the left.
            float shimmer = 0.62 + 0.76 * noise(q / max(d, 0.0001) * 2.6 + float2(20.0, l.ring * 5.0));
            rgb += band * mix(float3(1), film, 0.46) * l.ring_light * shimmer;
            // The inside of the lens keeps a breath of colour.
            rgb += tone(0.5 + q.x * 1.2) * smoothstep(l.ring, l.ring * 0.2, d) * l.ring_light * 0.16;
        }

        rgb += (hash(v.position.xy) - 0.5) * 1.6 / 255.0 * step(0.001, max3(rgb.r, rgb.g, rgb.b));
        rgb = max(rgb, 0.0);
        return shown(float4(rgb, max(l.dim, saturate(max3(rgb.r, rgb.g, rgb.b)) * l.solid)));
    }
    """
}
