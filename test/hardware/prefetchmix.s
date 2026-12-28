.syntax unified
.cpu arm7tdmi
.text
.arm

@ All trials measure the interval between two timer reads. The AND, CMP
@ and failed BNE reproduce the instruction spacing before the mixed-width
@ branch in the community test. Initial timer count is kept below 256.
.macro begin name
    .balign 4
    .global \name
    .type \name,%function
\name:
    push {r4,lr}
    mov r3,#0x04000000
    add r3,r3,#0x100
    mov r1,#0x02000000
    mov r0,#0
    str r0,[r3]
    mov r0,#0x00800000
    str r0,[r3]
.endm

.macro checkpoint
    ldr r0,[r3]
    and r0,r0,#255
    cmp r0,r0
    bne .                   @ Always fails; keeps the pre-branch spacing.
.endm

.macro armResult
    ldr r1,[r3]
    sub r0,r1,r0
    mov r0,r0,lsl #16
    mov r0,r0,lsr #16
    pop {r4,lr}
    bx lr
.endm

begin mixBefore
    adr r4,1f
    checkpoint
    armResult
1:
.size mixBefore,.-mixBefore

@ Offset is relative to the FIFO head after the old ARM lookahead fetch:
@ BX+12. A zero offset reaches that head, +4 reproduces the failing test.
@ Each target has one instruction before the second timer read.
.macro trial name, gap, width, nops, history=0
    .arm
    begin \name
    .ifc \width,thumb
        adr r4,1f+1
    .else
        adr r4,1f
    .endif
    .if \history
        @ Enter Thumb, perform two EWRAM loads, and return through BX PC.
        @ The following five ARM operations reproduce the pre-checkpoint
        @ spacing of the original mixed-width diagnostic.
        nop
        mov r2,#0
        adr r2,.LpreviousThumb\@+1
        bx r2
        nop
        nop
        .thumb
.LpreviousThumb\@:
        nop
        ldr r0,[r1]
        ldr r0,[r1]
        bx pc
        .arm
        nop
        adr r2,1f
        adr r12,1f
        sub r12,r12,#2
        mov r2,#255
    .endif
    checkpoint
    bx r4
    .space 8+\gap,0
1:
    .ifc \width,thumb
        .thumb
        .rept \nops
        nop
        .endr
        ldr r1,[r3]
        subs r0,r1,r0
        lsls r0,r0,#16
        lsrs r0,r0,#16
        pop {r4}
        pop {r1}
        bx r1
        .arm
    .else
        .rept \nops
        nop
        .endr
        armResult
    .endif
    .size \name,.-\name
.endm

trial mixHeadArm,0,arm,1
trial mixHeadThumb,0,thumb,1
trial mixAheadArm,4,arm,1
trial mixAheadThumb,4,thumb,1
trial mixFarArm,20,arm,1
trial mixFarThumb,20,thumb,1
trial mixAheadArmZero,4,arm,0
trial mixAheadThumbZero,4,thumb,0

trial mixHistoryArm,4,arm,1,1
trial mixHistoryThumb,4,thumb,1,1
