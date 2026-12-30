.syntax unified
.cpu arm7tdmi
.thumb
.text

@ Each trial reads Timer 0 immediately before and after a 64-iteration loop.
@ The register setup, timer access and return remain common to both WAITCNT
@ settings. Startup and all timed functions run with interrupts disabled.
.macro begin name
    .balign 4
    .global \name
    .thumb_func
    .type \name,%function
\name:
    push {r4-r7,lr}
    ldr r1,=blockRomSource
    ldr r2,=blockRamDestination
    movs r5,#64
    ldr r7,=0x04000100
.endm

.macro measure
    movs r0,#0
    str r0,[r7]
    movs r0,#0x80
    lsls r0,r0,#16
    str r0,[r7]
    ldrh r6,[r7]
.endm

.macro result name
    ldrh r0,[r7]
    subs r0,r0,r6
    lsls r0,r0,#16
    lsrs r0,r0,#16
    movs r1,#0
    str r1,[r7]
    pop {r4-r7}
    pop {r1}
    bx r1
    .size \name,.-\name
    .ltorg
.endm

@ Four-instruction control loop.
begin blockControl
    measure
1:  nop
    nop
    subs r5,#1
    bne 1b
    result blockControl

@ Reproduce the cartridge-to-IWRAM Thumb copy used during game startup.
@ Replace one transfer with a NOP to isolate each side of the copy.
.macro copy name, source, load, store
    begin \name
    ldr r1,=\source
    .if \load
        movs r3,r1
    .else
        movs r3,r2
    .endif
    adds r3,#128
    adds r3,#128
    measure
1:
    .if \load
        ldmia r1!,{r0}
    .else
        nop
    .endif
    .if \store
        stmia r2!,{r0}
    .else
        nop
    .endif
    .if \load
        cmp r1,r3
    .else
        cmp r2,r3
    .endif
    blo 1b
    result \name
.endm

copy blockCopyRom,blockRomSource,1,1
copy blockLoadRom,blockRomSource,1,0
copy blockStoreRam,blockRomSource,0,1
copy blockCopyRam,blockRamSource,1,1

@ Five IWRAM stack words on each side, like a Thumb function prologue/epilogue.
begin blockPushPop
    measure
1:  push {r0-r4}
    pop {r0-r4}
    subs r5,#1
    bne 1b
    result blockPushPop

@ Same ROM data transfer with instructions fetched from IWRAM.
.section .iwram,"ax",%progbits
copy blockCopyIram,blockRomSource,1,1

.section .iwram.data,"aw",%progbits
.balign 4
blockRamSource:
    .fill 64,4,0x13579bdf
blockRamDestination:
    .space 256

.section .rodata.prefetchblock,"a",%progbits
.balign 4
blockRomSource:
    .fill 64,4,0x13579bdf
