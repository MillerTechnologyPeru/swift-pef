    .text
    .align 2
    .globl check_preserved_fprs
    .type check_preserved_fprs,@function
/* r7 points to five double sentinels; r8 supplies the C entry address. */
check_preserved_fprs:
    mflr 0
    stw 0,4(1)
    stwu 1,-64(1)
    stw 31,12(1)
    stfd 9,16(1)
    stfd 10,24(1)
    stfd 11,32(1)
    stfd 12,40(1)
    stfd 13,48(1)
    mr 31,7
    lfd 9,0(31)
    lfd 10,8(31)
    lfd 11,16(31)
    lfd 12,24(31)
    lfd 13,32(31)
    mtctr 8
    bctrl
    stfd 9,0(31)
    stfd 10,8(31)
    stfd 11,16(31)
    stfd 12,24(31)
    stfd 13,32(31)
    lfd 9,16(1)
    lfd 10,24(1)
    lfd 11,32(1)
    lfd 12,40(1)
    lfd 13,48(1)
    lwz 31,12(1)
    addi 1,1,64
    lwz 0,4(1)
    mtlr 0
    blr
    .size check_preserved_fprs,.-check_preserved_fprs
    .section .note.GNU-stack,"",@progbits
