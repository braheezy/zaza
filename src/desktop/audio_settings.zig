//! Effective desktop playback mix.
latency: Latency = .balanced,
filter: Filter = .off,
volume: u8 = 30,
muted: bool = false,
muted_channels: u6 = 0,

pub const Filter = enum(u8) { off, light, strong };

pub const Latency = enum(u8) {
    balanced,
    low,
    high,

    pub fn samples(self: Latency) u32 {
        // At 32,768 Hz these thresholds take three, two and four batches.
        return switch (self) {
            .balanced => 1100,
            .low => 800,
            .high => 1800,
        };
    }
};
