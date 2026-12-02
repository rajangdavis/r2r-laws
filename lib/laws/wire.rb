# frozen_string_literal: true

module Laws
  # The laws of a wire codec (the r2r1 frame: fingerprint | length | payload | CRC-32) for one flat record, as Rust
  # tests. The record is the plain field hash ({"name", "fields" => [{"name", "type", "optional"}]}); the tests expect
  # the struct to have `FINGERPRINT`, `encode`, `decode`, `to_frame` and `from_frame`, and the runtime as `wire`
  # (`wire::Reader`, `wire::Refusal`, `wire::Fault`, `wire::frame`, `wire::crc32`, `wire::hex`), all in scope of the
  # test module (`use super::*;`) that follows Proptest.prelude. This file knows the contract, not the emitter.
  module Wire
    CASES = { "round_trip" => 256, "reencode" => 512, "bit_flip" => 24, "truncation" => 64, "random_bytes" => 1024 }.freeze

    module_function

    # `fingerprint_hex` pins the record's shape. `golden` is a list of { "value" => rust expression, "hex" => frame }
    # pairs: frames written down once, by hand, so the encoder is held to bytes it did not produce. `records` (name =>
    # record hash) are the records a field may nest (a record, `list(Record)` or `map(V)`). `refused` is a list of
    # { "hex" =>, "path" => (optional), "reason" => (optional) }: frames the decoder must refuse as malformed.
    def tests(record, fingerprint_hex:, golden: [], records: {}, refused: [])
      name = record["name"]
      records = records.merge(name => record)
      order = []
      walk(record, records, [], order)
      doms = order.to_h { |r| [r["name"], r["fields"].map { |f| domain(f, records) }] }
      doms.each do |rn, ds|
        ds.each { |d| (t = nested(d["tree"])) && cyclic?(rn, t, records) and d["cyc"] = true }
      end
      # a recursive generator builds chains up to min(max_depth, 4) records deep
      depth = [4, doms.values.flatten.filter_map { |d| d["max_depth"] }.min || 4].min - 1
      src = TEMPLATE.gsub("@T@", name).gsub("@FP@", fingerprint_hex)
      CASES.each { |law, n| src = src.gsub("@#{law.upcase}@", n.to_s) }
      src = src.gsub("wire_gen()", "wire_gen_#{name}()").gsub("wire_same(", "wire_same_#{name}(")
      lines = HELPERS.lines.map(&:chomp)
      order.each { |r| lines.concat(record_fns(r["name"], doms[r["name"]], depth)) }
      lines.concat(src.lines.map(&:chomp))
      order.each { |r| lines.concat(violation_tests(r["name"], doms[r["name"]]), depth_tests(r["name"], doms[r["name"]])) }
      refused.each_with_index { |x, i| lines.concat(refused_test(name, i + 1, x)) }
      golden.each_with_index { |g, i| lines.concat(golden_test(name, i + 1, g)) }
      lines
    end

    # The records a record nests, nested ones first and the record itself last. A cycle (a field naming a record on the
    # path) is followed once: it needs a `max_depth` field on it, and a field that can be empty, as in the core.
    # `edges[i]` is the field that led into `stack[i]`.
    def walk(rec, records, stack, order, edges = [nil])
      name = rec["name"]
      stack += [name]
      rec["fields"].each do |f|
        d = domain(f, records)
        n = nested(d["tree"]) or next
        edge = { esc: d["optional"] || %i[rlist map].include?(d["tree"][0]), bounded: !d["max_depth"].nil? }
        if (i = stack.index(n))
          close_cycle(stack, i, edges, edge)
        else
          walk(records.fetch(n), records, stack, order, edges + [edge])
        end
      end
      order << rec unless order.any? { |r| r["name"] == name }
    end

    def close_cycle(stack, i, edges, edge)
      path = (stack.drop(i) + [stack[i]]).join(" > ")
      on = edges.drop(i + 1) + [edge]
      raise ArgumentError, "wire: #{stack[i]} is recursive (#{path}): add `max_depth:` to a field on the cycle" unless on.any? { |e| e[:bounded] }
      return if on.any? { |e| e[:esc] }

      raise ArgumentError, "wire: #{path} cannot hold a finite value: every field on the cycle is required"
    end

    # Whether a field of `owner` naming `target` is on a cycle: target is owner or reaches it.
    def cyclic?(owner, target, records)
      seen = []
      todo = [target]
      until todo.empty?
        t = todo.pop
        return true if t == owner
        next if seen.include?(t)

        seen << t
        records.fetch(t)["fields"].each { |f| (n = nested(domain(f, records)["tree"])) && todo << n }
      end
      false
    end

    def nested(tree) = tree[0] == :map ? nested(tree[1]) : (tree[1] if %i[record rlist].include?(tree[0]))

    # The type as a tree: [:scalar, t] [:list, t] [:record, N] [:rlist, N] [:map, tree]; nil when off the wire.
    def parse(type, records)
      return [:scalar, type] if Domain::TYPES.key?(type)
      return [:list, type] if Domain::LISTS.key?(type)

      if (m = type.match(/\Alist\((.+)\)\z/))
        [:rlist, m[1]] if records.key?(m[1])
      elsif (m = type.match(/\Amap\((.+)\)\z/))
        inner = parse(m[1], records)
        [:map, inner] if inner && %i[scalar list record].include?(inner[0])
      elsif records.key?(type)
        [:record, type]
      end
    end

    # Name, type tree, optionality and the constraints the wire checks on decode.
    def domain(field, records = {})
      type = field["type"].to_s
      optional = field["optional"] ? true : false
      if type.end_with?("?")
        type = type.chomp("?")
        optional = true
      elsif (m = type.match(/\Aopt<(.+)>\z/))
        type = m[1]
        optional = true
      end
      tree = parse(type, records) or raise ArgumentError, "wire: #{field['name']}: type `#{field['type']}` is not on the wire"
      raise ArgumentError, "wire: #{field['name']}: `pattern:` is not on the wire" if field["pattern"]

      c = field.slice(*CKEYS).reject { |_, v| v.nil? }
      { "name" => field["name"].to_s, "type" => type, "tree" => tree, "optional" => optional, "c" => c,
        "max_depth" => field["max_depth"] }
    end

    # The generator and the equality of one record (the wire's: every NaN is one value).
    # A record on a cycle gets `wire_gen_N_d(d)` (boxed strategies, `d` more records below it) and `wire_gen_N()`.
    def record_fns(name, ds, depth = 0)
      names = ds.map { |d| d["name"] }
      same = ds.map { |d| "(#{same_field(d)})" }.join(" && ")
      body = "#{Proptest.tuple(ds.map { |d| d["cyc"] ? cyc_strategy(d) : strategy(d) })}" \
             ".prop_map(|#{Proptest.tuple(names)}| #{name} { #{names.join(', ')} })"
      gen = if ds.any? { |d| d["cyc"] }
              ["#[allow(non_snake_case)]", "fn wire_gen_#{name}_d(d: u32) -> BoxedStrategy<#{name}> {", "    #{body}.boxed()", "}", "",
               "#[allow(non_snake_case)]", "fn wire_gen_#{name}() -> BoxedStrategy<#{name}> {", "    wire_gen_#{name}_d(#{depth})", "}"]
            else
              ["#[allow(non_snake_case)]", "fn wire_gen_#{name}() -> impl Strategy<Value = #{name}> {", "    #{body}", "}"]
            end
      [*gen, "", "#[allow(non_snake_case)]", "fn wire_same_#{name}(a: &#{name}, b: &#{name}) -> bool {", "    #{same}", "}", ""]
    end

    # Whether a cyclic field can be empty by itself (optional, a list without min_items, a map).
    def escapes?(d) = d["optional"] || d["tree"][0] == :map || (d["tree"][0] == :rlist && d["c"]["min_items"].to_i.zero?)

    # A field on a cycle: the recursion goes one record down (`d - 1`), and at depth 0 an escaping field is empty.
    def cyc_strategy(d)
      tree = d["tree"]
      nxt = "wire_gen_#{nested(tree)}_d(d.saturating_sub(1))"
      lo = d["c"]["min_items"] || 0
      inner, cut = case tree[0]
                   when :record then ["#{nxt}.prop_map(Box::new)", "None"]
                   when :rlist
                     ["proptest::collection::vec(#{nxt}, #{lo}..=#{d['c']['max_items'] || [lo, Domain::MAX_LIST].max})", "Vec::new()"]
                   else ["proptest::collection::btree_map(any::<String>(), #{nxt}, 0..=8)", "std::collections::BTreeMap::new()"]
                   end
      return "#{d['optional'] ? "proptest::option::of(#{inner})" : inner}.boxed()" unless escapes?(d)

      full = d["optional"] ? "proptest::option::of(#{inner})" : inner
      "if d == 0 { Just(#{d['optional'] ? 'None' : cut}).boxed() } else { #{full}.boxed() }"
    end

    # Per `max_depth` field that names its own record and can be empty: a chain of N records decodes, N + 1 is refused.
    def depth_tests(rec, ds)
      ds.select { |d| d["max_depth"] && nested(d["tree"]) == rec && escapes?(d) }.flat_map do |d|
        n = d["max_depth"]
        f = d["name"]
        wrap = case d["tree"][0]
               when :record then "Box::new(cur)"
               when :rlist then "vec![cur]"
               else "std::collections::BTreeMap::from([(\"k\".to_string(), cur)])"
               end
        empty = d["optional"] ? "None" : (d["tree"][0] == :rlist ? "Vec::new()" : "Default::default()")
        fn = "wire_violation_#{rec}_#{f}_max_depth"
        ["#[allow(non_snake_case)]", "fn wire_deep_#{rec}_#{f}(base: &#{rec}, n: usize) -> #{rec} {", "    let mut cur = base.clone();",
         "    cur.#{f} = #{empty};", "    for _ in 1..n {", "        let mut w = base.clone();",
         "        w.#{f} = #{d['optional'] ? "Some(#{wrap})" : wrap};", "        cur = w;", "    }", "    cur", "}", "",
         "#[test]", "#[allow(non_snake_case)]", "fn #{fn}() {", "    let mut r = runner(#{Laws.rstr(fn)}, 16);",
         "    let res = r.run(&wire_gen_#{rec}(), |base| {",
         "        let ok = wire_deep_#{rec}_#{f}(&base, #{n});",
         "        let d = #{rec}::decode(&ok.encode()).map_err(|e| TestCaseError::fail(format!(\"#{n} records deep refused: {e:?}\")))?;",
         "        prop_assert!(wire_same_#{rec}(&d, &ok), \"#{n} records deep changed on the round trip\");",
         "        let v = wire_deep_#{rec}_#{f}(&base, #{n + 1});",
         "        match #{rec}::decode(&v.encode()) {",
         "            Err(wire::Fault::Malformed { path, .. }) if path.starts_with(#{Laws.rstr(f)}) => Ok(()),",
         "            other => Err(TestCaseError::fail(format!(\"#{n + 1} records deep gave {other:?}\"))),",
         "        }", "    });", *Proptest.report("wire violation #{rec}.#{f} max_depth"), "}", ""]
      end
    end

    def strategy(d)
      s = tree_strategy(d["tree"], d["c"])
      d["optional"] ? "proptest::option::of(#{s})" : s
    end

    def tree_strategy(tree, c)
      case tree[0]
      when :scalar, :list then Domain.strategy({ "type" => tree[1] }.merge(c))
      when :record then "wire_gen_#{tree[1]}()"
      when :rlist
        lo = c["min_items"] || 0
        "proptest::collection::vec(wire_gen_#{tree[1]}(), #{lo}..=#{c['max_items'] || [lo, Domain::MAX_LIST].max})"
      when :map then "proptest::collection::btree_map(any::<String>(), #{tree_strategy(tree[1], c)}, 0..=8)"
      end
    end

    # A Rust condition that two values of the field are equal bit for bit (every NaN is one value on the wire).
    def same_field(d)
      n = d["name"]
      return eq(d["tree"], d["optional"], "(&a.#{n})", "(&b.#{n})", 0) unless %i[scalar list].include?(d["tree"][0])
      return "a.#{n} == b.#{n}" unless d["type"].start_with?("f64")

      bits = ->(x) { "#{x}.iter().copied().map(wire_fb).collect::<Vec<_>>()" }
      case [d["type"] == "f64_list", d["optional"]]
      when [false, false] then "wire_fb(a.#{n}) == wire_fb(b.#{n})"
      when [false, true] then "a.#{n}.map(wire_fb) == b.#{n}.map(wire_fb)"
      when [true, false] then "#{bits.("a.#{n}")} == #{bits.("b.#{n}")}"
      else "a.#{n}.as_ref().map(|l| #{bits.("l")}) == b.#{n}.as_ref().map(|l| #{bits.("l")})"
      end
    end

    # Equality of two references `x` and `y` of a value of `tree`; `n` keeps closure names apart.
    def eq(tree, optional, x, y, n)
      p = "p#{n}"
      q = "q#{n}"
      if optional
        return "match (#{x}, #{y}) { (Some(#{p}), Some(#{q})) => #{eq(tree, false, p, q, n + 1)}, (None, None) => true, _ => false }"
      end

      all = ->(pat, body) { "#{x}.len() == #{y}.len() && #{x}.iter().zip(#{y}.iter()).all(|#{pat}| #{body})" }
      case tree[0]
      when :scalar then tree[1] == "f64" ? "wire_fb(*#{x}) == wire_fb(*#{y})" : "#{x} == #{y}"
      when :list then tree[1] == "f64_list" ? all.("(#{p}, #{q})", "wire_fb(*#{p}) == wire_fb(*#{q})") : "#{x} == #{y}"
      when :record then "wire_same_#{tree[1]}(#{x}, #{y})"
      when :rlist then all.("(#{p}, #{q})", "wire_same_#{tree[1]}(#{p}, #{q})")
      when :map then all.("((k#{n}, #{p}), (l#{n}, #{q}))", "k#{n} == l#{n} && #{eq(tree[1], false, p, q, n + 1)}")
      end
    end

    # Per record: a valid value with one field broken must be refused by `decode` at that field.
    def violation_tests(rec, ds)
      ds.flat_map do |d|
        bads(d["tree"], d["c"], "").flat_map do |label, expr, elem|
          fn = "wire_violation_#{rec}_#{d['name']}_#{label}"
          strat, pat = elem ? ["(wire_gen_#{rec}(), wire_gen_#{elem}())", "(mut v, e)"] : ["wire_gen_#{rec}()", "mut v"]
          ["#[test]", "#[allow(non_snake_case)]", "fn #{fn}() {", "    let mut r = runner(#{Laws.rstr(fn)}, 32);",
           "    let res = r.run(&#{strat}, |#{pat}| {",
           "        v.#{d['name']} = #{d['optional'] ? "Some(#{expr})" : expr};",
           "        match #{rec}::decode(&v.encode()) {",
           "            Err(wire::Fault::Malformed { path, .. }) if path.starts_with(#{Laws.rstr(d['name'])}) => Ok(()),",
           "            other => Err(TestCaseError::fail(format!(\"#{label} gave {other:?}\"))),",
           "        }", "    });", *Proptest.report("wire violation #{rec}.#{d['name']} #{label}"), "}", ""]
        end
      end
    end

    ZERO = { "string" => "String::new()", "i64" => "0i64", "f64" => "0.0f64" }.freeze

    # [label, rust expression of a value breaking a constraint, record whose value `e` the expression needs] for a field.
    def bads(tree, c, pre)
      case tree[0]
      when :scalar then scalar_bads(tree[1], c, pre)
      when :list
        elem = Domain::LISTS.fetch(tree[1])
        item_bads(c, pre, ZERO.fetch(elem)) + scalar_bads(elem, c, "#{pre}item_").map { |l, e| [l, "vec![#{e}]"] }
      when :rlist then item_bads(c, pre, "e.clone()").map { |l, e| [l, e, tree[1]] }
      when :map
        bads(tree[1], c, "#{pre}value_").map { |l, e| [l, "std::collections::BTreeMap::from([(\"k\".to_string(), #{e})])"] }
      else []
      end
    end

    def item_bads(c, pre, elem)
      out = []
      out << ["#{pre}min_items", "Vec::new()"] if c["min_items"].to_i > 0
      out << ["#{pre}max_items", "vec![#{elem}; #{c['max_items'] + 1}]"] if c.key?("max_items")
      out
    end

    def scalar_bads(type, c, pre)
      out = []
      case type
      when "i32", "i64"
        out << ["#{pre}min", "#{c['min'].to_i - 1}#{type}"] if c.key?("min")
        out << ["#{pre}max", "#{c['max'].to_i + 1}#{type}"] if c.key?("max")
      when "f64"
        out << ["#{pre}min", "f64::NEG_INFINITY"] if c.key?("min")
        out << ["#{pre}max", "f64::INFINITY"] if c.key?("max")
      when "string"
        out << ["#{pre}min_length", "\"x\".repeat(#{c['min_length'] - 1})"] if c["min_length"].to_i > 0
        out << ["#{pre}max_length", "\"x\".repeat(#{c['max_length'] + 1})"] if c.key?("max_length")
        out << ["#{pre}enum", "#{Laws.rstr("~#{c['enum'].join('|')}")}.to_string()"] if c["enum"]
      end
      out
    end

    def refused_test(name, idx, x)
      arm = if x["path"]
              "Err(wire::Refusal::Malformed { path, .. }) if path.starts_with(#{Laws.rstr(x['path'])}) => {}"
            else
              "Err(wire::Refusal::Malformed { .. }) => {}"
            end
      [*(x["reason"] ? ["// #{x['reason'].to_s.gsub(/\s+/, ' ')}"] : []), "#[test]", "fn wire_refused_#{idx}() {",
       "    let f = wire_unhex(#{Laws.rstr(x['hex'])});", "    match #{name}::from_frame(&f) {", "        #{arm}",
       "        other => panic!(\"refused frame #{idx} gave {other:?}\"),", "    }", "}", ""]
    end

    def golden_test(name, idx, g)
      ["    #[test]", "    fn wire_golden_#{idx}() {", "        let v = #{g['value']};",
       "        assert_eq!(wire::hex(&v.to_frame()), #{Laws.rstr(g['hex'])});",
       "        let d = #{name}::from_frame(&wire_unhex(#{Laws.rstr(g['hex'])})).expect(\"the golden frame decodes\");",
       "        assert!(wire_same_#{name}(&d, &v));", "    }", ""]
    end

    CKEYS = (Domain::KEYS - %w[name type optional default]).freeze

    HELPERS = <<~'RS'
      fn wire_fb(x: f64) -> u64 {
          if x.is_nan() { 0x7ff8000000000000 } else { x.to_bits() }
      }

      fn wire_unhex(s: &str) -> Vec<u8> {
          (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).expect("hex")).collect()
      }

    RS

    TEMPLATE = <<~'RS'
      // wire laws for @T@ (shape fingerprint @FP@)
      #[test]
      fn wire_fingerprint_is_pinned() {
          assert_eq!(wire::hex(&@T@::FINGERPRINT), "@FP@");
      }

      // bitwise: the decoded value is the encoded one (NaNs compare as the one NaN the wire has)
      #[test]
      fn wire_round_trip() {
          let mut r = runner("wire_round_trip", @ROUND_TRIP@);
          let res = r.run(&wire_gen(), |v| {
              let b = v.encode();
              let d = @T@::decode(&b).map_err(|e| TestCaseError::fail(format!("decode refused its own encoding: {e:?}")))?;
              prop_assert!(wire_same(&d, &v), "payload round trip changed the value: {:?}", d);
              prop_assert_eq!(d.encode(), b);
              let f = v.to_frame();
              let d = @T@::from_frame(&f).map_err(|e| TestCaseError::fail(format!("from_frame refused its own frame: {e}")))?;
              prop_assert!(wire_same(&d, &v), "frame round trip changed the value: {:?}", d);
              Ok(())
          });
          match res {
              Ok(()) => {}
              Err(proptest::test_runner::TestError::Fail(why, input)) => panic!("wire round_trip: {why}\n  minimal failing input: {input:?}"),
              Err(e) => panic!("wire round_trip: {e}"),
          }
      }

      // decode(b) = Ok(v) implies encode(v) == b, for valid payloads and frames with a few bytes overwritten, inserted or removed
      #[test]
      fn wire_reencode() {
          let mut r = runner("wire_reencode", @REENCODE@);
          let strat = (wire_gen(), proptest::collection::vec((any::<usize>(), any::<u8>()), 1..4));
          let res = r.run(&strat, |(v, muts)| {
              let mut b = v.encode();
              for (i, x) in muts {
                  let k = i / 3;
                  match i % 3 {
                      0 => { if !b.is_empty() { let at = k % b.len(); b[at] = x; } }
                      1 => { let at = k % (b.len() + 1); b.insert(at, x); }
                      _ => { if !b.is_empty() { let at = k % b.len(); b.remove(at); } }
                  }
              }
              if let Ok(d) = @T@::decode(&b) {
                  prop_assert_eq!(d.encode(), b.clone(), "decode accepted a payload encode would not write");
              }
              let fr = wire::frame(&@T@::FINGERPRINT, &b);
              if let Ok(d) = @T@::from_frame(&fr) {
                  prop_assert_eq!(d.to_frame(), fr, "from_frame accepted a frame to_frame would not write");
              }
              Ok(())
          });
          match res {
              Ok(()) => {}
              Err(proptest::test_runner::TestError::Fail(why, input)) => panic!("wire reencode: {why}\n  minimal failing input: {input:?}"),
              Err(e) => panic!("wire reencode: {e}"),
          }
      }

      // the listed non-canonical inputs, each refused
      #[test]
      fn wire_noncanonical_vectors() {
          assert!(wire::Reader::new(&[0x80, 0x00]).u64().is_err(), "overlong varint");
          assert!(wire::Reader::new(&[0xff; 10]).u64().is_err(), "varint with no end");
          assert!(wire::Reader::new(&[0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02]).u64().is_err(), "varint over 64 bits");
          assert!(wire::Reader::new(&0x7ff8000000000001u64.to_le_bytes()).f64().is_err(), "non-canonical NaN");
          assert!(wire::Reader::new(&0xfff8000000000000u64.to_le_bytes()).f64().is_err(), "negative NaN");
          assert!(wire::Reader::new(&wire::NAN_BITS.to_le_bytes()).f64().expect("the canonical NaN reads").is_nan());
          assert!(wire::Reader::new(&[2]).bool().is_err(), "bool byte 2");
          assert!(wire::Reader::new(&[2]).tag().is_err(), "option tag 2");
          assert!(wire::Reader::new(&[0xff, 0xff, 0xff, 0xff, 0x0f]).count(1).is_err(), "count beyond the input");
          let mut big = Vec::new();
          wire::put_i64(&mut big, i64::from(i32::MAX) + 1);
          assert!(wire::Reader::new(&big).i32().is_err(), "i32 out of range");
          assert_eq!(wire::crc32(b"123456789"), 0xcbf43926, "CRC-32 IEEE check value");
          let mut neg = Vec::new();
          wire::put_f64(&mut neg, -0.0);
          assert_eq!(wire::Reader::new(&neg).f64().expect("-0.0 reads").to_bits(), (-0.0f64).to_bits(), "-0.0 is kept");
      }

      // bytes after the payload, or after the frame, are refused
      #[test]
      fn wire_trailing_bytes() {
          let mut r = runner("wire_trailing_bytes", 64);
          let res = r.run(&wire_gen(), |v| {
              let mut b = v.encode();
              b.push(0);
              prop_assert!(matches!(@T@::decode(&b), Err(wire::Fault::Trailing { extra: 1 })), "a trailing byte is refused");
              let mut f = v.to_frame();
              f.push(0);
              prop_assert!(matches!(@T@::from_frame(&f), Err(wire::Refusal::Trailing { extra: 1, .. })), "a trailing byte in a frame is refused");
              Ok(())
          });
          match res {
              Ok(()) => {}
              Err(proptest::test_runner::TestError::Fail(why, input)) => panic!("wire trailing: {why}\n  minimal failing input: {input:?}"),
              Err(e) => panic!("wire trailing: {e}"),
          }
      }

      // a valid frame under another fingerprint is refused by name
      #[test]
      fn wire_fingerprint_mismatch() {
          let mut r = runner("wire_fingerprint_mismatch", 64);
          let res = r.run(&wire_gen(), |v| {
              let mut other = @T@::FINGERPRINT;
              other[0] ^= 1;
              let f = wire::frame(&other, &v.encode());
              prop_assert!(matches!(@T@::from_frame(&f), Err(wire::Refusal::Fingerprint { .. })), "a wrong fingerprint is refused");
              Ok(())
          });
          match res {
              Ok(()) => {}
              Err(proptest::test_runner::TestError::Fail(why, input)) => panic!("wire fingerprint: {why}\n  minimal failing input: {input:?}"),
              Err(e) => panic!("wire fingerprint: {e}"),
          }
      }

      // every single-bit flip is refused with a named reason; outside the length field it is always Checksum
      #[test]
      fn wire_bit_flip() {
          let mut r = runner("wire_bit_flip", @BIT_FLIP@);
          let res = r.run(&wire_gen(), |v| {
              let f = v.to_frame();
              let mut hi = 8;
              while f[hi] & 0x80 != 0 {
                  hi += 1;
              }
              for i in 0..f.len() {
                  for bit in 0..8u8 {
                      let mut g = f.clone();
                      g[i] ^= 1u8 << bit;
                      match @T@::from_frame(&g) {
                          Ok(_) => return Err(TestCaseError::fail(format!("flipping bit {bit} of byte {i} was accepted"))),
                          Err(e) => {
                              if !(8..=hi).contains(&i) && !matches!(e, wire::Refusal::Checksum { .. }) {
                                  return Err(TestCaseError::fail(format!("flipping bit {bit} of byte {i} gave {e}, not Checksum")));
                              }
                          }
                      }
                  }
              }
              Ok(())
          });
          match res {
              Ok(()) => {}
              Err(proptest::test_runner::TestError::Fail(why, input)) => panic!("wire bit_flip: {why}\n  minimal failing input: {input:?}"),
              Err(e) => panic!("wire bit_flip: {e}"),
          }
      }

      // every proper prefix of a frame is refused as Truncated
      #[test]
      fn wire_truncation() {
          let mut r = runner("wire_truncation", @TRUNCATION@);
          let res = r.run(&wire_gen(), |v| {
              let f = v.to_frame();
              for n in 0..f.len() {
                  match @T@::from_frame(&f[..n]) {
                      Err(wire::Refusal::Truncated { .. }) => {}
                      other => return Err(TestCaseError::fail(format!("a {n}-byte prefix gave {other:?}"))),
                  }
              }
              Ok(())
          });
          match res {
              Ok(()) => {}
              Err(proptest::test_runner::TestError::Fail(why, input)) => panic!("wire truncation: {why}\n  minimal failing input: {input:?}"),
              Err(e) => panic!("wire truncation: {e}"),
          }
      }

      // arbitrary bytes never panic; whatever is accepted re-encodes to the same bytes
      #[test]
      fn wire_random_bytes() {
          let mut r = runner("wire_random_bytes", @RANDOM_BYTES@);
          let res = r.run(&proptest::collection::vec(any::<u8>(), 0..64), |b| {
              let _ = @T@::decode(&b);
              if let Ok(v) = @T@::from_frame(&b) {
                  prop_assert_eq!(v.to_frame(), b);
              }
              Ok(())
          });
          match res {
              Ok(()) => {}
              Err(proptest::test_runner::TestError::Fail(why, input)) => panic!("wire random_bytes: {why}\n  minimal failing input: {input:?}"),
              Err(e) => panic!("wire random_bytes: {e}"),
          }
      }

    RS
  end
end
