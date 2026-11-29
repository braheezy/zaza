.syntax unified
.arm
.text
b boot
.space 0xae
.byte 0x96
.space 0x0d
boot:
mov r0,#0x04000000
mov r1,#0
strh r1,[r0]
mov r4,#0x02000000
mov r5,#0x05000000
add r6,r0,#0x100
add r7,r0,#0x200
ldr r1,=0x00c1ff00
str r1,[r6]
mov r2,#0
loop:
ldrh r1,[r7,#2]
tst r1,#8
beq loop
mov r1,#8
strh r1,[r7,#2]
add r2,r2,#1
str r2,[r4]
strh r2,[r5]
b loop
.ltorg
