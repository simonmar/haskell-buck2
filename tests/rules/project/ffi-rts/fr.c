#include <stdint.h>

/* Declared here because the C toolchain doesn't have GHC's headers. */
extern uint32_t getNumberOfProcessors(void);

int fr_value(void) { return getNumberOfProcessors() > 0 ? 6 : 0; }
