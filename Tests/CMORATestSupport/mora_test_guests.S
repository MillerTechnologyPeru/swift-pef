#if defined(__linux__) && (defined(__powerpc__) || defined(__ppc__)) && !defined(__powerpc64__) && __SIZEOF_POINTER__ == 4 && __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
    .text
    .align 2
    .globl mora_test_leaf
    .type mora_test_leaf,@function
mora_test_leaf:
    add 3,3,4
    add 3,3,5
    add 3,3,6
    add 3,3,7
    add 3,3,8
    add 3,3,9
    add 3,3,10
    lwz 11,0(2)
    add 3,3,11
    xori 4,3,0x1234
    fadd 1,1,2
    fadd 1,1,3
    fadd 1,1,4
    fadd 1,1,5
    fadd 1,1,6
    fadd 1,1,7
    fadd 1,1,8
    fadd 1,1,9
    fadd 1,1,10
    fadd 1,1,11
    fadd 1,1,12
    fadd 1,1,13
    /* These registers are volatile to MORA, nonvolatile to Linux SysV. */
    fmr 9,1
    fmr 10,1
    fmr 11,1
    fmr 12,1
    fmr 13,1
    blr
    .size mora_test_leaf,.-mora_test_leaf

    .globl mora_test_import
    .type mora_test_import,@function
mora_test_import:
    mflr 0
    stw 0,8(1)
    stwu 1,-64(1)
    stw 2,20(1)
    lwz 12,0(2)
    lwz 2,4(2)
    mtctr 12
    bctrl
    lwz 2,20(1)
    addi 1,1,64
    lwz 0,8(1)
    mtlr 0
    blr
    .size mora_test_import,.-mora_test_import

    .globl mora_test_code_import
    .type mora_test_code_import,@function
mora_test_code_import:
    mflr 0
    stw 0,8(1)
    stwu 1,-64(1)
    lwz 12,0(2)
    mtctr 12
    bctrl
    lwz 11,4(2) /* Requires the raw stub to restore our TOC. */
    add 3,3,11
    addi 1,1,64
    lwz 0,8(1)
    mtlr 0
    blr
    .size mora_test_code_import,.-mora_test_code_import

    .globl mora_test_stopping_import
    .type mora_test_stopping_import,@function
mora_test_stopping_import:
    mflr 0
    stw 0,8(1)
    stwu 1,-64(1)
    lwz 12,0(2)
    lwz 2,4(2)
    /* Deliberately leave guest nonvolatile registers dirty when stopped. */
    li 14,123
    li 31,456
    .irp reg,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    fmr \reg,1
    .endr
    li 0,0
    mtcr 0
    mtctr 12
    bctrl
    /* A successful stop must never execute this instruction. */
    trap
    .size mora_test_stopping_import,.-mora_test_stopping_import
    .section .note.GNU-stack,"",@progbits
#endif
