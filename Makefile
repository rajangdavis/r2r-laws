.PHONY: test test-fast check check-fast check-build

# Ruby only: the layering test (no dialect named, loads and emits on its own).
test-fast:
	ruby -Ilib -Itest -e 'Dir.glob("test/test_*.rb").sort.each { |f| require "./#{f}" }'

# Also builds a fixture crate from the emitted wire codec and runs the wire laws under cargo (needs cargo and the
# proptest crate; the fixture pins proptest =1.12.0, the version in clap_dsl/lib/clap_dsl/vetted/Cargo.lock).
check-build:
	LAWS_CARGO=1 ruby -Ilib -Itest test/test_wire_laws.rb
	LAWS_CARGO=1 ruby -Ilib -Itest test/test_settings_laws.rb

# The names the raj-dev hooks call (dsl-check runs check-fast), same as the dialects.
check-fast: test-fast

check: test-fast

test: check
