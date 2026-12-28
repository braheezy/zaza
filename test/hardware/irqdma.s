.syntax unified
.cpu arm7tdmi
.section .iwram,"ax",%progbits
.arm

@ r0 = timer start word, r1 = DMA control/count, r2 = capture
@ The reload write, two NOPs and DMA enable place the request at a known
@ distance from timer start. All three test paths share this layout.
.macro trial name, kind
    .balign 4
    .global \name
    .type \name,%function
\name:
    push {r4-r8,lr}
    mov r4,r2
    adr r5,1f
    ldr r6,=0x55555555
    mov r8,#0x02000000
    mov r3,r1
    mov r1,r0
    mov r0,#0x04000000
    add r2,r0,#0xb8
    add r0,r0,#0x100
    mov r7,#0
    str r1,[r0]                  @ TM0CNT: enable, IRQ, prescale 1
    strh r7,[r0]                 @ Reload zero on the next overflow.
1:
    .rept 2
    nop
    .endr
    str r3,[r2]                  @ DMA0CNT: enable (or disabled control)
    .ifc \kind,load
    ldr r7,[r8]                  @ EWRAM read spans DMA request maturity
    nop
    .else
    nop
    .ifc \kind,multiply
    mul r7,r6,r6                 @ Four internal clocks at grant
    .else
    nop
    .endif
    .endif
    .rept 32
    nop
    .endr

    @ Bound the trial even if the interrupt never arrived.
    mov r1,#0
    str r1,[r0]
    str r1,[r2]
    add r0,r0,#0x100
    strh r1,[r0,#8]
    pop {r4-r8,lr}
    bx lr
    .size \name,.-\name
.endm

trial irqNop,nop
trial irqMultiply,multiply
trial irqLoad,load

.global irqDmaHandler
.type irqDmaHandler,%function
irqDmaHandler:
    @ The BIOS callback stack contains the saved IRQ link after r0-r3,r12.
    ldr r0,[sp,#20]
    sub r0,r0,#4
    sub r0,r0,r5
    mov r0,r0,lsr #2
    str r0,[r4]
    mov r1,#0x04000000
    add r1,r1,#0x200
    ldrh r0,[r1,#2]
    str r0,[r4,#4]
    mov r0,#0
    strh r0,[r1,#8]              @ Disable IME for the rest of the trial.
    mov r0,#8
    strh r0,[r1,#2]              @ Acknowledge timer 0.
    sub r1,r1,#0x100
    mov r0,#0
    strh r0,[r1,#2]              @ Stop timer 0.
    bx lr
.size irqDmaHandler,.-irqDmaHandler

.ltorg
