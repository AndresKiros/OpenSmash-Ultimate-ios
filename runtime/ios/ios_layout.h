/* iOS port: the part of the guest's address space the runtime backs on iOS.
 *
 * The Mac build reserves the whole 39-bit guest space (512 GiB) 1 TiB up. An iPhone app has far
 * less address space (about 64 GiB by default; more with the extended-virtual-addressing
 * entitlement), so on iOS only [IOS_GUEST_LO, IOS_GUEST_HI) is backed: everything the runtime
 * itself places (host.h) - the alias region at 0x6000000000, the modules from 0x7000000000, the
 * heap, the stacks, the thread-local regions and shared memory - lies in it. The game is told
 * its address space is that range (svcGetInfo 12/13), and below it reads as inaccessible
 * (kernel.c query_memory), so the addresses it picks for itself stay inside too.
 * Where the window lands in the host is iOS's choice, at start-up: recomp.h's RT_MEMBASE is then
 * a variable (rt_membase, set once by macos/memory.c before any guest code runs). */
#pragma once
#define IOS_GUEST_LO 0x6000000000ull
#define IOS_GUEST_HI 0x8000000000ull
#define IOS_MOAT     (4ull << 30)   /* inaccessible each side: a stray pointer faults */
