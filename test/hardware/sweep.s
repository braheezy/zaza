.syntax unified
.cpu arm7tdmi
.text
.arm
.global measureBranch
.type measureBranch,%function
@ r0 = sample address, r1 = NZCV in bits 31:28, r2 = result
measureBranch:
    push {r4-r8,lr}
    mrs r4,cpsr
    orr r5,r4,#0xc0
    msr cpsr_c,r5
    bic r6,r5,#31
    orr r6,r6,#0x1b
    msr cpsr_c,r6
    mov lr,#0
    mov r7,#0
    msr spsr_fsxc,r7
    msr cpsr_c,r5

    adr r3,early
    adr r8,other
    add r0,r0,#1
    msr cpsr_f,r1
    bx r0
early:
    mov r7,#1
other:
    mrs r0,cpsr
    str r0,[r2,#12]
    str r7,[r2]
    msr cpsr_c,r6
    str lr,[r2,#4]
    mrs r0,spsr
    str r0,[r2,#8]
    msr cpsr_c,r4
    pop {r4-r8,lr}
    bx lr

@ Each 522-byte slot covers every signed imm8 branch destination.
@ Alternate word/halfword alignment. Only LR_und - 4 takes the early exit.
.thumb
.balign 4
.macro slot opcode
    .rept 127
    bx r8
    .endr
    bx r3
    .hword \opcode
    .rept 132
    bx r8
    .endr
.endm
.global samples
samples:
    slot 0xe001
    slot 0xdd01
    .set op,0xde00
    .rept 256
    slot op
    slot op
    .set op,op+1
    .endr
