#include "mora.h"

MORAStatus mora_write_import_stub(void *destination, size_t byteCount,
                                  uint32_t thunkAddress, uint32_t symbolIndex) {
    if (!destination || ((uintptr_t)destination & 3) || byteCount < MORA_IMPORT_STUB_SIZE
        || !thunkAddress || (thunkAddress & 3)) {
        return MORA_STATUS_INVALID_ARGUMENT;
    }
    const uint32_t words[16] = {
        0x7c0802a6, /* mflr r0 */
        0x90010008, /* stw r0,8(r1) */
        0x9421ffc0, /* stwu r1,-64(r1): MORA linkage + argument homes */
        0x90410014, /* stw r2,20(r1) */
        0x3c400000 | (symbolIndex >> 16), /* lis r2,symbol high */
        0x60420000 | (symbolIndex & 0xffff), /* ori r2,r2,symbol low */
        0x3d800000 | (thunkAddress >> 16), /* lis r12,thunk high */
        0x618c0000 | (thunkAddress & 0xffff), /* ori r12,r12,thunk low */
        0x7d8903a6, /* mtctr r12 */
        0x4e800421, /* bctrl */
        0x80410014, /* lwz r2,20(r1) */
        0x38210040, /* addi r1,r1,64 */
        0x80010008, /* lwz r0,8(r1) */
        0x7c0803a6, /* mtlr r0 */
        0x4e800020, /* blr */
        0x60000000  /* nop: pad to a 64-byte slot */
    };
    uint8_t *bytes = destination;
    for (unsigned i = 0; i < 16; ++i) {
        bytes[i * 4] = (uint8_t)(words[i] >> 24);
        bytes[i * 4 + 1] = (uint8_t)(words[i] >> 16);
        bytes[i * 4 + 2] = (uint8_t)(words[i] >> 8);
        bytes[i * 4 + 3] = (uint8_t)words[i];
    }
    return MORA_STATUS_SUCCESS;
}
