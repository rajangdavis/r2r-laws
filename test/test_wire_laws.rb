# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "tmpdir"
require "zlib"
require "laws"

# Laws::Wire: the emitted Rust tests. The text assertions always run. With LAWS_CARGO=1 (make check-build) the real
# emitter and runtime from ../r2r-core are written into a fixture crate and `cargo test` runs these laws against them.
# The emitter is loaded by path here, in the test only: lib/laws still requires no dialect or core (layering test).
class TestWireLaws < Minitest::Test
  NOTE = { "name" => "Note", "fields" => [{ "name" => "id", "type" => "i64" }, { "name" => "body", "type" => "string?" },
                                          { "name" => "tags", "type" => "string_list", "max_items" => 3 }] }.freeze
  FP = "e3cf9b4a644deccd"

  # A golden frame written from the byte rules, not from the encoder: fingerprint, length, payload, CRC-32 LE.
  def frame_hex(payload_hex, fp = FP)
    head = fp + format("%02x", payload_hex.size / 2) + payload_hex
    head + [Zlib.crc32([head].pack("H*"))].pack("V").unpack1("H*")
  end

  GOLDEN = [
    { "value" => "Note { id: 0, body: None, tags: vec![] }", "payload" => "000000" },
    { "value" => 'Note { id: -1, body: Some("a".to_string()), tags: vec!["b".to_string()] }', "payload" => "01010161010162" },
    { "value" => 'Note { id: i64::MAX, body: Some(String::new()), tags: vec!["\u{e9}".to_string()] }',
      "payload" => "feffffffffffffffff01" "0100" "0102c3a9" }
  ].freeze

  def golden = GOLDEN.map { |g| { "value" => g["value"], "hex" => frame_hex(g["payload"]) } }

  def rust(record = NOTE) = Laws::Wire.tests(record, fingerprint_hex: FP, golden: golden).join("\n")

  USER = { "name" => "User", "fields" => [{ "name" => "name", "type" => "string", "min_length" => 1, "max_length" => 8 }] }.freeze
  POST = { "name" => "Post", "fields" => [{ "name" => "author", "type" => "User" },
                                          { "name" => "replies", "type" => "list(User)", "max_items" => 2 },
                                          { "name" => "meta", "type" => "map(i64)", "max" => 9 }] }.freeze
  RECORDS = { "User" => USER }.freeze
  # The pinned a9cc58966531d0f5 of the earlier plan names a fixture that is not recorded anywhere; this is what the core
  # computes for this Post (printf %s SHAPE | sha256sum | cut -c1-16).
  POST_FP = "d7c31a7179ebe6c0"
  UA = "Post { author: User { name: \"a\".to_string() }, replies: vec![], meta: Default::default() }"
  UB = "Post { author: User { name: \"a\".to_string() }, replies: vec![User { name: \"b\".to_string() }], " \
       "meta: std::collections::BTreeMap::from([(\"x\".to_string(), 1), (\"y\".to_string(), 2)]) }"
  POST_GOLDEN = [{ "value" => UA, "payload" => "01610000" },
                 { "value" => UB, "payload" => "016101016202017802017904" }].freeze
  # Hand-written bytes: payload hex => path the refusal names (nil: any malformed payload).
  POST_REFUSED = [["016100020179040178" "02", "meta", "map keys out of order"],
                  ["01610002017802017804", "meta", "duplicate map key"],
                  ["000000", "author", "nested min_length breach"],
                  ["0161" "03" "0161" "0161" "0161" "00", "replies", "three replies, two allowed"],
                  ["016100020178", nil, "payload ends inside the map"]].freeze

  def post_rust
    golden = POST_GOLDEN.map { |g| { "value" => g["value"], "hex" => frame_hex(g["payload"], POST_FP) } }
    refused = POST_REFUSED.map { |p, path, why| { "hex" => frame_hex(p, POST_FP), "path" => path, "reason" => why }.compact }
    Laws::Wire.tests(POST, fingerprint_hex: POST_FP, golden: golden, records: RECORDS, refused: refused).join("\n")
  end

  KEY = { "name" => "Key", "fields" => [{ "name" => "name", "type" => "string", "min_length" => 1, "max_length" => 4 },
                                        { "name" => "next", "type" => "opt<Key>", "max_depth" => 8 }] }.freeze
  TREE = { "name" => "Tree", "fields" => [{ "name" => "label", "type" => "string" },
                                          { "name" => "kids", "type" => "list(Tree)", "max_items" => 3, "max_depth" => 3 }] }.freeze
  # printf %s 'r2r1;Key{name:string,next:^1?@8}' | sha256sum | cut -c1-16, and the same for the Tree shape.
  KEY_FP = "386bc1c1dc9f70c7"
  TREE_FP = "aa60bddfd991a534"
  K3 = 'Key { name: "a".to_string(), next: Some(Box::new(Key { name: "b".to_string(), next: Some(Box::new(Key { name: "c".to_string(), next: None })) })) }'
  T2 = 'Tree { label: "r".to_string(), kids: vec![Tree { label: "a".to_string(), kids: vec![] }, Tree { label: "b".to_string(), ' \
       'kids: vec![Tree { label: "c".to_string(), kids: vec![] }] }] }'
  KEY_GOLDEN = [{ "value" => K3, "payload" => "0161" "01" "0162" "01" "0163" "00" }].freeze
  TREE_GOLDEN = [{ "value" => T2, "payload" => "0172" "02" "0161" "00" "0162" "01" "0163" "00" }].freeze
  # Nine records in a chain under max_depth 8.
  KEY_REFUSED = [[("0161" "01") * 8 + "0161" "00", "next", "nine records, eight allowed"]].freeze

  def recursive_rust(rec, fp, golden, refused = [])
    g = golden.map { |x| { "value" => x["value"], "hex" => frame_hex(x["payload"], fp) } }
    r = refused.map { |p, path, why| { "hex" => frame_hex(p, fp), "path" => path, "reason" => why }.compact }
    Laws::Wire.tests(rec, fingerprint_hex: fp, golden: g, records: { rec["name"] => rec }, refused: r).join("\n")
  end

  def key_rust = recursive_rust(KEY, KEY_FP, KEY_GOLDEN, KEY_REFUSED)
  def tree_rust = recursive_rust(TREE, TREE_FP, TREE_GOLDEN)

  def test_a_recursive_key_gets_a_depth_generator_and_a_depth_violation
    text = key_rust
    ["fn wire_gen_Key_d(d: u32) -> BoxedStrategy<Key>", "fn wire_gen_Key() -> BoxedStrategy<Key> {\n    wire_gen_Key_d(3)",
     "if d == 0 { Just(None).boxed() } else { proptest::option::of(wire_gen_Key_d(d.saturating_sub(1)).prop_map(Box::new)).boxed() }",
     "fn wire_deep_Key_next(base: &Key, n: usize) -> Key", "w.next = Some(Box::new(cur));",
     "fn wire_violation_Key_next_max_depth()", "wire_deep_Key_next(&base, 9)", "path.starts_with(\"next\")",
     "fn wire_violation_Key_name_max_length()", "fn wire_refused_1()", "fn wire_golden_1()"].each { |t| assert_includes text, t }
  end

  def test_a_recursive_tree_uses_a_list_of_itself
    text = tree_rust
    ["if d == 0 { Just(Vec::new()).boxed() } else { proptest::collection::vec(wire_gen_Tree_d(d.saturating_sub(1)), 0..=3).boxed() }",
     "wire_gen_Tree_d(2)", "w.kids = vec![cur];", "wire_deep_Tree_kids(&base, 4)", "path.starts_with(\"kids\")"].each do |t|
      assert_includes text, t
    end
  end

  def test_a_cycle_without_max_depth_is_refused
    rec = { "name" => "Loop", "fields" => [{ "name" => "next", "type" => "opt<Loop>" }] }
    e = assert_raises(ArgumentError) { Laws::Wire.tests(rec, fingerprint_hex: FP) }
    assert_includes e.message, "max_depth"
  end

  def test_nested_records_lists_and_maps_are_emitted
    text = post_rust
    ["fn wire_gen_User()", "fn wire_gen_Post()", "fn wire_same_Post(", "fn wire_violation_User_name_min_length()",
     "fn wire_violation_Post_replies_max_items()", "fn wire_violation_Post_meta_value_max()", "fn wire_refused_5()",
     "fn wire_golden_2()", "proptest::collection::btree_map(any::<String>(), ",
     "proptest::collection::vec(wire_gen_User(), 0..=2)", "wire_same_User("].each { |t| assert_includes text, t }
    assert_operator text.index("fn wire_gen_User()"), :<, text.index("fn wire_gen_Post()"), "nested records first"
  end

  def test_every_law_is_emitted
    text = rust
    %w[fingerprint_is_pinned round_trip reencode noncanonical_vectors trailing_bytes fingerprint_mismatch bit_flip
       truncation random_bytes golden_1 golden_2 golden_3].each { |law| assert_includes text, "fn wire_#{law}()" }
  end

  def test_the_strategy_comes_from_the_domain
    assert_includes rust, "(any::<i64>(), proptest::option::of(any::<String>()), proptest::collection::vec(any::<String>(), 0..=3))"
    assert_includes rust, "|(id, body, tags)| Note { id, body, tags }"
  end

  def test_the_pinned_fingerprint_and_goldens_are_in_the_text
    text = rust
    assert_includes text, %(assert_eq!(wire::hex(&Note::FINGERPRINT), "#{FP}");)
    golden.each { |g| assert_includes text, g["hex"] }
  end

  def test_f64_fields_compare_by_bits
    rec = { "name" => "M", "fields" => [{ "name" => "a", "type" => "f64" }, { "name" => "b", "type" => "f64_list", "optional" => true }] }
    text = Laws::Wire.tests(rec, fingerprint_hex: FP).join("\n")
    assert_includes text, "wire_fb(a.a) == wire_fb(b.a)"
    assert_includes text, "a.b.as_ref().map(|l| l.iter().copied().map(wire_fb)"
  end

  def test_both_optional_spellings_give_the_same_tests
    a = { "name" => "N", "fields" => [{ "name" => "b", "type" => "string", "optional" => true }] }
    b = { "name" => "N", "fields" => [{ "name" => "b", "type" => "string?" }] }
    assert_equal Laws::Wire.tests(a, fingerprint_hex: FP), Laws::Wire.tests(b, fingerprint_hex: FP)
  end

  def test_a_type_off_the_wire_is_refused
    rec = { "name" => "N", "fields" => [{ "name" => "t", "type" => "time" }] }
    assert_raises(ArgumentError) { Laws::Wire.tests(rec, fingerprint_hex: FP) }
  end

  def test_cargo_runs_the_laws_against_the_real_codec
    skip "set LAWS_CARGO=1 (make check-build) to build the fixture crate" unless ENV["LAWS_CARGO"] == "1"
    core = File.expand_path("../../r2r-core/lib/r2r_core/wire", __dir__)
    skip "r2r-core is not beside r2r-laws" unless File.exist?("#{core}.rb")
    require core

    assert_equal FP, R2rCore::Wire.fingerprint(NOTE), "the pinned fingerprint is the emitter's"
    assert_equal POST_FP, R2rCore::Wire.fingerprint(POST, RECORDS), "the pinned Post fingerprint is the emitter's"
    assert_equal KEY_FP, R2rCore::Wire.fingerprint(KEY, { "Key" => KEY }), "the pinned Key fingerprint is the emitter's"
    assert_equal TREE_FP, R2rCore::Wire.fingerprint(TREE, { "Tree" => TREE }), "the pinned Tree fingerprint is the emitter's"
    Dir.mktmpdir("wire-laws") do |dir|
      Dir.mkdir(File.join(dir, "src"))
      File.write(File.join(dir, "Cargo.toml"), <<~TOML)
        [package]
        name = "wire_fixture"
        version = "0.0.0"
        edition = "2021"

        [dev-dependencies]
        proptest = "=1.12.0"
      TOML
      mod = lambda do |name, text|
        ["#[cfg(test)]", "mod #{name} {", "    use super::*;", *Laws::Proptest.prelude(seed_env: "WIRE_SEED"),
         *text.lines.map { |l| l.chomp.empty? ? "" : "    #{l.chomp}" }, "}", ""]
      end
      lib = [R2rCore::Wire.runtime, R2rCore::Wire.emit(NOTE), R2rCore::Wire.emit(POST, RECORDS),
             R2rCore::Wire.emit(KEY, { "Key" => KEY }), R2rCore::Wire.emit(TREE, { "Tree" => TREE }),
             *mod.call("laws_note", rust), *mod.call("laws_post", post_rust),
             *mod.call("laws_key", key_rust), *mod.call("laws_tree", tree_rust)]
      File.write(File.join(dir, "src", "lib.rs"), lib.join("\n"))
      out, st = Open3.capture2e("cargo", "test", "--quiet", chdir: dir)
      assert st.success?, out.lines.last(40).join
    end
  end
end
