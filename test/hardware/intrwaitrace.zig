const std = @import("std");
const gba = @import("gba");
const ui = @import("common.zig");

export var header linksection(".gbaheader") = gba.Header.init("INTRWAITRACE", "ZIWR", "00", 0);

const io = 0x0400_0000;
const phase_count = 192;
const row_width = 24;

const Capture = extern struct {
    non_target: u32 = 0,
    target: u32 = 0,
    elapsed: u32 = 0,
    first_target_lr: u32 = 0,

    fn marker(self: Capture) u8 {
        if (self.non_target != 1 or self.elapsed == 0) return '?';
        return switch (self.target) {
            1 => '.',
            2 => 'X',
            else => '?',
        };
    }
};

const Results = extern struct {
    magic: u32 = 0,
    inconsistent: u32 = 0,
    invalid: u32 = 0,
    trials: [phase_count]Capture = @splat(.{}),
};

export var intr_wait_race_capture: Capture = .{};
export var intr_wait_race_results: Results = .{};
extern fn intrWaitRaceTrial(non_target: u32, target: u32) void;
extern fn intrWaitRaceIrq() void;

fn trial(phase: usize) Capture {
    ui.reg(u16, io + 0x208).* = 0;
    ui.reg(u16, io + 0x200).* = 0;
    ui.reg(u32, io + 0x100).* = 0;
    ui.reg(u32, io + 0x104).* = 0;
    ui.reg(u16, io + 0x202).* = 0x3fff;
    ui.reg(u16, 0x0300_7ff8).* = 0;
    const capture: *volatile Capture = &intr_wait_race_capture;
    capture.* = .{};
    ui.reg(u16, io + 0x200).* = 0x18;
    ui.reg(u16, io + 0x208).* = 1;
    const first = 0x00c0_0000 | (0x10000 - 512);
    const second = 0x00c0_0000 | (0x10000 - 512 - @as(u32, @intCast(phase)));
    intrWaitRaceTrial(first, second);
    ui.reg(u16, io + 0x200).* = 0;
    ui.reg(u16, io + 0x202).* = 0x3fff;
    return capture.*;
}

pub export fn main() void {
    ui.start("INTRWAIT RACE RUN");
    ui.reg(u16, io + 0x84).* = 0;
    ui.reg(u32, 0x0300_7ffc).* = @intFromPtr(&intrWaitRaceIrq);
    const results: *volatile Results = &intr_wait_race_results;
    var inconsistent: u32 = 0;
    var invalid: u32 = 0;
    for (0..3) |repeat| {
        for (0..phase_count) |phase| {
            const reading = trial(phase);
            if (reading.marker() == '?') invalid += 1;
            if (repeat == 0) {
                results.trials[phase] = reading;
            } else if (!std.meta.eql(results.trials[phase], reading)) {
                inconsistent += 1;
            }
        }
    }
    results.inconsistent = inconsistent;
    results.invalid = invalid;
    results.magic = 0x43525749; // IWRC
    ui.start("INTRWAIT DONE");
    ui.line(0, "INTRWAIT DONE D{d} E{d}", .{ inconsistent, invalid });
    for (0..phase_count / row_width) |row| {
        var markers: [row_width]u8 = undefined;
        for (&markers, 0..) |*marker, i| {
            marker.* = results.trials[row * row_width + i].marker();
        }
        ui.line(@intCast(row + 1), "{d:0>3} {s}", .{ row * row_width, &markers });
    }
    ui.line(9, "X=RETRY T0 {d} T191 {d}", .{ results.trials[0].elapsed, results.trials[phase_count - 1].elapsed });
    ui.finish();
}
