struct Vertex {
    @builtin(position) position: vec4<f32>,
    @location(1) @interpolate(flat) settings: u32,
    @location(0) uv: vec2<f32>,
}

@group(0) @binding(0) var framebuffer: texture_2d<f32>;

@vertex fn vertex_main(@builtin(vertex_index) index: u32, @builtin(instance_index) settings: u32) -> Vertex {
    var output: Vertex;
    output.settings = settings;
    output.uv = vec2<f32>(f32((index & 1u) * 2u), f32(index & 2u));
    output.position = vec4<f32>(output.uv * vec2<f32>(2.0, -2.0) + vec2<f32>(-1.0, 1.0), 0.0, 1.0);
    // Background draws use the same triangle, with a centered crop in texture space.
    if (settings >= 32u) {
        let coverage = f32((settings - 32u) / 2u) / 65535.0;
        let scale = select(vec2<f32>(coverage, 1.0), vec2<f32>(1.0, coverage), (settings & 1u) != 0u);
        output.uv = (output.uv - vec2<f32>(0.5)) * scale + vec2<f32>(0.5);
        output.settings = 0u;
    }
    return output;
}

// Catmull-Rom interpolation across the four nearest rows and columns.
fn cubicWeights(t: f32) -> vec4<f32> {
    let t2 = t * t;
    let t3 = t2 * t;
    return 0.5 * vec4<f32>(-t + 2.0*t2 - t3, 2.0 - 5.0*t2 + 3.0*t3,
                           t + 4.0*t2 - 3.0*t3, -t2 + t3);
}

fn sampleFrame(uv: vec2<f32>, bicubic: bool) -> vec4<f32> {
    let size = vec2<i32>(textureDimensions(framebuffer));
    let pixel = uv * vec2<f32>(size);
    let last = vec2<f32>(size) - vec2<f32>(1.0);
    if (!bicubic) {
        return textureLoad(framebuffer, vec2<i32>(clamp(pixel, vec2<f32>(0.0), last)), 0);
    }
    let center = pixel - vec2<f32>(0.5);
    let base = vec2<i32>(floor(center)) - vec2<i32>(1);
    let wx = cubicWeights(fract(center.x));
    let wy = cubicWeights(fract(center.y));
    var color = vec3<f32>(0.0);
    for (var y = 0; y < 4; y++) {
        for (var x = 0; x < 4; x++) {
            let coord = vec2<i32>(clamp(vec2<f32>(base + vec2<i32>(x, y)), vec2<f32>(0.0), last));
            color += textureLoad(framebuffer, coord, 0).rgb * wx[x] * wy[y];
        }
    }
    return vec4<f32>(clamp(color, vec3<f32>(0.0), vec3<f32>(1.0)), 1.0);
}

fn display(raw: vec4<f32>, profile: u32) -> vec4<f32> {
    // Artistic approximations in display RGB. Rows mix the LCD primaries.
    if (profile == 1u) {
        let c = pow(raw.rgb, vec3<f32>(1.35));
        let mixed = vec3<f32>(dot(c, vec3<f32>(0.78, 0.16, 0.06)),
                              dot(c, vec3<f32>(0.09, 0.83, 0.08)),
                              dot(c, vec3<f32>(0.10, 0.19, 0.71)));
        return vec4<f32>(vec3<f32>(0.085, 0.09, 0.075) + mixed * vec3<f32>(0.80, 0.79, 0.73), raw.a);
    }
    if (profile == 2u) {
        let c = pow(raw.rgb, vec3<f32>(1.10));
        let mixed = vec3<f32>(dot(c, vec3<f32>(0.94, 0.04, 0.02)),
                              dot(c, vec3<f32>(0.03, 0.93, 0.04)),
                              dot(c, vec3<f32>(0.02, 0.06, 0.92)));
        return vec4<f32>(0.015 + mixed * vec3<f32>(0.965, 0.97, 0.985), raw.a);
    }
    return raw;
}

// Integral of a repeating gap covering the final fifth of each LCD cell.
fn gapIntegral(p: vec2<f32>) -> vec2<f32> {
    return floor(p) * 0.2 + max(fract(p) - 0.8, vec2<f32>(0.0));
}

@fragment fn fragment_main(input: Vertex) -> @location(0) vec4<f32> {
    let raw = sampleFrame(input.uv, (input.settings & 4u) != 0u);
    let color = display(raw, input.settings & 3u);
    // The LCD lattice follows the original GBA cells, including when sampling the 2x MMPX texture.
    let pixel = input.uv * vec2<f32>(240.0, 160.0);
    let footprint = fwidth(pixel);
    // Mach currently lowers WGSL right shifts to left shifts on Metal.
    let strength = input.settings / 8u;
    if (strength == 0u || max(footprint.x, footprint.y) >= 1.0) { return color; }

    let cell = fract(pixel);
    let gap = clamp((gapIntegral(cell + 0.5 * footprint) - gapIntegral(cell - 0.5 * footprint)) / footprint,
                    vec2<f32>(0.0), vec2<f32>(1.0));
    let coverage = gap.x + gap.y - gap.x * gap.y;
    let fade = min(1.0, 1.0 / max(footprint.x, footprint.y) - 1.0);
    return vec4<f32>(color.rgb * (1.0 - 0.35 * f32(strength) * fade * coverage), color.a);
}
