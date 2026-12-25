#include <3ds.h>
#include <stdbool.h>
#include <stdint.h>

// The resource limit applies to the process's resource group. These values
// cannot be interpreted as the application's private thread count.
static int64_t ThreadCount(bool current) {
  Handle limit;
  if (R_FAILED(svcGetResourceLimit(&limit, CUR_PROCESS_HANDLE))) return -1;
  ResourceLimitType type = RESLIMIT_THREAD;
  s64 value;
  Result result = current
                      ? svcGetResourceLimitCurrentValues(&value, limit, &type, 1)
                      : svcGetResourceLimitLimitValues(&value, limit, &type, 1);
  svcCloseHandle(limit);
  return R_SUCCEEDED(result) ? value : -1;
}

int64_t probe_thread_count(void) { return ThreadCount(true); }
int64_t probe_thread_limit(void) { return ThreadCount(false); }
