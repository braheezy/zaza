.syntax unified
.cpu arm7tdmi
.section .iwram,"ax",%progbits
.thumb
.global measure
.thumb_func
measure:
    push {r4-r7,lr}
    @ r0 timer base, r1 packed timer0 start, r2 EWRAM, r3 case
    cmp r3,#0
    bne multi
    str r1,[r0]
    movs r3,#0
    strh r3,[r0]
    nop
    nop
    nop
    nop
    ldrh r1,[r0,#4]
    .rept 16
    adds r4,#1
    .endr
    b done
multi:
    str r1,[r0]
    movs r3,#0
    strh r3,[r0]
    nop
    nop
    nop
    nop
.global measureMultiStartRead
measureMultiStartRead:
    ldrh r1,[r0,#4]
    ldmia r2!,{r4-r7}
    b done
done:
.global measureEndRead
measureEndRead:
    ldrh r2,[r0,#4]
    movs r3,#0
    str r3,[r0]
.global measureReturnDelta
measureReturnDelta:
    subs r0,r2,r1
    pop {r4-r7,pc}
