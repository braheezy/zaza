// MMPX by Morgan McGuire and Mara Gagiu. See vendor/mmpx/LICENSE.
// Reference neighborhood and output quadrants (samples clamp at the frame edge):
//       P
//     A B C       J K
//   Q D E F R     L M
//     G H I
//       S

const std = @import("std");
const video = @import("libzaza").video;
pub const Frame = [video.height * 2][video.width * 2]video.Rgb;

fn at(frame: *const video.Frame, x: i32, y: i32) u24 {
    return @bitCast(frame[@intCast(std.math.clamp(y, 0, video.height - 1))][@intCast(std.math.clamp(x, 0, video.width - 1))]);
}

fn luma(pixel: u24) u16 {
    const rgb: video.Rgb = @bitCast(pixel);
    return @as(u16, rgb.red) + rgb.green + rgb.blue;
}

fn all_eq2(v: u24, a: u24, b: u24) bool {
    return v == a and v == b;
}
fn all_eq3(v: u24, a: u24, b: u24, c: u24) bool {
    return v == a and v == b and v == c;
}
fn all_eq4(v: u24, a: u24, b: u24, c: u24, d: u24) bool {
    return v == a and v == b and v == c and v == d;
}
fn any_eq3(v: u24, a: u24, b: u24, c: u24) bool {
    return v == a or v == b or v == c;
}
fn none_eq2(v: u24, a: u24, b: u24) bool {
    return v != a and v != b;
}
fn none_eq4(v: u24, a: u24, b: u24, c: u24, d: u24) bool {
    return v != a and v != b and v != c and v != d;
}

fn quad(frame: *const video.Frame, x: i32, y: i32) [4]u24 {
    const A = at(frame, x - 1, y - 1);
    const B = at(frame, x, y - 1);
    const C = at(frame, x + 1, y - 1);
    const D = at(frame, x - 1, y);
    const E = at(frame, x, y);
    const F = at(frame, x + 1, y);
    const G = at(frame, x - 1, y + 1);
    const H = at(frame, x, y + 1);
    const I = at(frame, x + 1, y + 1);
    if (all_eq4(E, A, B, C, D) and all_eq4(E, F, G, H, I)) return @splat(E);
    var J = E;
    var K = E;
    var L = E;
    var M = E;
    const P = at(frame, x, y - 2);
    const Q = at(frame, x - 2, y);
    const R = at(frame, x + 2, y);
    const S = at(frame, x, y + 2);
    const Bl = luma(B);
    const Dl = luma(D);
    const El = luma(E);
    const Fl = luma(F);
    const Hl = luma(H);
    // 1:1 slope rules
    if ((D == B and D != H and D != F) and (El >= Dl or E == A) and any_eq3(E, A, C, G) and ((El < Dl) or A != D or E != P or E != Q)) J = D;
    if ((B == F and B != D and B != H) and (El >= Bl or E == C) and any_eq3(E, A, C, I) and ((El < Bl) or C != B or E != P or E != R)) K = B;
    if ((H == D and H != F and H != B) and (El >= Hl or E == G) and any_eq3(E, A, G, I) and ((El < Hl) or G != H or E != S or E != Q)) L = H;
    if ((F == H and F != B and F != D) and (El >= Fl or E == I) and any_eq3(E, C, G, I) and ((El < Fl) or I != H or E != R or E != S)) M = F;

    // Intersection rules
    if ((E != F and all_eq4(E, C, I, D, Q) and all_eq2(F, B, H)) and (F != at(frame, x + 3, y))) {
        K = F;
        M = F;
    }
    if ((E != D and all_eq4(E, A, G, F, R) and all_eq2(D, B, H)) and (D != at(frame, x - 3, y))) {
        J = D;
        L = D;
    }
    if ((E != H and all_eq4(E, G, I, B, P) and all_eq2(H, D, F)) and (H != at(frame, x, y + 3))) {
        L = H;
        M = H;
    }
    if ((E != B and all_eq4(E, A, C, H, S) and all_eq2(B, D, F)) and (B != at(frame, x, y - 3))) {
        J = B;
        K = B;
    }
    if (Bl < El and all_eq4(E, G, H, I, S) and none_eq4(E, A, D, C, F)) {
        J = B;
        K = B;
    }
    if (Hl < El and all_eq4(E, A, B, C, P) and none_eq4(E, D, G, I, F)) {
        L = H;
        M = H;
    }
    if (Fl < El and all_eq4(E, A, D, G, Q) and none_eq4(E, B, C, I, H)) {
        K = F;
        M = F;
    }
    if (Dl < El and all_eq4(E, C, F, I, R) and none_eq4(E, B, A, G, H)) {
        J = D;
        L = D;
    }

    // 2:1 slope rules
    if (H != B) {
        if (H != A and H != E and H != C) {
            if (all_eq3(H, G, F, R) and none_eq2(H, D, at(frame, x + 2, y - 1))) L = M;
            if (all_eq3(H, I, D, Q) and none_eq2(H, F, at(frame, x - 2, y - 1))) M = L;
        }

        if (B != I and B != G and B != E) {
            if (all_eq3(B, A, F, R) and none_eq2(B, D, at(frame, x + 2, y + 1))) J = K;
            if (all_eq3(B, C, D, Q) and none_eq2(B, F, at(frame, x - 2, y + 1))) K = J;
        }
    }

    if (F != D) {
        if (D != I and D != E and D != C) {
            if (all_eq3(D, A, H, S) and none_eq2(D, B, at(frame, x + 1, y + 2))) J = L;
            if (all_eq3(D, G, B, P) and none_eq2(D, H, at(frame, x + 1, y - 2))) L = J;
        }

        if (F != E and F != A and F != G) {
            if (all_eq3(F, C, H, S) and none_eq2(F, B, at(frame, x - 1, y + 2))) K = M;
            if (all_eq3(F, I, B, P) and none_eq2(F, H, at(frame, x - 1, y - 2))) M = K;
        }
    }
    return .{ J, K, L, M };
}

pub fn magnify(frame: *const video.Frame, output: *Frame) void {
    for (0..video.height) |y| {
        for (0..video.width) |x| {
            const q = quad(frame, @intCast(x), @intCast(y));
            output[2 * y][2 * x] = @bitCast(q[0]);
            output[2 * y][2 * x + 1] = @bitCast(q[1]);
            output[2 * y + 1][2 * x] = @bitCast(q[2]);
            output[2 * y + 1][2 * x + 1] = @bitCast(q[3]);
        }
    }
}
