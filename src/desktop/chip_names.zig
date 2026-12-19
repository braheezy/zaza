const Gate = @import("libzaza").BattleChipGate;

pub fn list(kind: Gate.Kind) []const u8 {
    return switch (kind) {
        .original => @embedFile("battle_chip_names.txt"),
        .progress => @embedFile("progress_chip_names.txt"),
        .beast, .beast_international => @embedFile("beast_chip_names.txt"),
    };
}
