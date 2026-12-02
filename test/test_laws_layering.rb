# frozen_string_literal: true

# The library is dialect-neutral: it must name no dialect (axum_dsl, clap_dsl or gpui_dsl, nor their concepts) and must
# work loaded on its own.
require "minitest/autorun"
require "open3"

class TestLawsLayering < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  FILES = Dir[File.join(ROOT, "lib/laws.rb"), File.join(ROOT, "lib/laws/**/*.rb")].sort
  FORBIDDEN = /AxumDsl|axum_dsl|\baxum\b|\broute\b|\bhandler\b|ClapDsl|clap_dsl|\bclap\b|\bargv\b|\bCli\b|\bcommand\b|subcommand|GpuiDsl|gpui_dsl|\bgpui\b|\bview\b|\bwindow\b|require_relative "\.\.\//i

  def test_no_dialect_names
    refute_empty FILES
    FILES.each do |f|
      File.foreach(f).with_index(1) do |line, n|
        refute_match FORBIDDEN, line, "#{f.delete_prefix("#{ROOT}/")}:#{n} names a dialect concept: #{line.strip}"
      end
    end
  end

  def test_loads_alone
    script = 'require "laws"; d = { "name" => "a", "type" => "i64", "min" => 0, "max" => 9 }; ' \
             'raise unless Laws::Domain.strategy(d) == "(0i64..=9i64)"; puts "ok"'
    out, err, st = Open3.capture3("ruby", "-I", File.join(ROOT, "lib"), "-e", script)
    assert st.success?, err
    assert_equal "ok\n", out
  end

  # Runs in a fresh Ruby that requires only "laws", so a hidden reference to a dialect raises NameError here.
  def test_loads_and_emits_alone
    script = <<~'RB'
      require "laws"
      Diag = Struct.new(:errors) do
        def bad(_node, msg, **) = raise(ArgumentError, msg)
      end
      Loc = Struct.new(:start_line)
      Node = Struct.new(:location, :parameters)
      node = Node.new(Loc.new(7), nil)
      struct = { "name" => "P", "fields" => [{ "name" => "a", "type" => "i64", "min" => 0, "max" => 9, "kind" => "x" }] }
      law = Laws::Decl.read(node: node, blk: node, name: "pos", forall: "P", cases: 10, params: ["a"], known: [],
                            diag: Diag.new, resolve: ->(_) { struct },
                            compile: ->(_label, _names, _domains) { { "locals" => [], "expr" => "a >= 0" } })
      raise "domain kept a dialect key" if law["params"][0].key?("kind")
      rust = Laws::Proptest.law(law, at: "f.rb:7").join("\n")
      raise rust unless rust.include?("fn law_pos(a: i64) -> Result<bool, String>") && rust.include?("((0i64..=9i64),)")
      begin
        Laws::Decl.read(node: node, blk: node, name: "pos", forall: nil, cases: 3, params: [], known: [],
                        diag: Diag.new, resolve: nil, compile: nil)
        raise "cases: without forall: was accepted"
      rescue ArgumentError => e
        raise e unless e.message.include?("`cases:` needs `forall:`")
      end
      puts "ok"
    RB
    out, err, st = Open3.capture3("ruby", "-I", File.join(ROOT, "lib"), "-e", script)
    assert st.success?, err
    assert_equal "ok\n", out
  end
end
