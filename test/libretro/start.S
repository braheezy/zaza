.syntax unified
.fpu neon-vfpv4
.arm
.section .startup,"ax"
.global _start
_start:
    cpsid if
    ldr sp, =0x47f00000
    adr r0, vectors
    mcr p15, 0, r0, c12, c0, 0
    mov r0, #0xf00000
    mcr p15, 0, r0, c1, c0, 2
    isb
    mov r0, #0x40000000
    vmsr fpexc, r0
    @ Identity-map RAM as normal memory for Android's unaligned accesses.
    ldr r0, =0x47f80000
    add r1, r0, #4096
    ldr r2, =0x40001c02
    mov r3, #256
1:
    str r2, [r1], #4
    add r2, r2, #0x100000
    subs r3, r3, #1
    bne 1b
    dsb
    mcr p15, 0, r0, c2, c0, 0
    mov r0, #1
    mcr p15, 0, r0, c3, c0, 0
    mrc p15, 0, r0, c1, c0, 0
    bic r0, r0, #2
    orr r0, r0, #1
    mcr p15, 0, r0, c1, c0, 0
    isb
    cps #0x1f
    ldr sp, =0x47e00000
    b run
.balign 32
vectors:
    b fault
    b fault
    b syscall
    b fault
    b fault
    b fault
    b fault
    b fault
syscall:
    push {r1-r3,r12,lr}
    sub sp, sp, #4
    mov r2, r1
    mov r1, r0
    mov r0, r7
    bl syscall_handler
    add sp, sp, #4
    pop {r1-r3,r12,lr}
    movs pc, lr
fault:
    ldr sp, =0x47f00000
    adr r0, message
    b fail
message:
    .asciz "Guest CPU fault"
