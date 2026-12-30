.syntax unified
.cpu arm7tdmi
.section .iwram,"ax",%progbits
.arm

@ r0: Timer 0 start word (non-target wake)
@ r1: Timer 1 start word (target IRQ)
.global intrWaitRaceTrial
.type intrWaitRaceTrial,%function
intrWaitRaceTrial:
    push {r4-r6,lr}
    mov r4,#0x04000000
    add r4,r4,#0x100
    mov r5,#0x00800000
    str r5,[r4,#8]           @ Timer 2 measures elapsed clocks.
    str r0,[r4]
    str r1,[r4,#4]
    mov r5,#0
    strh r5,[r4]             @ No second non-target IRQ during the trial.
    mov r6,#0xf800
    strh r6,[r4,#4]          @ Target repeats every 2048 clocks as fallback.
    mov r0,#1
    mov r1,#0x10
    swi 0x040000             @ IntrWait: discard stale flags, wait for Timer 1.
    ldrh r5,[r4,#8]
    mov r0,#0
    strb r0,[r4,#0x108]      @ IME off.
    str r0,[r4]
    str r0,[r4,#4]
    str r0,[r4,#8]
    ldr r6,=intr_wait_race_capture
    str r5,[r6,#8]
    pop {r4-r6,lr}
    bx lr
.size intrWaitRaceTrial,.-intrWaitRaceTrial

.global intrWaitRaceIrq
.type intrWaitRaceIrq,%function
intrWaitRaceIrq:
    mov r0,#0x04000000
    add r0,r0,#0x200
    ldrh r1,[r0,#2]          @ Acknowledge only IRQs observed by this callback.
    ldr r2,=intr_wait_race_capture
    tst r1,#8
    ldrne r3,[r2]
    addne r3,r3,#1
    strne r3,[r2]
    tst r1,#0x10
    beq 1f
    ldr r3,[r2,#4]
    add r3,r3,#1
    str r3,[r2,#4]
    @ Record the first target's interrupted instruction from the BIOS IRQ
    @ stack. This is diagnostic only; counts determine the result.
    cmp r3,#1
    ldreq r3,[sp,#20]
    streq r3,[r2,#12]
1:
    ldr r2,=0x03007ff8
    ldrh r3,[r2]
    orr r3,r3,r1
    strh r3,[r2]
    strh r1,[r0,#2]
    bx lr
.size intrWaitRaceIrq,.-intrWaitRaceIrq
.ltorg
