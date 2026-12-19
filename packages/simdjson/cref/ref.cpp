// C++ reference for test_deep.jl. Build from packages/simdjson after a build (the
// checkout is .replibuild_cache/deps/simdjson):
//   S=../.replibuild_cache/deps/simdjson/singleheader
//   g++ -O2 -std=c++17 -I$S ref.cpp $S/simdjson.cpp -o /tmp/ref -pthread
#include "simdjson.h"
#include <cstdio>
#include <cstddef>
using namespace simdjson;
#define SZ(T) printf("%-48s size %4zu align %3zu\n", #T, sizeof(T), alignof(T))
int main() {
  SZ(dom::parser); SZ(dom::element); SZ(dom::document); SZ(dom::array); SZ(dom::object);
  SZ(simdjson_result<dom::element>); SZ(simdjson_result<double>); SZ(simdjson_result<std::string_view>);
  SZ(simdjson_result<int64_t>); SZ(simdjson_result<bool>); SZ(simdjson_result<padded_string>);
  SZ(padded_string); SZ(padded_string_view); SZ(implementation);
  SZ(ondemand::parser); SZ(ondemand::document); SZ(ondemand::value); SZ(ondemand::object); SZ(ondemand::array);
  SZ(simdjson_result<ondemand::document>); SZ(simdjson_result<ondemand::value>);
  SZ(simdjson_error); SZ(internal::dom_parser_implementation);
  printf("builtin %s active %s\n", builtin_implementation()->name().c_str(), get_active_implementation()->name().c_str());
  for (auto impl : get_available_implementations()) printf("avail %s %s supported=%d\n", impl->name().c_str(), impl->description().c_str(), impl->supported_by_runtime_system());
  for (int e = 0; e < NUM_ERROR_CODES; e++) printf("err %d %s\n", e, error_message(error_code(e)));
  dom::parser p;
  auto r = p.parse(R"({"a": 1.5, "s": "héllo", "arr": [1,2,3]})"_padded);
  printf("parse err %d\n", r.error());
  double d; auto e2 = r["a"].get_double().get(d); printf("a=%g err=%d\n", d, e2);
  auto miss = r["zz"].get_double(); printf("missing err=%d (%s)\n", miss.error(), error_message(miss.error()));
  std::string_view sv; r["s"].get_string().get(sv); printf("s=%.*s len=%zu\n", int(sv.size()), sv.data(), sv.size());
  try { double x = r["s"].get_double(); (void)x; } catch (simdjson_error &ex) { printf("threw %d %s\n", ex.error(), ex.what()); }
  ondemand::parser op; padded_string ps(std::string_view(R"({"x": [10, 20, 30], "name": "zoe"})"));
  ondemand::document doc = op.iterate(ps);
  int64_t sum = 0; for (auto v : doc["x"]) sum += int64_t(v);
  printf("ondemand sum=%lld\n", (long long)sum);
  printf("padded_string len %zu cap>=len+%d\n", ps.size(), SIMDJSON_PADDING);
  printf("offsetof first/second in simdjson_result<double>: pair layout first@0 second@%zu\n", sizeof(double));
}
