//! Effective desktop playback mix.
filter: Filter = .off,
volume: u8 = 30,
muted: bool = false,
muted_channels: u6 = 0,

pub const Filter = enum(u8) { off, light, strong };
