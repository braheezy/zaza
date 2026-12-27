.syntax unified
.cpu arm7tdmi
.section .iwram,"ax",%progbits
.thumb

@ Every path has 29 body clocks in IWRAM, including a three-clock
@ branch or three register instructions. Keep the last read word aligned
@ except in the explicit alignment control.
.macro start name,shift=0
    .balign 4
    .if \shift
    nop
    .endif
    .global \name
    .thumb_func
\name:
    push {r4-r7,lr}
    str r1,[r0]
    movs r3,#0
    strh r3,[r0]
    .rept 4
    nop
    .endr
    ldrh r1,[r0,#4]
.endm

.macro finish branch=1,offset=0
    .if \branch
    b 1f
    .balign 4
    .if \offset
    nop
    .endif
    .else
    .rept 3
    adds r4,#1
    .endr
    .endif
1:
    ldrh r2,[r0,#4]
    movs r3,#0
    str r3,[r0]
    subs r0,r2,r1
    pop {r4-r7,pc}
.endm

start addBranch
    .rept 26
    adds r4,#1
    .endr
finish

start loadBranch
    ldmia r2!,{r4-r7}
finish

start loadOffset
    ldmia r2!,{r4-r7}
finish 1,1

start addStraight
    .rept 26
    adds r4,#1
    .endr
finish 0

start loadStraight,1
    ldmia r2!,{r4-r7}
finish 0

start loadEarly
    ldmia r2!,{r4-r6}
    .rept 6
    adds r4,#1
    .endr
finish

start loadLate
    .rept 6
    adds r4,#1
    .endr
    ldmia r2!,{r4-r6}
finish
