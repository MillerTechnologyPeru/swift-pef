    .text
    .align 2
    .globl check_preserved_fprs
    .type check_preserved_fprs,@function
/* r7 points to 23 double sentinels (f9-f31); r8 supplies the C entry address. */
check_preserved_fprs:
    mflr 0
    stw 0,4(1)
    stwu 1,-288(1)
    stw 31,12(1)
    stmw 14,208(1)
    li 14,85
    .irp reg,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    stfd \reg,(16 + 8 * (\reg - 9))(1)
    .endr
    mr 31,7
    .irp reg,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    lfd \reg,(8 * (\reg - 9))(31)
    .endr
    mtctr 8
    bctrl
    cmpwi 14,85
    beq .Lpreserved_gpr
    trap
.Lpreserved_gpr:
    .irp reg,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    stfd \reg,(8 * (\reg - 9))(31)
    lfd \reg,(16 + 8 * (\reg - 9))(1)
    .endr
    lmw 14,208(1)
    lwz 31,12(1)
    addi 1,1,288
    lwz 0,4(1)
    mtlr 0
    blr
    .size check_preserved_fprs,.-check_preserved_fprs
    .section .note.GNU-stack,"",@progbits
