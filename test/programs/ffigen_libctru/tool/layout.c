#include "../native/controls.h"

// A named section lets the host read the ARM compiler's actual layout
// without executing a target binary or depending on the host C compiler.
__attribute__((section(".ctr_input")))
const CtrInput sample = {
    .source = CTR_TOUCH,
    .version = 0x7d,
    .keys = UINT32_C(0x12345678),
    .tick = UINT64_C(0x1122334455667755),
};
