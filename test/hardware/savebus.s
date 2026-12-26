.syntax unified
.cpu arm7tdmi
.section .iwram,"ax",%progbits
.thumb

@ Keep the entire measured interval in IWRAM. Timer 0 runs at CPU speed.
@ The two timer reads bracket 16 identical loads for every column.
.macro sample name, load
.global \name
.thumb_func
\name:
    ldrh r2, [r0]
    .rept 16
    \load r3, [r1]
    .endr
    ldrh r0, [r0]
    subs r0, r0, r2
    bx lr
.endm
sample read8, ldrb
sample read16, ldrh
sample read32, ldr

.balign 4
.ascii "SRAM_V113"
.balign 4
