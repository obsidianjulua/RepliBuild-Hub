// C++ reference for test_deep.jl "On-Demand" (added 2026-12-13). Build from
// packages/simdjson after a build (the checkout is .replibuild_cache/deps/simdjson):
//   S=../.replibuild_cache/deps/simdjson/singleheader
//   g++ -O2 -std=c++17 -I$S od.cpp $S/simdjson.cpp -o /tmp/od -pthread
#include "simdjson.h"
#include <cstdio>
using namespace simdjson;
int main() {
  ondemand::parser p;
  padded_string ps(std::string("{\"x\": [10, 20, 30], \"name\": \"zo\\u00eb\", \"pi\": 3.25, \"s\": \"txt\"}"));
  ondemand::document d = p.iterate(ps);
  ondemand::value v = d.get_value();
  std::string_view a; auto e1 = v.find_field("name").get_string(false).get(a);
  printf("get_string(false): %.*s (%s)\n", int(a.size()), a.data(), error_message(e1));
  ondemand::document d2 = p.iterate(ps);
  std::string_view b; auto e2 = d2.get_value().find_field("name").get_string().get(b);
  printf("get_string(): %.*s (%s)\n", int(b.size()), b.data(), error_message(e2));
}
