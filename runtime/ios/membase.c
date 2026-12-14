/* iOS port: recomp.h's RT_MEMBASE, which on iOS is where the guest window landed at start-up.
 * Everywhere else it is declared const (set before any guest code runs, never again), so the
 * compiler keeps it in a register across guest stores; only this file writes it. */
unsigned long long rt_membase;
void rt_set_membase(unsigned long long base) { rt_membase = base; }
