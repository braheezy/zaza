//! Homebrew test cartridge. Copies KEYINPUT bits into EWRAM and displays
//! a backdrop color driven by the pressed buttons.
const std = @import("std");

pub const rom = blk: {
    var bytes: [0x100]u8 = @splat(0);
    std.mem.writeInt(u32, bytes[0..4], 0xea00002e, .little); // b 0xc0
    @memcpy(bytes[0xa0..0xac], "AUTOSPLIT   ");
    @memcpy(bytes[0xac..0xb0], "ZAS1");
    bytes[0xb2] = 0x96;
    var checksum: u8 = 0;
    for (bytes[0xa0..0xbd]) |byte| checksum -%= byte;
    bytes[0xbd] = checksum -% 0x19;
    const words = [_]u32{
        0xe3a00301, // mov r0,#0x04000000
        0xe2801e13, // add r1,r0,#0x130
        0xe3a03402, // mov r3,#0x02000000
        0xe3a04405, // mov r4,#0x05000000
        0xe3a02000, // mov r2,#0
        0xe1c020b0, // strh r2,[r0] (enable backdrop)
        0xe1d120b0, // loop: ldrh r2,[r1]
        0xe1e02002, // mvn r2,r2
        0xe2022007, // and r2,r2,#7
        0xe5c32000, // strb r2,[r3]
        0xe1a02602, // mov r2,r2,lsl #12
        0xe1c420b0, // strh r2,[r4]
        0xeafffff8, // b loop
    };
    for (words, 0..) |word, i| std.mem.writeInt(u32, bytes[0xc0 + i * 4 ..][0..4], word, .little);
    break :blk bytes;
};
