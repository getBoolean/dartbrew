#include <3ds.h>
#include "controls.h"

uint32_t ctrInputSize(void) { return sizeof(CtrInput); }

CtrInput ctrSampleInput(uint32_t keys) {
  return (CtrInput){CTR_PHYSICAL_KEYS, 1, keys, svcGetSystemTick()};
}
