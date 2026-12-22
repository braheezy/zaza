.syntax unified
.cpu arm7tdmi
.text
.arm
.global trace
.type trace,%function
@ r0 selects E001 or DE01, r1 points to the result buffer.
trace:
    push {r4-r7,lr}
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

    cmp r0,#0
    adreq r2,ordinary
    adrne r2,reserved
    add r3,r2,#2
    str r3,[r1,#4]
    add r2,r2,#1
    adr r3,record
    msr cpsr_f,r7
    bx r2
.thumb
    nop @ Match the original word-aligned Thumb sample.
    @ A BIOS return to LR_und - 4 lands two bytes before the sample.
    b early
ordinary:
    .hword 0xe001
    b next
    b middle
    b jumped
    b early
reserved:
    .hword 0xde01
    b next
    b middle
    b jumped
early:
    movs r0,#1
    bx r3
next:
    movs r0,#2
    bx r3
middle:
    movs r0,#3
    bx r3
jumped:
    movs r0,#4
    bx r3
.balign 4
.arm
record:
    str r0,[r1]
    msr cpsr_c,r6
    str lr,[r1,#8]
    mrs r7,spsr
    str r7,[r1,#12]
    msr cpsr_c,r4
    pop {r4-r7,lr}
    bx lr
