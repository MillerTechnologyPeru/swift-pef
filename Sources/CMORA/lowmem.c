#include "lowmem.h"

#if defined(__linux__) && (defined(__powerpc__) || defined(__ppc__)) && !defined(__powerpc64__)
#include <sys/mman.h>

static int mapped;
/* What the page is left as between updates. */
static int protection = PROT_READ;

int mora_low_memory_map(void) {
    if (mapped) { return 1; }
    /* The one mapping that has to be placed exactly: nothing else lives at address zero. */
    void *page = mmap((void *)LOWMEM_BASE_ADDRESS, LOWMEM_PAGE_SIZE, PROT_READ,
                      MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0);
    if (page == MAP_FAILED) { return 0; }
    mapped = 1;
    return 1;
}

int mora_low_memory_allow_writes(void) {
    if (!mapped || mprotect((void *)LOWMEM_BASE_ADDRESS, LOWMEM_PAGE_SIZE, PROT_READ | PROT_WRITE) != 0) { return 0; }
    protection = PROT_READ | PROT_WRITE;
    return 1;
}

void mora_low_memory_set_time(uint32_t seconds) {
    if (!mapped) { return; }
    /* Read-only except while it is brought up to date, so a program's stray null write still faults, unless
     * writes were allowed. */
    if (mprotect((void *)LOWMEM_BASE_ADDRESS, LOWMEM_PAGE_SIZE, PROT_READ | PROT_WRITE) != 0) { return; }
    *(volatile uint32_t *)LM_TIME_OFFSET = seconds;
    mprotect((void *)LOWMEM_BASE_ADDRESS, LOWMEM_PAGE_SIZE, protection);
}

#else

int mora_low_memory_map(void) { return 0; }
int mora_low_memory_allow_writes(void) { return 0; }
void mora_low_memory_set_time(uint32_t seconds) { (void)seconds; }

#endif
