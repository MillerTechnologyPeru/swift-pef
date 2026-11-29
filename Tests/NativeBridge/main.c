#include "mora.h"
#include <assert.h>
#include <stdio.h>
#include <sys/mman.h>
#include <unistd.h>

extern void mora_test_leaf(void);
extern void mora_test_import(void);
extern void mora_test_stopping_import(void);
extern void mora_test_code_import(void);
extern MORAStatus check_preserved_fprs(const MORATVector *, MORAInvocationFrame *,
                                       MORADispatchFunction, void *, double *,
                                       MORAStatus (*)(const MORATVector *, MORAInvocationFrame *,
                                                      MORADispatchFunction, void *));

typedef struct {
    MORATVector vector;
    unsigned calls;
    unsigned depth;
} DispatchContext;

static void dispatch(uint32_t symbol, MORAInvocationFrame *frame, void *opaque) {
    DispatchContext *context = opaque;
    assert(symbol == 37);
    assert((frame->callerSP & 15) == 0);
    ++context->calls;
    if (context->depth == 0) {
        context->depth = 1;
        MORAInvocationFrame nested = {0};
        nested.gpr[0] = 100;
        assert(mora_call(&context->vector, &nested, dispatch, context) == MORA_STATUS_SUCCESS);
        assert(nested.returnGPR == 137);
        assert(nested.returnGPR2 == 99);
        assert(nested.returnFPR == 2.5);
        context->depth = 0;
    }
    frame->returnGPR = frame->gpr[0] + symbol;
    frame->returnGPR2 = 99;
    frame->returnFPR = 2.5;
}

static void stop_dispatch(uint32_t symbol, MORAInvocationFrame *frame, void *opaque) {
    (void)opaque;
    assert(symbol == 37);
    frame->returnGPR = 321;
    frame->returnFPR = 1.25;
    assert(mora_request_stop() == MORA_STATUS_SUCCESS);
}

static void nested_stop_dispatch(uint32_t symbol, MORAInvocationFrame *frame, void *opaque) {
    assert(symbol == 37);
    MORAInvocationFrame nested = {0};
    assert(mora_call(opaque, &nested, stop_dispatch, NULL) == MORA_STATUS_STOPPED);
    assert(nested.returnGPR == 321);
    frame->returnGPR = 77;
}

int main(void) {
    uint32_t toc = 7;
    MORATVector leaf = {(uintptr_t)mora_test_leaf, (uintptr_t)&toc};
    MORAInvocationFrame frame = {0};
    for (unsigned i = 0; i < 8; ++i) { frame.gpr[i] = i + 1; }
    for (unsigned i = 0; i < 13; ++i) { frame.fpr[i] = i + 1; }
    double sentinels[23];
    for (unsigned i = 0; i < 23; ++i) { sentinels[i] = 109 + i; }
    assert(check_preserved_fprs(&leaf, &frame, dispatch, NULL, sentinels, mora_call) == MORA_STATUS_SUCCESS);
    for (unsigned i = 0; i < 23; ++i) { assert(sentinels[i] == 109 + i); }
    assert(frame.returnGPR == 43);
    assert(frame.returnGPR2 == (43 ^ 0x1234));
    assert(frame.returnFPR == 91);
    assert((frame.callerSP & 15) == 0);

    MORATVector imported = {mora_import_thunk_address(), 37};
    DispatchContext context = {
        .vector = {(uintptr_t)mora_test_import, (uintptr_t)&imported}
    };
    for (unsigned i = 0; i < 2; ++i) {
        frame.gpr[0] = 5;
        assert(mora_call(&context.vector, &frame, dispatch, &context) == MORA_STATUS_SUCCESS);
        assert(frame.returnGPR == 42);
        assert(frame.returnGPR2 == 99);
        assert(frame.returnFPR == 2.5);
    }
    assert(context.calls == 4);
    assert(mora_request_stop() == MORA_STATUS_INVALID_ARGUMENT);
    MORATVector stopping = {(uintptr_t)mora_test_stopping_import, (uintptr_t)&imported};
    assert(check_preserved_fprs(&stopping, &frame, stop_dispatch, NULL, sentinels,
                                mora_call) == MORA_STATUS_STOPPED);
    for (unsigned i = 0; i < 23; ++i) { assert(sentinels[i] == 109 + i); }
    assert(frame.returnGPR == 321);
    assert(frame.returnFPR == 1.25);
    assert(mora_request_stop() == MORA_STATUS_INVALID_ARGUMENT);
    assert(mora_call(&context.vector, &frame, dispatch, &context) == MORA_STATUS_SUCCESS);
    assert(mora_call(&context.vector, &frame, nested_stop_dispatch, &stopping) == MORA_STATUS_SUCCESS);
    assert(frame.returnGPR == 77);
    puts("PPC32 stopped import: host return and f9-f31 preservation passed");
    // Execute freshly mapped instructions, then rewrite and publish them again.
    const size_t pageSize = (size_t)sysconf(_SC_PAGESIZE);
    uint32_t *code = mmap(NULL, pageSize, PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    assert(code != MAP_FAILED);
    MORATVector mapped = {(uintptr_t)code, 0};
    for (unsigned result = 42; result <= 43; ++result) {
        assert(mprotect(code, pageSize, PROT_READ | PROT_WRITE) == 0);
        code[0] = 0x38600000 | result; /* li r3,result */
        code[1] = 0x4e800020; /* blr */
        mora_flush_instruction_cache(code, 8);
        assert(mprotect(code, pageSize, PROT_READ | PROT_EXEC) == 0);
        assert(mora_call(&mapped, &frame, dispatch, NULL) == MORA_STATUS_SUCCESS);
        assert(frame.returnGPR == result);
    }
    assert(munmap(code, pageSize) == 0);
    code = mmap(NULL, pageSize, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    assert(code != MAP_FAILED);
    assert(mora_write_import_stub(code, pageSize, mora_import_thunk_address(), 37) == MORA_STATUS_SUCCESS);
    mora_flush_instruction_cache(code, MORA_IMPORT_STUB_SIZE);
    assert(mprotect(code, pageSize, PROT_READ | PROT_EXEC) == 0);
    uint32_t rawTOC[2] = {(uintptr_t)code, 7};
    MORATVector rawImport = {(uintptr_t)mora_test_code_import, (uintptr_t)rawTOC};
    frame.gpr[0] = 5;
    assert(mora_call(&rawImport, &frame, dispatch, &context) == MORA_STATUS_SUCCESS);
    assert(frame.returnGPR == 49);
    assert(frame.returnGPR2 == 99);
    assert(frame.returnFPR == 2.5);
    assert(mora_call(&rawImport, &frame, stop_dispatch, NULL) == MORA_STATUS_STOPPED);
    assert(frame.returnGPR == 321); /* No guest TOC addition after the stop. */
    assert(munmap(code, pageSize) == 0);
    puts("PPC32 raw import: dispatch, guest TOC restoration, and stop passed");
    puts("PPC32 mapped code: writable preparation, executable sealing, and republishing passed");
    puts("PPC32 bridge: register arguments, TOC, returns, imports, nested entry, and f9-f13 preservation passed");
    return 0;
}
