.syntax unified
.cpu arm7tdmi
.text
.arm
.global probe
.type probe,%function
probe:
    mov r1, #0
    mov r2, #1
    adr r3, sample
    add r3, r3, #1
    msr cpsr_f, r0
    bx r3
.thumb
sample:
    .hword 0xde01
    b capture
    nop
    .hword 0x4611 @ MOV r1,r2 without flags
capture:
    bx pc
    nop
.arm
    mrs r0, cpsr
    orr r0, r1, r0, lsr #24
    bx lr
