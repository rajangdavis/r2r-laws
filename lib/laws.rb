# frozen_string_literal: true

# Laws: boolean properties over typed input domains, compiled to Rust property tests.
#
# Dialect-neutral by rule: nothing under lib/laws/ may name a dialect or its concepts (test/test_laws_layering.rb).
# A dialect gives it domains (Laws::Domain), a body compiler and an error reporter (Laws::Decl), and places the
# emitted tests in its crate (Laws::Proptest).
module Laws
  RUST_ESC = { "\\" => "\\\\", "\"" => "\\\"", "\n" => "\\n", "\r" => "\\r", "\t" => "\\t", "\x00" => "\\0" }.freeze

  def self.esc(str) = str.gsub(/[\\"\n\r\t\x00]/, RUST_ESC)
  def self.rstr(str) = "\"#{esc(str)}\""
end

require_relative "laws/domain"
require_relative "laws/decl"
require_relative "laws/proptest"
require_relative "laws/wire"
