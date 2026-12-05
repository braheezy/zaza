// MMPX by Morgan McGuire and Mara Gagiu. See vendor/mmpx/LICENSE.
// Reference neighborhood and output quadrants (samples clamp at the frame edge):
//       P
//     A B C       J K
//   Q D E F R     L M
//     G H I
//       S

@group(0) @binding(0) var source: texture_2d<f32>;
@group(0) @binding(1) var output: texture_storage_2d<rgba8unorm, write>;

fn at(p: vec2<i32>, dx: i32, dy: i32) -> vec4<f32> {
    let last = vec2<f32>(textureDimensions(source)) - vec2<f32>(1.0);
    return textureLoad(source, vec2<i32>(clamp(vec2<f32>(p + vec2<i32>(dx, dy)), vec2<f32>(0.0), last)), 0);
}

fn luma(pixel: vec4<f32>) -> f32 {
    // All GBA pixels are opaque. Integer channel sums preserve reference luma ties.
    return dot(round(pixel.rgb * 255.0), vec3<f32>(1.0));
}

fn same(a: vec4<f32>, b: vec4<f32>) -> bool { return all(a == b); }
fn all_eq2(v: vec4<f32>, a: vec4<f32>, b: vec4<f32>) -> bool {
    return same(v, a) && same(v, b);
}
fn all_eq3(v: vec4<f32>, a: vec4<f32>, b: vec4<f32>, c: vec4<f32>) -> bool {
    return same(v, a) && same(v, b) && same(v, c);
}
fn all_eq4(v: vec4<f32>, a: vec4<f32>, b: vec4<f32>, c: vec4<f32>, d: vec4<f32>) -> bool {
    return same(v, a) && same(v, b) && same(v, c) && same(v, d);
}
fn any_eq3(v: vec4<f32>, a: vec4<f32>, b: vec4<f32>, c: vec4<f32>) -> bool {
    return same(v, a) || same(v, b) || same(v, c);
}
fn none_eq2(v: vec4<f32>, a: vec4<f32>, b: vec4<f32>) -> bool {
    return !same(v, a) && !same(v, b);
}
fn none_eq4(v: vec4<f32>, a: vec4<f32>, b: vec4<f32>, c: vec4<f32>, d: vec4<f32>) -> bool {
    return !same(v, a) && !same(v, b) && !same(v, c) && !same(v, d);
}

@compute @workgroup_size(8, 8, 1) fn magnify(@builtin(global_invocation_id) id: vec3<u32>) {
    let p = vec2<i32>(id.xy);
    let A = at(p, -1, -1);
    let B = at(p, 0, -1);
    let C = at(p, 1, -1);
    let D = at(p, -1, 0);
    let E = at(p, 0, 0);
    let F = at(p, 1, 0);
    let G = at(p, -1, 1);
    let H = at(p, 0, 1);
    let I = at(p, 1, 1);
    var J = E;
    var K = E;
    var L = E;
    var M = E;
    if (!(all_eq4(E, A, B, C, D) && all_eq4(E, F, G, H, I))) {
        let P = at(p, 0, -2);
        let Q = at(p, -2, 0);
        let R = at(p, 2, 0);
        let S = at(p, 0, 2);
        let Bl = luma(B);
        let Dl = luma(D);
        let El = luma(E);
        let Fl = luma(F);
        let Hl = luma(H);
        // 1:1 slope rules
        if ((same(D, B) && !same(D, H) && !same(D, F)) && (El >= Dl || same(E, A)) && any_eq3(E, A, C, G) && ((El < Dl) || !same(A, D) || !same(E, P) || !same(E, Q))) {
            J = D;
        }
        if ((same(B, F) && !same(B, D) && !same(B, H)) && (El >= Bl || same(E, C)) && any_eq3(E, A, C, I) && ((El < Bl) || !same(C, B) || !same(E, P) || !same(E, R))) {
            K = B;
        }
        if ((same(H, D) && !same(H, F) && !same(H, B)) && (El >= Hl || same(E, G)) && any_eq3(E, A, G, I) && ((El < Hl) || !same(G, H) || !same(E, S) || !same(E, Q))) {
            L = H;
        }
        if ((same(F, H) && !same(F, B) && !same(F, D)) && (El >= Fl || same(E, I)) && any_eq3(E, C, G, I) && ((El < Fl) || !same(I, H) || !same(E, R) || !same(E, S))) {
            M = F;
        }

        // Intersection rules
        if ((!same(E, F) && all_eq4(E, C, I, D, Q) && all_eq2(F, B, H)) && (!same(F, at(p, 3, 0)))) {
            K = F;
            M = F;
        }
        if ((!same(E, D) && all_eq4(E, A, G, F, R) && all_eq2(D, B, H)) && (!same(D, at(p, -3, 0)))) {
            J = D;
            L = D;
        }
        if ((!same(E, H) && all_eq4(E, G, I, B, P) && all_eq2(H, D, F)) && (!same(H, at(p, 0, 3)))) {
            L = H;
            M = H;
        }
        if ((!same(E, B) && all_eq4(E, A, C, H, S) && all_eq2(B, D, F)) && (!same(B, at(p, 0, -3)))) {
            J = B;
            K = B;
        }
        if (Bl < El && all_eq4(E, G, H, I, S) && none_eq4(E, A, D, C, F)) {
            J = B;
            K = B;
        }
        if (Hl < El && all_eq4(E, A, B, C, P) && none_eq4(E, D, G, I, F)) {
            L = H;
            M = H;
        }
        if (Fl < El && all_eq4(E, A, D, G, Q) && none_eq4(E, B, C, I, H)) {
            K = F;
            M = F;
        }
        if (Dl < El && all_eq4(E, C, F, I, R) && none_eq4(E, B, A, G, H)) {
            J = D;
            L = D;
        }

        // 2:1 slope rules
        if (!same(H, B)) {
            if (!same(H, A) && !same(H, E) && !same(H, C)) {
                if (all_eq3(H, G, F, R) && none_eq2(H, D, at(p, 2, -1))) {
                    L = M;
                }
                if (all_eq3(H, I, D, Q) && none_eq2(H, F, at(p, -2, -1))) {
                    M = L;
                }
            }

            if (!same(B, I) && !same(B, G) && !same(B, E)) {
                if (all_eq3(B, A, F, R) && none_eq2(B, D, at(p, 2, 1))) {
                    J = K;
                }
                if (all_eq3(B, C, D, Q) && none_eq2(B, F, at(p, -2, 1))) {
                    K = J;
                }
            }
        }

        if (!same(F, D)) {
            if (!same(D, I) && !same(D, E) && !same(D, C)) {
                if (all_eq3(D, A, H, S) && none_eq2(D, B, at(p, 1, 2))) {
                    J = L;
                }
                if (all_eq3(D, G, B, P) && none_eq2(D, H, at(p, 1, -2))) {
                    L = J;
                }
            }

            if (!same(F, E) && !same(F, A) && !same(F, G)) {
                if (all_eq3(F, C, H, S) && none_eq2(F, B, at(p, -1, 2))) {
                    K = M;
                }
                if (all_eq3(F, I, B, P) && none_eq2(F, H, at(p, -1, -2))) {
                    M = K;
                }
            }
        }
    }
    let dst = p * 2;
    textureStore(output, dst, J);
    textureStore(output, dst + vec2<i32>(1, 0), K);
    textureStore(output, dst + vec2<i32>(0, 1), L);
    textureStore(output, dst + vec2<i32>(1, 1), M);
}
