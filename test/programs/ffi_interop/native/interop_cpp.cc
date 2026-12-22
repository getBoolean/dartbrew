#include <cstdint>
#include <vector>

extern "C" int32_t ctr_cpp_vector_sum(int32_t n) {
  std::vector<int32_t> values;
  values.reserve(n > 0 ? static_cast<size_t>(n) : 0u);
  for (int32_t i = 1; i <= n; ++i) {
    values.push_back(i);
  }
  int32_t sum = 0;
  for (int32_t v : values) sum += v;
  return sum;
}
