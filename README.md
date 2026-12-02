# r2r-laws

Dialect-neutral property-based testing for the `r2r` Ruby*-to-Rust compiler ecosystem. `r2r-laws` compiles `law` declarations over typed input domains — and `r2r1` binary wire codec invariants — into deterministic, seeded Rust `proptest` test suites executed under `cargo test --locked`.

The top-level Ruby module is `Laws`.

## Strict Dialect-Neutrality Contract

`r2r-laws` never imports `r2r-core` or any dialect gem, and nothing under `lib/laws/` may name a dialect or dialect-specific concept (`axum`, `clap`, `gpui`, `route`, `handler`, `argv`, `command`, `window`, etc.).

`test/test_laws_layering.rb` enforces this on every `make check-fast` run by:
1. Scanning every line of `lib/laws.rb` and `lib/laws/**/*.rb` against a forbidden-identifier regex.
2. Spawning clean Ruby subprocesses that `require "laws"` standalone and verify both `Laws::Domain.strategy` and end-to-end `Laws::Decl.read` -> `Laws::Proptest.law` code generation.

## Modules (`lib/laws/`)

### `Laws::Domain` (`lib/laws/domain.rb`)

Maps plain string-keyed domain records to Rust types (`Laws::Domain.rust_type`) and `proptest` strategies (`Laws::Domain.strategy`):

- **Scalars (`TYPES`):** `string` (`String`), `i32`, `i64`, `f64`, `bool`.
- **Lists (`LISTS`):** `string_list` (`Vec<String>`), `i64_list` (`Vec<i64>`), `f64_list` (`Vec<f64>`).
- **Recognized keys (`KEYS`):** `name`, `type`, `optional` (`Option<T>`), `default`, `min`, `max`, `enum`, `pattern` (matched in full), `min_length`, `max_length` (characters, default cap `MAX_STRING = 32`), `min_items`, `max_items` (default cap `MAX_LIST = 8`).
- `Laws::Domain.of(record)` slices a dialect's richer field hash down to `KEYS` so dialect metadata never leaks into law records.

### `Laws::Decl` (`lib/laws/decl.rb`)

Parses and validates one `law :name, forall: :Struct, cases: N do |a, b| ... end` declaration into a plain law record (`DEFAULT_CASES = 256`, `MAX_PARAMS = 12` matching `proptest`'s largest tuple strategy):

- **Example laws** (omitting `forall:`) run once and take zero block parameters (`cases:` is refused without `forall:`).
- **Quantified laws** (`forall: :Struct`) resolve each block parameter against the struct's fields via the dialect-supplied `resolve:` callback, validate duplicates and parameter names via `diag:`, and lower the boolean body via `compile:`.

### `Laws::Proptest` (`lib/laws/proptest.rb`)

Emits Rust `proptest` tests (`VERSION = "1"`) for `cargo test`:

- `Laws::Proptest.prelude(seed_env:)` emits imports and a deterministic `runner(name, cases)` using an FNV-1a hash of the law name as a fixed `RngSeed::Fixed(seed)` so every run is reproducible. Set `<SEED_ENV>=<u64>` (e.g. `CLAP_DSL_SEED=42`) to explore a different seed.
- `Laws::Proptest.law(record, at: "file.rbst:LINE")` emits `fn law_<name>(...) -> Result<bool, String>` and a `#[test]` that drives it through `Laws::Proptest.strategies(domains)`.
- **Minimal shrunk counterexamples:** On failure, `Laws::Proptest.report` panics with `proptest`'s shrunk minimal failing input and the originating `.rbst` file and line number.

### `Laws::Wire` (`lib/laws/wire.rb`)

Generates exhaustive Rust `proptest` and deterministic verification suites for [`R2rCore::Wire`](https://github.com/rajangdavis/r2r-core/blob/main/docs/compose.md) (`r2r1` binary frames: `fingerprint | length | payload | CRC-32`):

- **Property tests (`CASES`):** `round_trip` (256), `reencode` (512), `bit_flip` (24), `truncation` (64), `random_bytes` (1024).
- **Structural & safety checks:** Pins `FINGERPRINT`, exercises nested records, `list(Record)`, `map(V)`, recursive `max_depth` bounds (`depth_tests`), constraint violations (`violation_tests`), hand-written `golden` frame hex vectors, and `refused` malformed frames.

## Seeded `proptest` Workflow

1. Write `law` blocks in your `.rbst` file (or generate `Laws::Wire.tests` for wire records).
2. Run the dialect's test command (or `cargo test --locked` in the emitted crate). Each law runs `cases` inputs (default 256) using its deterministic per-law seed.
3. If a law fails, `proptest` shrinks the counterexample to the minimal failing input and prints the `.rbst` source line.
4. Re-run with a custom seed when fuzzing deeper: `MY_DSL_SEED=12345 cargo test --locked`.

## Development & Packaging

```sh
make check-fast      # Ruby dialect-neutrality layering and emission tests
make check-build     # Build and run Cargo proptests (test_wire_laws.rb, test_settings_laws.rb)
gem build r2r-laws.gemspec && gem install --no-document r2r-laws-0.1.0.gem
```

Dialects depend on `r2r-laws` with `spec.add_dependency "r2r-laws", "~> 0.1"` and, in local development, `gem "r2r-laws", path: "../r2r-laws"`. Tested on Ruby 4.0.7 (`.tool-versions`); gemspec requires Ruby `>= 3.3`.

## r2r Ecosystem

- **Kernel:** [`r2r-core`](https://github.com/rajangdavis/r2r-core) ([Architecture](https://github.com/rajangdavis/r2r-core/blob/main/docs/architecture.md) · [Compose & Wire](https://github.com/rajangdavis/r2r-core/blob/main/docs/compose.md) · [Body & Bindings](https://github.com/rajangdavis/r2r-core/blob/main/docs/body-and-bindings.md) · [LSP & Dialects](https://github.com/rajangdavis/r2r-core/blob/main/docs/lsp-and-dialects.md))
- **Dialects:** [`axum_dsl`](https://github.com/rajangdavis/axum_dsl) · [`rmcp_dsl`](https://github.com/rajangdavis/rmcp_dsl) · [`clap_dsl`](https://github.com/rajangdavis/clap_dsl) · [`gpui_dsl`](https://github.com/rajangdavis/gpui_dsl) · [`ratatui_dsl`](https://github.com/rajangdavis/ratatui_dsl) · [`jiff_dsl`](https://github.com/rajangdavis/jiff_dsl)

## License

GNU Affero General Public License, version 3 only (`AGPL-3.0-only`).
