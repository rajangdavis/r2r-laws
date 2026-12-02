# frozen_string_literal: true

module Laws
  # A domain is the set of values one input may take, described as a plain record (string keys):
  #   "name", "type"  type is string | i32 | i64 | f64 | bool | string_list | i64_list | f64_list
  #   "optional"      the value may be absent (Rust Option)
  #   "default"       present when the input is left out; a defaulted list is never empty
  #   "min", "max"                    numbers
  #   "enum", "pattern"               strings ("pattern" is matched in full)
  #   "min_length", "max_length"      strings, counted in characters
  #   "min_items", "max_items"        lists
  # A dialect builds these from its own declarations; laws generate values from them.
  module Domain
    TYPES = { "string" => "String", "i32" => "i32", "i64" => "i64", "f64" => "f64", "bool" => "bool" }.freeze
    LISTS = { "string_list" => "string", "i64_list" => "i64", "f64_list" => "f64" }.freeze
    KEYS = %w[name type optional default min max enum pattern min_length max_length min_items max_items].freeze
    MAX_LIST = 8   # a list generates at most this many items unless max_items: says otherwise
    MAX_STRING = 32 # a length-bounded string with no max_length: generates at most this many characters

    module_function

    # Only the keys a domain has, so a dialect may pass its richer field record.
    def of(record) = record.slice(*KEYS)

    def list?(d) = LISTS.key?(d["type"])

    # The Rust type of one element (a list's item type, or the scalar itself).
    def scalar_rust(type) = TYPES.fetch(LISTS.fetch(type, type))

    # The Rust type of the value: Vec for a list, Option when optional.
    def rust_type(d)
      base = list?(d) ? "Vec<#{scalar_rust(d['type'])}>" : scalar_rust(d["type"])
      d["optional"] ? "Option<#{base}>" : base
    end

    # A proptest strategy producing exactly the values of the domain.
    def strategy(d)
      base = element_strategy(d, LISTS.fetch(d["type"], d["type"]))
      if list?(d)
        lo = d["min_items"] || 0
        lo = [lo, 1].max if d.key?("default") # an empty list cannot be written: the default would apply
        hi = d["max_items"] || [lo, MAX_LIST].max
        base = "proptest::collection::vec(#{base}, #{lo}..=#{hi})"
      end
      d["optional"] ? "proptest::option::of(#{base})" : base
    end

    def element_strategy(d, type)
      case type
      when "bool" then "any::<bool>()"
      when "i32", "i64"
        return "any::<#{type}>()" unless d.key?("min") || d.key?("max")

        lo = d.key?("min") ? "#{d['min']}#{type}" : "#{type}::MIN"
        hi = d.key?("max") ? "#{d['max']}#{type}" : "#{type}::MAX"
        "(#{lo}..=#{hi})"
      when "f64"
        return "any::<f64>()" unless d.key?("min") || d.key?("max")

        "(#{d.key?('min') ? "#{float(d['min'])}f64" : 'f64::MIN'}..=#{d.key?('max') ? "#{float(d['max'])}f64" : 'f64::MAX'})"
      when "string"
        if d["enum"]
          "proptest::sample::select(vec![#{d['enum'].map { |v| Laws.rstr(v) }.join(', ')}]).prop_map(|s: &str| s.to_string())"
        elsif d["pattern"]
          "proptest::string::string_regex(#{Laws.rstr(d['pattern'])}).expect(\"pattern: is a proptest-compatible regex\")"
        elsif d["min_length"] || d["max_length"]
          "proptest::collection::vec(any::<char>(), #{d['min_length'] || 0}..=#{d['max_length'] || MAX_STRING})" \
            ".prop_map(|cs| cs.into_iter().collect::<String>())"
        else
          "any::<String>()"
        end
      else
        raise ArgumentError, "no strategy for domain type #{type.inspect}"
      end
    end

    def float(v) = v.to_f.to_s
  end
end
