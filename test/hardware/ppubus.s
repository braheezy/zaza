.syntax unified
.cpu arm7tdmi
.section .iwram,"ax",%progbits
.arm

@ r0: target address, r1: delay clocks, r2: preceding scanline, r3: capture.
@ The HBlank IRQ is taken during the IWRAM NOP stream. The callback enters
@ the tail of a second NOP stream to realize every integer delay.
.LmeasureAddress:
    .word .Lmeasure
.global videoSample
.type videoSample,%function
videoSample:
    push {r4-r8,lr}
    mov r4,r0
    ldr r5,.LmeasureAddress
    sub r5,r5,r1,lsl #2
    mov r6,r3
    mov r8,#0x04000000
    add r7,r8,#0x100
    add r12,r8,#0x200
    mov r0,#0
    strh r0,[r12,#8]
    str r0,[r7]
    mov r0,#0x10
    strh r0,[r8,#4]          @ HBlank IRQ enable.
    mov r0,#2
    strh r0,[r12]
1:
    ldrh r0,[r8,#6]
    cmp r0,r2
    beq 1b
2:
    ldrh r0,[r8,#6]
    cmp r0,r2
    bne 2b
    mov r0,#2
    strh r0,[r12,#2]        @ Clear stale HBlank IF after sync.
    mov r0,#0x00800000
    str r0,[r7]
    mov r0,#1
    strh r0,[r12,#8]
    .rept 1280
    nop
    .endr
    mov r0,#0
    add r12,r8,#0x200
    strh r0,[r12,#8]
    strh r0,[r12]
    strh r0,[r8,#4]
    str r0,[r7]
    pop {r4-r8,lr}
    bx lr
.size videoSample,.-videoSample

.global videoSampleIrq
.type videoSampleIrq,%function
videoSampleIrq:
    bx r5
    .rept 1232
    nop
    .endr
.Lmeasure:
    ldrh r0,[r7]
    ldrh r1,[r4]
    ldrh r2,[r7]
    sub r2,r2,r0
    strh r2,[r6]
    strh r1,[r6,#2]
    add r12,r8,#0x200
    mov r0,#0
    strh r0,[r12,#8]
    mov r0,#2
    strh r0,[r12,#2]
    bx lr
.size videoSampleIrq,.-videoSampleIrq

@ Keep the save type marker in the linked cartridge image for flashcarts.
.ascii "SRAM_V113"
.balign 4
