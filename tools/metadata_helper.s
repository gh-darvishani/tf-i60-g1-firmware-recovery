/* Original helper source, for the exact vendor build only.
 * ARM instruction stream is little-endian (BE8); the original ELF data is big-endian.
 * The running scripts build a temporary executable from the device's installed nvutil.
 * No vendor binary is included here. Do not reuse these fixed PLT addresses on another build.
 * Compile with an ARM assembler; link/resolve the local .Lhash branch before extracting .text.
 */
.syntax unified
.arm
.text
.global entry
entry:
    push {r4-r8, lr}
    sub sp, sp, #360
    cmp r0, #3
    bne fail
    ldr r4, [r1, #8]
    ldr r5, [r1, #4]
    mov r0, r5
    adr r1, mode_read
    movw r12, #0x85e4
    blx r12
    cmp r0, #0
    beq meta_read
    mov r0, r5
    adr r1, mode_write
    movw r12, #0x85e4
    blx r12
    cmp r0, #0
    beq meta_write
    mov r0, r5
    adr r1, mode_hash
    movw r12, #0x85e4
    blx r12
    cmp r0, #0
    bne fail
    mov r0, r4
    bl .Lhash
    b done
meta_read:
    mov r0, #23
    mov r1, sp
    mov r2, #0
    mov r3, #360
    movw r12, #0x8644
    blx r12
    cmp r0, #0
    blt fail
    mov r0,r4
    adr r1,mode_wb
    movw r12,#0x8668
    blx r12
    cmp r0,#0
    beq fail
    mov r6,r0
    mov r0,sp
    mov r1,#1
    mov r2,#360
    mov r3,r6
    movw r12,#0x8620
    blx r12
    mov r7,r0
    mov r0,r6
    movw r12,#0x8608
    blx r12
    cmp r0,#0
    bne fail
    cmp r7,#360
    bne fail
    b ok
meta_write:
    mov r0,r4
    adr r1,mode_rb
    movw r12,#0x8668
    blx r12
    cmp r0,#0
    beq fail
    mov r6,r0
    mov r0,sp
    mov r1,#1
    mov r2,#360
    mov r3,r6
    movw r12,#0x8638
    blx r12
    mov r7,r0
    mov r0,r6
    movw r12,#0x8608
    blx r12
    cmp r0,#0
    bne fail
    cmp r7,#360
    bne fail
    mov r0,#23
    mov r1,sp
    mov r2,#0
    mov r3,#360
    movw r12,#0x8650
    blx r12
    cmp r0,#0
    blt fail
ok:
    mov r0,#0
    b done
fail:
    mov r0,#1
done:
    add sp,sp,#360
    pop {r4-r8,pc}
.Lhash:
    push {r4-r10,lr}
    sub sp,sp,#4096
    adr r1,mode_rb
    movw r12,#0x8668
    blx r12
    cmp r0,#0
    beq hash_fail
    mov r4,r0
    mov r5,#0
    mov r6,#0
    mov r7,#0
    movw r8,#0
    movt r8,#0x1e0
    movw r10,#65521
hash_loop:
    mov r0,sp
    mov r1,#1
    mov r2,#4096
    mov r3,r4
    movw r12,#0x8638
    blx r12
    cmp r0,#4096
    bne hash_close_fail
    mov r9,sp
    add r0,sp,#4096
byte_loop:
    ldrb r3,[r9],#1
    add r5,r5,r3
    cmp r5,r10
    subhs r5,r5,r10
    add r6,r6,r5
    cmp r6,r10
    subhs r6,r6,r10
    cmp r9,r0
    bne byte_loop
    add r7,r7,#4096
    cmp r7,r8
    blo hash_loop
    mov r0,r4
    movw r12,#0x8608
    blx r12
    cmp r0,#0
    bne hash_fail
    adr r0,hash_format
    orr r1,r5,r6,lsl #16
    movw r12,#0x8614
    blx r12
    mov r0,#0
    b hash_done
hash_close_fail:
    mov r0,r4
    movw r12,#0x8608
    blx r12
hash_fail:
    mov r0,#1
hash_done:
    add sp,sp,#4096
    pop {r4-r10,pc}
    .balign 4
mode_read: .asciz "read"
    .balign 4
mode_write: .asciz "write"
    .balign 4
mode_hash: .asciz "hash"
    .balign 4
mode_wb: .asciz "wb"
    .balign 4
mode_rb: .asciz "rb"
    .balign 4
hash_format: .asciz "ADLER=%08x\n"
    .balign 4
