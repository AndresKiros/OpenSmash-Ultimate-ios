/* iOS port: the guest's address space, packed into a window an iPhone app can reserve.
 *
 * The Mac build reserves the whole 39-bit guest space (512 GiB) 1 TiB up, with its areas where
 * they are on the console (host.h). An iPhone app without the extended-virtual-addressing
 * entitlement (which free developer accounts cannot have) gets one block of about 50 GiB at
 * most (an iPhone 15 on iOS 18: probe/), so on iOS the areas are packed together:
 *
 *   alias   [0x6E00000000, 0x7100000000)  12 GiB  (64 on the console; the game asks svcGetInfo
 *                                                  2/3 and places its memory inside: about 3 GiB
 *                                                  used, near the bottom, and a page 1 GiB below the top)
 *   modules [0x7100000000, 0x7300000000)   8 GiB  (fixed: the recompiled code's own addresses;
 *                                                  main at 0x7100000000, the NROs from 0x7200000000)
 *   native  [0x7300000000, 0x7300100000)          (guest addresses standing for native functions)
 *   heap    [0x7310000000, 0x7350000000)   1 GiB  (the game never sets a heap: its memory is the alias's)
 *   stack   [0x7350000000, 0x7370000000) 512 MiB  (the game places its stacks in it, svcGetInfo 14/15:
 *                                                  8 MiB used)
 *   thread-local regions from 0x7370000000 (16 MiB), shared memory from 0x7380000000 (fonts: 18 MiB)
 *
 * The alias overlaps the lower end of the modules' dispatch area (host.c SLOT_BASE, 0x7000000000):
 * no module is placed below main, and no code runs from the alias. The game is told its address
 * space is [IOS_GUEST_LO, IOS_GUEST_HI) (svcGetInfo 12/13), and outside it reads as inaccessible
 * (kernel.c query_memory), so the addresses it picks for itself stay inside too.
 * Where the window lands in the host is iOS's choice, at start-up: recomp.h's RT_MEMBASE is then
 * a variable (rt_membase, set once by macos/memory.c before any guest code runs). */
#pragma once
#define ALIAS_SIZE   0x300000000ull               /* 12 GiB */
#define ALIAS_BASE   (0x7100000000ull - ALIAS_SIZE)
#define NATIVE_BASE  0x7300000000ull
#define HEAP_BASE    0x7310000000ull
#define HEAP_LIMIT   0x40000000ull                /* 1 GiB */
#define STACK_BASE   0x7350000000ull
#define STACK_SIZE   0x20000000ull                /* 512 MiB */
#define KERNEL_BASE  0x7370000000ull
#define SHARED_BASE  0x7380000000ull

#define IOS_GUEST_LO ALIAS_BASE
#define IOS_GUEST_HI 0x7400000000ull              /* 24 GiB in all */
#define IOS_MOAT     (1ull << 30)                 /* inaccessible each side: a stray pointer faults */
#define ASPACE_BASE  IOS_GUEST_LO
#define ASPACE_SIZE  (IOS_GUEST_HI - IOS_GUEST_LO)

_Static_assert(HEAP_BASE >= NATIVE_BASE + 0x100000 && STACK_BASE >= HEAP_BASE + HEAP_LIMIT &&
               KERNEL_BASE >= STACK_BASE + STACK_SIZE && SHARED_BASE >= KERNEL_BASE + 0x1000000 &&
               IOS_GUEST_HI >= SHARED_BASE + 0x1200000, "iOS guest areas overlap");
