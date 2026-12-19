// C++ reference for test_deep.jl. Build from packages/simdjson after a build (the
// checkout is .replibuild_cache/deps/simdjson):
//   S=../.replibuild_cache/deps/simdjson/singleheader
//   g++ -O2 -std=c++17 -I$S pm.cpp $S/simdjson.cpp -o /tmp/pm -pthread
#include "simdjson.h"
#include <cstdio>
using namespace simdjson;
int main() {
  dom::parser p;
  std::string json = std::string("{\"name\": \"") + std::string(300, 'B') + "\", \"n\": 1}";
  printf("std::string size %zu capacity %zu\n", json.size(), json.capacity());
  auto st = p.parse_many(json);
  printf("parse_many(std::string) error: %s\n", error_message(st.error()));
  std::string json2 = json; json2.reserve(json2.size() + SIMDJSON_PADDING);
  auto st2 = p.parse_many(json2);
  printf("parse_many(std::string with reserve) error: %s\n", error_message(st2.error()));
  padded_string_view v(json2);
  printf("padded_string_view(std::string) data==json2.data(): %d\n", v.data() == json2.data());
}
