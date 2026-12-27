// Fast-boot ARM workload. Two warmup frames precede three 40-frame phases.
const std = @import("std");

pub const rom = blk: {
    const words = [_]u32{
        0xe3a00301, // mov r0,#0x04000000
        0xe3a02402, // mov r2,#0x02000000
        0xe3a08403, // mov r8,#0x03000000
        0xe2805c01, // add r5,r0,#0x100
        0xe3a03001, // mov r3,#1
        // Install VBlank callback and enable interrupts.
        0xe28f1e19, // adr r1,irq
        0xe2884902, // add r4,r8,#0x8000
        0xe5041004, // str r1,[r4,#-4]
        0xe3a01008, // mov r1,#8
        0xe1c010b4, // strh r1,[r0,#4]
        0xe3a01001, // mov r1,#1
        0xe5801200, // str r1,[r0,#0x200]
        0xe5801208, // str r1,[r0,#0x208]
        // Route square 2 to both speakers.
        0xe3a01080, // mov r1,#128
        0xe1c018b4, // strh r1,[r0,#0x84]
        0xe3a01c22, // mov r1,#0x2200
        0xe2811077, // add r1,r1,#0x77
        0xe1c018b0, // strh r1,[r0,#0x80]
        0xe3a01902, // mov r1,#0x8000
        0xe2811080, // add r1,r1,#128
        0xe1c016b8, // strh r1,[r0,#0x68]
        0xe3a01b01, // mov r1,#0x400
        0xe2811003, // add r1,r1,#3
        0xe1c010b0, // strh r1,[r0]
        0xe3a09000, // mov r9,#0
        // wait:
        0xe5981000, // ldr r1,[r8]
        0xe1510009, // cmp r1,r9
        0x0afffffc, // beq wait
        0xe1a09001, // mov r9,r1
        0xe1d513b0, // ldrh r1,[r5,#0x30]
        0xe02132e3, // eor r3,r1,r3,ror #5
        // Retrigger at an input-dependent pitch.
        0xe20310ff, // and r1,r3,#255
        0xe3811902, // orr r1,r1,#0x8000
        0xe3811c06, // orr r1,r1,#0x600
        0xe1c016bc, // strh r1,[r0,#0x6c]
        0xe3a04406, // mov r4,#0x06000000
        0xe359002b, // cmp r9,#43
        0x8a000023, // bhi tiles
        0x0a00000c, // beq setup
        // Bitmap phase. DMA3 repeats each pixel pair across a row.
        0xe3a06485, // mov r6,#0x85000000
        0xe2866078, // add r6,r6,#120
        0xe3a070a0, // mov r7,#160
        // row:
        0xe0833183, // add r3,r3,r3,lsl #3
        0xe0833007, // add r3,r3,r7
        0xe5823000, // str r3,[r2]
        0xe58020d4, // str r2,[r0,#0xd4]
        0xe58040d8, // str r4,[r0,#0xd8]
        0xe58060dc, // str r6,[r0,#0xdc]
        0xe2844e1e, // add r4,r4,#480
        0xe2577001, // subs r7,r7,#1
        0x1afffff6, // bne row
        0xeaffffe4, // b wait
        // setup:
        // Clear screen block 16 and create two patterned 4bpp tiles.
        0xe3a01000, // mov r1,#0
        0xe2846902, // add r6,r4,#0x8000
        0xe3a07c02, // mov r7,#512
        // clear:
        0xe4861004, // str r1,[r6],#4
        0xe2577001, // subs r7,r7,#1
        0x1afffffc, // bne clear
        0xe2846801, // add r6,r4,#0x10000
        0xe3a07008, // mov r7,#8
        // pattern:
        0xe3a01011, // mov r1,#0x11
        0xe1811401, // orr r1,r1,r1,lsl #8
        0xe1811801, // orr r1,r1,r1,lsl #16
        0xe3170004, // tst r7,#4
        0x11a01081, // movne r1,r1,lsl #1
        0xe4841004, // str r1,[r4],#4
        0xe1a01711, // mov r1,r1,lsl r7
        0xe4861004, // str r1,[r6],#4
        0xe2577001, // subs r7,r7,#1
        0x1afffff5, // bne pattern
        0xe3a01a01, // mov r1,#0x1000
        0xe1c010b8, // strh r1,[r0,#8]
        0xe3a01c11, // mov r1,#0x1100
        0xe1c010b0, // strh r1,[r0]
        // tiles:
        // Scroll BG0 and animate both palettes.
        0xe0833183, // add r3,r3,r3,lsl #3
        0xe0833009, // add r3,r3,r9
        0xe5803010, // str r3,[r0,#0x10]
        0xe3a04405, // mov r4,#0x05000000
        0xe1c430b2, // strh r3,[r4,#2]
        0xe1a01863, // mov r1,r3,ror #16
        0xe1c410b4, // strh r1,[r4,#4]
        0xe2844c02, // add r4,r4,#0x200
        0xe3a07008, // mov r7,#8
        // palette:
        0xe02113e3, // eor r1,r1,r3,ror #7
        0xe4841004, // str r1,[r4],#4
        0xe2577001, // subs r7,r7,#1
        0x1afffffb, // bne palette
        // Move 128 sprites. Enable OBJ over BG0 alpha for the last 40 frames.
        0xe3a04407, // mov r4,#0x07000000
        0xe3a07080, // mov r7,#128
        0xe1a06009, // mov r6,r9
        // sprites:
        0xe20610ff, // and r1,r6,#255
        0xe1a0c1e6, // mov r12,r6,ror #3
        0xe20cc0ff, // and r12,r12,#255
        0xe181180c, // orr r1,r1,r12,lsl #16
        0xe4841008, // str r1,[r4],#8
        0xe2866025, // add r6,r6,#37
        0xe2577001, // subs r7,r7,#1
        0x1afffff7, // bne sprites
        0xe3590053, // cmp r9,#83
        0x3affffb4, // blo wait
        0xe3a01e15, // mov r1,#0x150
        0xe1c015b0, // strh r1,[r0,#0x50]
        0xe209100f, // and r1,r9,#15
        0xe2616010, // rsb r6,r1,#16
        0xe1811406, // orr r1,r1,r6,lsl #8
        0xe1c015b2, // strh r1,[r0,#0x52]
        0xeaffffad, // b wait
        // irq:
        0xe3a00301, // mov r0,#0x04000000
        0xe3a01801, // mov r1,#0x10000
        0xe2811001, // add r1,r1,#1
        0xe5801200, // str r1,[r0,#0x200]
        0xe3a00403, // mov r0,#0x03000000
        0xe5901000, // ldr r1,[r0]
        0xe2811001, // add r1,r1,#1
        0xe5801000, // str r1,[r0]
        0xe12fff1e, // bx lr
    };
    var bytes: [words.len * 4]u8 = undefined;
    for (words, 0..) |word, i| std.mem.writeInt(u32, bytes[4 * i ..][0..4], word, .little);
    break :blk bytes;
};
