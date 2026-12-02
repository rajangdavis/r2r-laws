# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "tmpdir"
require "laws"

# The laws of the setting resolver (r2r-core settings/runtime.rs): flag, then environment variable, then default. The law
# bodies are raw Rust over the runtime module `settings`, so they go straight to Laws::Proptest.law as law records (the
# `law` block form needs a dialect body compiler, which the runtime has none of). The text assertions always run. With
# LAWS_CARGO=1 (make check-build) the real runtime and these laws are written into a fixture crate and `cargo test` runs them.
class TestSettingsLaws < Minitest::Test
  OPT = ->(name, extra = {}) { { "name" => name, "type" => "string", "optional" => true }.merge(extra) }
  CALL = 'settings::resolve("port", flag.as_deref(), "APP_PORT", env.as_deref(), dflt.as_deref())'
  THREE = [OPT.("flag"), OPT.("env"), OPT.("dflt")].freeze

  def law(name, params, expr, locals: ["let r = #{CALL};"])
    { "name" => name, "params" => params, "cases" => 256, "body" => { "locals" => locals, "expr" => expr } }
  end

  LAWS = [
    ["flag_wins", THREE, "match &flag { Some(f) => matches!(&r, Ok(x) if &x.value == f), None => true }"],
    ["env_beats_default", THREE,
     "match (&flag, &env) { (None, Some(e)) => matches!(&r, Ok(x) if &x.value == e && x.warning.is_none()), _ => true }"],
    ["default_when_neither", THREE,
     "match (&flag, &env, &dflt) { (None, None, Some(d)) => matches!(&r, Ok(x) if &x.value == d && x.warning.is_none()), _ => true }"],
    ["warning_exactly_when_both", THREE,
     "match &r { Ok(x) => x.warning.is_some() == (flag.is_some() && env.is_some()) && match (&flag, &env, &x.warning) { " \
     '(Some(f), Some(e), Some(w)) => *w == format!("--port {f} overrides APP_PORT={e}"), _ => true }, Err(_) => true }'],
    ["never_ok_without_a_source", THREE,
     "r.is_ok() == (flag.is_some() || env.is_some() || dflt.is_some()) && match &r { Err(e) => e == \"set --port or APP_PORT\", _ => true }"]
  ].freeze

  # A value that does not parse is an error naming its own source, even when a lower source would have parsed.
  TYPED = [
    ["bad_flag_never_falls_to_env",
     [{ "name" => "flag", "type" => "string", "pattern" => "[a-z]{1,8}" }, { "name" => "env", "type" => "string", "pattern" => "[0-9]{1,4}" }],
     "match settings::parse::<u16>(&r) { Err(e) => e.starts_with(\"--port:\") && !e.contains(\"APP_PORT\"), Ok(_) => false }",
     ['let r = settings::resolve("port", Some(flag.as_str()), "APP_PORT", Some(env.as_str()), None)?;']],
    ["bad_env_never_falls_to_default",
     [{ "name" => "env", "type" => "string", "pattern" => "[a-z]{1,8}" }],
     "match settings::parse::<u16>(&r) { Err(e) => e.starts_with(\"APP_PORT:\") && !e.contains(\"default\"), Ok(_) => false }",
     ['let r = settings::resolve("port", None, "APP_PORT", Some(env.as_str()), Some("80"))?;']]
  ].freeze

  def laws
    LAWS.map { |n, p, e| law(n, p, e) } + TYPED.map { |n, p, e, l| law(n, p, e, locals: l) }
  end

  def rust
    laws.flat_map { |l| Laws::Proptest.law(l, at: "test_settings_laws.rb") }
  end

  def test_every_law_is_emitted
    text = rust.join("\n")
    (LAWS + TYPED).each { |n, *| assert_includes text, "fn #{n}()" }
    assert_includes text, "fn law_flag_wins(flag: Option<String>, env: Option<String>, dflt: Option<String>)"
  end

  def runtime
    core = File.expand_path("../../r2r-core/lib/r2r_core/settings", __dir__)
    skip "r2r-core is not beside r2r-laws" unless File.exist?("#{core}.rb")
    require core
    R2rCore::Settings.runtime
  end

  def test_the_runtime_does_not_read_the_environment
    refute_match(/std::env|env::var/, runtime)
  end

  def test_cargo_runs_the_laws_against_the_real_runtime
    skip "set LAWS_CARGO=1 (make check-build) to build the fixture crate" unless ENV["LAWS_CARGO"] == "1"
    Dir.mktmpdir("settings-laws") do |dir|
      Dir.mkdir(File.join(dir, "src"))
      File.write(File.join(dir, "Cargo.toml"), <<~TOML)
        [package]
        name = "settings_fixture"
        version = "0.0.0"
        edition = "2021"

        [dev-dependencies]
        proptest = "=1.12.0"
      TOML
      lib = [runtime, "#[cfg(test)]", "mod laws_settings {", "    use super::*;", *Laws::Proptest.prelude(seed_env: "SETTINGS_SEED"),
             *rust, "}", ""]
      File.write(File.join(dir, "src", "lib.rs"), lib.join("\n"))
      out, st = Open3.capture2e("cargo", "test", "--quiet", chdir: dir)
      assert st.success?, out.lines.last(40).join
    end
  end
end
