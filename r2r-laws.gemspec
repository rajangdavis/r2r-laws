# frozen_string_literal: true

Gem::Specification.new do |spec|
  spec.name = "r2r-laws"
  spec.version = "0.1.0"
  spec.authors = ["rajangdavis"]
  spec.email = ["rajangdavis@gmail.com"]

  spec.summary = "Laws: boolean properties over typed input domains, compiled to Rust property tests."
  spec.description = "The dialect-neutral law library shared by the r2r Ruby DSL compilers: value domains " \
                     "(Laws::Domain), law declarations (Laws::Decl) and proptest emission (Laws::Proptest)."
  spec.required_ruby_version = ">= 3.3"
  spec.license = "AGPL-3.0-only"
  spec.metadata["rubygems_mfa_required"] = "true"
  spec.files = Dir["lib/**/*", "README.md", "LICENSE*"].select { |f| File.file?(f) }
  spec.require_paths = ["lib"]
end
