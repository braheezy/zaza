.syntax unified
.cpu arm7tdmi
.section .iwram,"ax",%progbits
.arm
.global fifoWait
.type fifoWait,%function
fifoWait:
    .rept 256
    nop
    .endr
    bx lr
.size fifoWait,.-fifoWait
