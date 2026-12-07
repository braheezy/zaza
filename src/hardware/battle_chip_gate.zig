//! Battle Chip, Progress Chip and Beast Link Gates, child 1 on the multiplayer serial bus.
//! Protocol reference: https://shonumi.github.io/dandocs.html (Battle Chip Gate).
const Gate = @This();
pub const Kind = enum(u16) {
    original = 0xffc6,
    progress = 0xffc7,
    beast = 0xffc4,
    beast_international = 0xff00,

    pub fn beastForRom(rom: []const u8) Kind {
        if (rom.len <= 0xaf) return .beast;
        return switch (rom[0xaf]) {
            'E', 'P' => .beast_international,
            else => .beast,
        };
    }

    pub fn command(kind: Kind) []const u8 {
        return switch (kind) {
            .original => "battle-chip",
            .progress => "progress-chip",
            .beast, .beast_international => "beast-chip",
        };
    }
};
pub const Selection = struct { kind: Kind, id: u16 };
kind: Kind = .original,
chip: u16 = 0,
phase: enum(u8) { standby, header, blank1, blank2, seed1, seed2, chip_id, tail1, tail2, end } = .standby,
seed_up: u8 = 0xfe,
seed_down: u16 = 0xfffe,
command: u16 = 0,

pub fn exchange(gate: *Gate) u16 {
    // Battle Network 5 also sends payload words such as 0xa9b8 during battles.
    // Only the handshake commands return the Gate to standby.
    switch (gate.command) {
        0xa380, 0xa390, 0xa3a0, 0xa3b0, 0xa3c0, 0xa3d0, 0xa6c0 => if (gate.phase != .header) {
            gate.phase = .standby;
        },
        else => {},
    }
    const reply: u16 = switch (gate.phase) {
        .standby, .header, .end => @intFromEnum(gate.kind),
        .blank1, .blank2 => 0xffff,
        .seed1 => gate.seed_up,
        .seed2 => gate.seed_down,
        .chip_id => gate.chip,
        .tail1, .tail2 => 0,
    };
    switch (gate.phase) {
        .standby => if (gate.command == 0x8fff) {
            gate.phase = .header;
        },
        .end => gate.phase = .header,
        else => {
            if (gate.phase == .seed1) gate.seed_up +%= 3;
            if (gate.phase == .seed2) gate.seed_down = (gate.seed_down -% 3) | 0xfc00;
            gate.phase = @enumFromInt(@intFromEnum(gate.phase) + 1);
        },
    }
    return reply;
}
