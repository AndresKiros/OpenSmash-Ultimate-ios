/* iOS port: the iOS SDK refuses <mach/mach_vm.h>, but on arm64 the vm_* calls of <mach/vm_map.h>
 * are the same 64-bit calls under other names. The runtime keeps its mach_vm_* spelling. */
#pragma once
#include <mach/mach.h>
#include <mach/vm_map.h>
typedef uint64_t mach_vm_address_t;   /* (both are 64 bits on arm64; casts keep clang quiet) */
typedef uint64_t mach_vm_size_t;
#define mach_vm_map(t, a, s, m, f, o, off, c, cur, max, inh) \
    vm_map((t), (vm_address_t *)(a), (vm_size_t)(s), (m), (f), (o), (off), (c), (cur), (max), (inh))
#define mach_vm_remap(t, a, s, m, f, st, sa, c, cur, max, inh) \
    vm_remap((t), (vm_address_t *)(a), (vm_size_t)(s), (m), (f), (st), (vm_address_t)(sa), (c), (cur), (max), (inh))
#define mach_vm_protect(t, a, s, setmax, p) vm_protect((t), (vm_address_t)(a), (vm_size_t)(s), (setmax), (p))
#define mach_vm_deallocate(t, a, s) vm_deallocate((t), (vm_address_t)(a), (vm_size_t)(s))
#define mach_vm_region(t, a, s, flv, info, cnt, obj) \
    vm_region_64((t), (vm_address_t *)(a), (vm_size_t *)(s), (flv), (info), (cnt), (obj))
#define mach_vm_read_overwrite(t, a, s, d, got) \
    vm_read_overwrite((t), (vm_address_t)(a), (vm_size_t)(s), (vm_address_t)(d), (vm_size_t *)(got))
