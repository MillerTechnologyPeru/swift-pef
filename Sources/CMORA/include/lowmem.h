#ifndef CMORA_LOWMEM_H
#define CMORA_LOWMEM_H

#include <stdint.h>

#define LOWMEM_BASE_ADDRESS 0x00000000u
#define LOWMEM_PAGE_SIZE    0x00002000u

// Key Classic Mac OS Low-Memory Global Offsets
#define LM_TICKS_OFFSET      0x016Au // UInt32: 60.15 Hz tick counter
#define LM_TIME_OFFSET       0x020Cu // UInt32: Seconds since Jan 1, 1904
#define LM_CURRENT_A5_OFFSET 0x0904u // UInt32: Current A5 world pointer
#define LM_MEM_TOP_OFFSET    0x0108u // UInt32: Top of logical RAM

/// Maps the low-memory page at address zero, read-only, for natively executed code, which reads the
/// globals directly. Returns 0 where that isn't possible: not PowerPC Linux, or `vm.mmap_min_addr`
/// above zero.
int mora_low_memory_map(void);

/// Leaves the mapped page writable, as Mac OS 9 does: there a program's write through a null pointer goes
/// unnoticed, and some rely on it. Returns 0 if the page isn't mapped.
int mora_low_memory_allow_writes(void);

/// Stores the Time global. Does nothing if the page isn't mapped.
void mora_low_memory_set_time(uint32_t seconds);

#endif // CMORA_LOWMEM_H
