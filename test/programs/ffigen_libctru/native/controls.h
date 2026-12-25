#pragma once

#include <3ds/types.h>
#include <3ds/services/hid.h>

typedef enum CtrInputSource {
  CTR_PHYSICAL_KEYS = 1,
  CTR_TOUCH = 2
} CtrInputSource;

typedef struct CtrInput {
  // A byte after the short enum detects an incorrectly widened field.
  CtrInputSource source;
  uint8_t version;
  uint32_t keys;
  uint64_t tick;
} CtrInput;

uint32_t ctrInputSize(void);
CtrInput ctrSampleInput(uint32_t keys);
