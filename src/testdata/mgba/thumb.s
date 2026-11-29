.syntax unified
.arm
.text
b boot
.space 0xae
.byte 0x96
.space 0x0d
b .
boot:
msr cpsr_c,#0xd3
ldr sp,=0x03007f00
adr r0,thumb_entry+1
bx r0
.thumb
thumb_entry:
ldr r0,=0x0e000000
movs r1,#83
strb r1,[r0]
push {r1}
ldr r2,=0x02000000
ldr r3,=0x04000130
loop:
ldrh r4,[r3]
movs r5,#1
tst r4,r5
bne loop
pop {r1}
ldrb r4,[r0]
adds r1,r1,r4
str r1,[r2]
done: b done
.align 2
.ltorg
.ascii "SRAM_V113"
