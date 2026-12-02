// The arguments of one command of the Android model's tool: `--name value` pairs (repeatable),
// flags named as booleans, and positional arguments. Pure JDK, so a command that needs nothing else
// (PinCheck) compiles and is tested without AGP's libraries.
package rules_flutter.android;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

class ToolArgs {
  final Map<String, List<String>> named = new LinkedHashMap<>();
  final List<String> rest = new ArrayList<>();

  ToolArgs(List<String> args, List<String> booleans) {
    for (int i = 0; i < args.size(); i++) {
      String a = args.get(i);
      if (booleans.contains(a)) {
        named.computeIfAbsent(a, k -> new ArrayList<>()).add("true");
      } else if (a.startsWith("--")) {
        if (i + 1 >= args.size()) throw new IllegalArgumentException("missing value of " + a);
        named.computeIfAbsent(a, k -> new ArrayList<>()).add(args.get(++i));
      } else {
        rest.add(a);
      }
    }
  }

  boolean has(String name) {
    return named.containsKey(name);
  }

  String one(String name) {
    List<String> v = named.get(name);
    if (v == null) throw new IllegalArgumentException("missing " + name);
    return v.get(v.size() - 1);
  }

  String opt(String name) {
    List<String> v = named.get(name);
    return v == null ? null : v.get(v.size() - 1);
  }

  List<String> all(String name) {
    return named.getOrDefault(name, List.of());
  }
}
