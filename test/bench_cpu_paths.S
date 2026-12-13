// Fixed ARM7TDMI workloads for comparing CPU paths across widths and code banks.
// Build one cartridge per define from the repository root. See agents/profiling.md.
.syntax unified
.cpu arm7tdmi
.text
.arm
b start
.incbin "test/roms/first.gba", 4, 188

start:
#if defined(ARM_SIGNED_POLL)
    mov r1, #0x02000000
loop:
    ldrsh r0, [r1]
    tst r0, #0x10
    beq loop
    b .
#elif defined(ARM_MIXED_TRANSFERS)
    mov r1, #0x02000000
    mov r3, #1
loop:
    ldrb r0, [r1, r3]
    ldrsh r5, [r1, r3]
    strh r0, [r1, #2]
    eor r2, r2, r5
    b loop
#elif defined(ARM_WORD_CONTROL)
    mov r1, #0x02000000
loop:
    ldr r0, [r1, #4]
    str r0, [r1, #8]
    add r2, r2, #1
    b loop
#elif defined(ARM_IWRAM_MIXED_SPANS)
    mov r10, #0x03000000
    add r10, r10, #0x100
    mov r1, r10
    adr r0, mixed_spans
    adr r3, mixed_spans_end
copy:
    ldr r2, [r0], #4
    str r2, [r1], #4
    cmp r0, r3
    bne copy
    bx r10

mixed_spans:
    mov r0, #0x02000000
    mov r1, #0x03000000
    add r1, r1, #0x800
    mov r5, #37
    mov r6, #64
mix:
    ldrb r2, [r0], #4
    ldrsh r3, [r0]
    add r2, r2, r3, asr #3
    ldr r4, [r1]
    mla r4, r2, r5, r4
    str r4, [r1], #4
    strh r3, [r1, #2]
    subs r6, r6, #1
    bne mix
    b mixed_spans
mixed_spans_end:
#elif defined(THUMB_EWRAM) || defined(THUMB_IWRAM)
    mov r6, #0x08000000
    mov r7, #0x03000000
    add r7, r7, #128
#ifdef THUMB_EWRAM
    mov r4, #0x02000000
#else
    mov r4, #0x03000000
#endif
    mov r1, r4
    adr r0, thumb_code
    adr r3, thumb_end
copy:
    ldr r2, [r0], #4
    str r2, [r1], #4
    cmp r0, r3
    bne copy
    add r4, r4, #1
    bx r4

.balign 4
.thumb
thumb_code:
    movs r0, #0
loop:
    ldrh r2, [r6, r0]
    eors r2, r1
    strh r2, [r7, #2]
    adds r1, #1
    b loop
.balign 4
thumb_end:
#else
#error Select a CPU benchmark workload.
#endif
.balign 4
.space 64  // Keep pipeline lookahead inside the cartridge.
