# frozen_string_literal: true

module Laws
  # Reads one `law :name, forall: :Struct, cases: N do |a, b| ... end` declaration into a law record.
  # The dialect supplies everything that is its own:
  #   diag:    answers bad(node, msg, word: nil, from: nil) by raising its compile error
  #   resolve: struct name -> { "name" =>, "fields" => [domain-ish records] }, or raises through diag
  #   compile: (label, names, domains) -> lowered body { "locals" =>, "expr" => } that ends in a bool
  # `params` are the block's positional parameter names, already parsed by the dialect.
  module Decl
    MAX_PARAMS = 12 # proptest's largest tuple strategy
    DEFAULT_CASES = 256

    module_function

    def read(node:, blk:, name:, forall:, cases:, params:, known:, diag:, resolve:, compile:)
      diag.bad(node, "duplicate law `#{name}`") if known.include?(name)
      diag.bad(node, "`cases:` needs `forall:`; an example law runs once") if cases && !forall
      diag.bad(node, "`cases:` must be at least 1") if cases && cases < 1
      diag.bad(blk.parameters, "a law takes at most #{MAX_PARAMS} parameters, got #{params.size}") if params.size > MAX_PARAMS
      domains = []
      if forall
        struct = resolve.call(forall)
        names = struct["fields"].map { |f| f["name"] }
        diag.bad(node, "law `#{name}` names no fields; write `do |#{names.first(2).join(', ')}|`") if params.empty?
        domains = params.map do |p|
          f = struct["fields"].find { |x| x["name"] == p } or
            diag.bad(blk.parameters, "`#{p}` is not a field of #{struct['name']} (fields: #{names.join(', ')})", word: p, from: names)
          Domain.of(f)
        end
      elsif !params.empty?
        diag.bad(blk.parameters, "an example law takes no parameters; add `forall: :Args` to quantify over inputs")
      end
      body = compile.call("law `#{name}`", params, domains)
      { "name" => name, "forall" => forall, "cases" => cases || DEFAULT_CASES, "params" => domains, "body" => body,
        "line" => node.location.start_line }
    end
  end
end
