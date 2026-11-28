struct Vertex {
    @builtin(position) position: vec4<f32>,
    @location(1) @interpolate(flat) profile: u32,
    @location(0) uv: vec2<f32>,
}

@group(0) @binding(0) var framebuffer: texture_2d<f32>;

@vertex fn vertex_main(@builtin(vertex_index) index: u32, @builtin(instance_index) profile: u32) -> Vertex {
    var output: Vertex;
    output.profile = profile;
    output.uv = vec2<f32>(f32((index & 1u) * 2u), f32(index & 2u));
    output.position = vec4<f32>(output.uv * vec2<f32>(2.0, -2.0) + vec2<f32>(-1.0, 1.0), 0.0, 1.0);
    return output;
}

@fragment fn fragment_main(input: Vertex) -> @location(0) vec4<f32> {
    let size = textureDimensions(framebuffer);
    let texel = vec2<i32>(input.uv * vec2<f32>(size));
    let raw = textureLoad(framebuffer, texel, 0);
    // Artistic approximations in display RGB. Rows mix the LCD primaries.
    if (input.profile == 1u) {
        let c = pow(raw.rgb, vec3<f32>(1.35));
        let mixed = vec3<f32>(dot(c, vec3<f32>(0.78, 0.16, 0.06)),
                              dot(c, vec3<f32>(0.09, 0.83, 0.08)),
                              dot(c, vec3<f32>(0.10, 0.19, 0.71)));
        return vec4<f32>(vec3<f32>(0.085, 0.09, 0.075) + mixed * vec3<f32>(0.80, 0.79, 0.73), raw.a);
    }
    if (input.profile == 2u) {
        let c = pow(raw.rgb, vec3<f32>(1.10));
        let mixed = vec3<f32>(dot(c, vec3<f32>(0.94, 0.04, 0.02)),
                              dot(c, vec3<f32>(0.03, 0.93, 0.04)),
                              dot(c, vec3<f32>(0.02, 0.06, 0.92)));
        return vec4<f32>(0.015 + mixed * vec3<f32>(0.965, 0.97, 0.985), raw.a);
    }
    return raw;
}
