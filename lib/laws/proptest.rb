# frozen_string_literal: true

module Laws
  # Law records -> Rust tests, run with proptest under `cargo test`. Each law becomes `fn law_<name>(..) ->
  # Result<bool, String>` plus a #[test] that feeds it generated values from its domains. Runs are seeded per law,
  # so they repeat exactly; a failure panics with the shrunk minimal input and the DSL line.
  module Proptest
    VERSION = "1" # the proptest crate the emitted tests use (a dev-dependency)

    module_function

    # The opening of the test module: imports and the seeded runner every test here uses.
    # `seed_env` names the variable that overrides the fixed seeds (one per dialect, e.g. FOO_DSL_SEED).
    def prelude(seed_env:)
      ["    use proptest::prelude::*;",
       "    use proptest::test_runner::{Config, RngSeed, TestCaseError, TestRunner};", "",
       "    /// A fixed seed per law, so a run is reproducible; #{seed_env}=<u64> overrides it.",
       "    fn runner(name: &str, cases: u32) -> TestRunner {",
       "        let seed = std::env::var(#{Laws.rstr(seed_env)}).ok().and_then(|s| s.parse().ok())",
       "            .unwrap_or_else(|| name.bytes().fold(0xcbf29ce484222325u64, |h, b| (h ^ b as u64).wrapping_mul(0x100000001b3)));",
       "        TestRunner::new(Config { cases, failure_persistence: None, rng_seed: RngSeed::Fixed(seed), ..Config::default() })",
       "    }", ""]
    end

    # A strategy tuple over domains, and the matching closure pattern. One element still needs the tuple comma.
    def tuple(items) = items.size == 1 ? "(#{items[0]},)" : "(#{items.join(', ')})"

    def strategies(domains) = tuple(domains.map { |d| Domain.strategy(d) })

    # Panics with proptest's shrunk (minimal) failing input, so the failure names a concrete case.
    # Expects the run's outcome in `res`.
    def report(what)
      msg = Laws.esc(what).gsub("{", "{{").gsub("}", "}}")
      ["        match res {",
       "            Ok(()) => {}",
       "            Err(proptest::test_runner::TestError::Fail(why, input)) => panic!(\"#{msg}: {why}\\n  minimal failing input: {input:?}\"),",
       "            Err(e) => panic!(\"#{msg}: {e}\"),",
       "        }"]
    end

    # `at` is "FILE:LINE" of the law, shown in failures.
    def law(l, at:)
      body = l["body"]
      params = l["params"].map { |d| "#{d['name']}: #{Domain.rust_type(d)}" }.join(", ")
      fn = ["    // law `#{l['name']}` (#{at})", "    fn law_#{l['name']}(#{params}) -> Result<bool, String> {",
            *body["locals"].map { |x| "        #{x}" }, "        Ok(#{body['expr']})", "    }", ""]
      if l["params"].empty?
        return fn + ["    #[test]", "    fn #{l['name']}() {",
                     "        match law_#{l['name']}() {",
                     "            Ok(true) => {}",
                     "            Ok(false) => panic!(\"law #{l['name']} (#{at}) does not hold\"),",
                     "            Err(e) => panic!(\"law #{l['name']} (#{at}) failed: {e}\"),",
                     "        }", "    }", ""]
      end

      names = l["params"].map { |d| d["name"] }
      fn + ["    #[test]", "    fn #{l['name']}() {",
            "        let mut r = runner(#{Laws.rstr(l['name'])}, #{l['cases']});",
            "        let res = r.run(&#{strategies(l['params'])}, |#{tuple(names)}| match law_#{l['name']}(#{names.join(', ')}) {",
            "            Ok(true) => Ok(()),",
            "            Ok(false) => Err(TestCaseError::fail(\"returned false\")),",
            "            Err(e) => Err(TestCaseError::fail(e)),",
            "        });",
            *report("law #{l['name']} (#{at}) does not hold"), "    }", ""]
    end
  end
end
