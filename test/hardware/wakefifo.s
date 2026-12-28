.syntax unified
.cpu arm7tdmi
.section .iwram,"ax",%progbits
.arm

@ r0: TM0 start, r1: DMA0 count/control (zero for control),
@ r2: address of capture. DMA source and destination are set by the caller.
.global haltTrial
.type haltTrial,%function
haltTrial:
    push {r4-r8,lr}
    mov r7,r0
    mov r8,r1
    mov r5,r2
    mov r3,#0x04000000
    add r4,r3,#0x100
    add r6,r3,#0xb8
    mov r0,#80
1:
    ldrh r1,[r3,#6]
    cmp r1,r0
    beq 1b
2:
    ldrh r1,[r3,#6]
    cmp r1,r0
    bne 2b
    str r8,[r6]             @ HBlank DMA (or disabled control).
    str r7,[r4]             @ Timer 0 countdown to the wake IRQ.
    mov r0,#0
    strh r0,[r4]            @ Reload zero at overflow.
    swi 0x020000            @ BIOS Halt, IME is disabled.
    ldrh r0,[r4]
    strh r0,[r5]            @ First timer access after returning from Halt.
    add r1,r4,#0x100
    ldrh r0,[r1,#2]
    strh r0,[r5,#2]         @ Capture IF near the return from Halt.
3:
    ldrh r1,[r6,#2]
    tst r1,#0x8000
    bne 3b
    mov r0,#0
    str r0,[r4]
    pop {r4-r8,lr}
    bx lr
.size haltTrial,.-haltTrial

.thumb
.global measurePhase
.thumb_func
@ Call the original fifo.s routine after moving through a selectable number
@ of NOPs. r0-r3 are unchanged; fifth argument is a Timer 1 phase modulo 8.
@ Return its interval in the low halfword and the pre-call timer in the high.
measurePhase:
    push {r4-r7,lr}
    ldr r4,[sp,#20]
    ldrh r5,[r0,#4]
    subs r4,r4,r5
    movs r5,#7
    ands r4,r5
    lsls r4,r4,#1
    adr r5,4f
    subs r5,r5,r4
    adds r5,#1
    bx r5
    .balign 4
    .rept 8
    nop
    .endr
4:
    ldrh r6,[r0,#4]
    bl measure
    lsls r6,r6,#16
    orrs r0,r6
    pop {r4-r7,pc}
.size measurePhase,.-measurePhase
