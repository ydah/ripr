# frozen_string_literal: true

require "ripr/core/call_graph"
require "ripr/core/instrumenter"
require "ripr/runtime"
require "tmpdir"

RSpec.describe Ripr::Core::CallGraph do
  let(:path) { "lib/example.rb" }
  let(:source) do
    <<~RUBY
      CONSTANT = 1
      def self.root(value)
        leaf(value * CONSTANT)
      end
      def self.leaf(value)
        value + 2
      end
      def self.unused
        42
      end
    RUBY
  end

  def graph(code)
    described_class.new(path => code)
  end

  def instrumented(code)
    rendered = Ripr::Core::Instrumenter.call(code, path, [], entries: graph(code).entries(path))
    Module.new.tap { |mod| mod.module_eval(rendered.fetch(:code), path) }
  end

  def entered
    Ripr::R.entered.clear
    [yield, Ripr::R.entered.keys]
  end

  after { Ripr::R.entered.clear }

  it "finds a source by its real path if the project path contains a symbolic link" do
    Dir.mktmpdir do |directory|
      real = File.join(File.realpath(directory), "real.rb")
      File.write(real, source)
      link = File.join(directory, "link.rb")
      File.symlink(real, link)
      files = described_class.new(link => source)
      expect([link, real].map { |file| files.source_path(file) }).to eq([link, link])
    end
  end

  it "tracks transitive calls and invalidates only dependencies with changed method bodies" do
    old_graph = graph(source)
    scope = instrumented(source)
    value, deps = entered { scope.root(3) }
    expect(value).to eq(5)
    expect(deps.size).to eq(2)

    unrelated = graph(source.sub("42", "900"))
    callee = graph(source.sub("value + 2", "value + 5"))
    expect(unrelated.structure_hash).to eq(old_graph.structure_hash)
    expect(callee.structure_hash).to eq(old_graph.structure_hash)
    expect(unrelated.signature(deps)).to eq(old_graph.signature(deps))
    expect(callee.signature(deps)).not_to eq(old_graph.signature(deps))
  end

  it "invalidates changes outside bodies, to definition shape, or to file membership" do
    old_graph = graph(source)
    expect(graph(source.sub("CONSTANT = 1", "CONSTANT = 9")).structure_hash).not_to eq(old_graph.structure_hash)
    expect(graph(source.sub("leaf(value)", "leaf(value = 2)")).structure_hash).not_to eq(old_graph.structure_hash)
    expect(graph(source.sub("value + 2", "\nvalue + 2")).structure_hash).not_to eq(old_graph.structure_hash)
    other_path = described_class.new("lib/moved.rb" => source)
    expect(other_path.structure_hash).not_to eq(old_graph.structure_hash)
    invalid = graph("def invalid;")
    expect(invalid.structure_hash).to be_nil
    expect(invalid.signature([])).to be_nil
  end

  it "keeps method identities when an edited body changes its line count" do
    old_graph = graph(source)
    longer = graph(source.sub("leaf(value * CONSTANT)", "value += 0\n  leaf(value * CONSTANT)"))
    expect(longer.structure_hash).to eq(old_graph.structure_hash)
    expect(longer.method_hashes.keys).to eq(old_graph.method_hashes.keys)
    changed = longer.method_hashes.reject { |key, digest| old_graph.method_hashes[key] == digest }
    expect(changed.keys).to eq(old_graph.methods_at(path, 2, :root))
    expect(longer.methods_at(path, 6, :leaf)).to eq(old_graph.methods_at(path, 5, :leaf))
  end

  it "invalidates moved methods when the project reads line numbers" do
    %w[__LINE__ caller(0) method(:root).source_location].each do |read|
      code = source.sub("42", read)
      expect(graph(code.sub("leaf(value *", "value += 0\n  leaf(value *")).structure_hash).not_to eq(graph(code).structure_hash)
      expect(graph(code.sub("value + 2", "value + 5")).structure_hash).to eq(graph(code).structure_hash)
    end
  end

  it "invalidates moved methods when a test reads line numbers" do
    Dir.mktmpdir do |directory|
      test = File.join(directory, "sample_test.rb")
      moved = source.sub("leaf(value *", "value += 0\n  leaf(value *")
      { "leaf(1)" => true, "method(:leaf).source_location" => false }.each do |code, same|
        File.write(test, code)
        hashes = [source, moved].map { |lib| described_class.new({ path => lib }, tests: [test]).structure_hash }
        expect(hashes.uniq.one?).to be(same)
      end
    end
  end

  it "invalidates changes to the first byte and separates definitions on one line" do
    code = "1.to_s\ndef self.first = 2; def self.second = 3\n"
    current = graph(code)
    expect(graph(code.sub("1.to_s", "9.to_s")).structure_hash).not_to eq(current.structure_hash)

    edited = graph(code.sub("first = 2", "first = 200"))
    expect(edited.structure_hash).to eq(current.structure_hash)
    changed = edited.method_hashes.reject { |key, digest| current.method_hashes[key] == digest }
    expect(changed.keys).to eq(current.methods_at(path, 2, :first))
  end

  it "includes class-body closures in the structure hash" do
    code = "class Example; CALLBACK = -> { 7 }; HANDLER = proc { 8 }; end"
    current = graph(code)
    expect(graph(code.sub("7", "9")).structure_hash).not_to eq(current.structure_hash)
    expect(graph(code.sub("8", "9")).structure_hash).not_to eq(current.structure_hash)
  end

  it "exposes stable definition identities and marks deferred reach" do
    project_path = +path
    code = "def self.immediate = 5\ndef self.callback = -> { 7 }\n"
    current = described_class.new(project_path => code)
    project_path.replace("changed.rb")

    original_path = current.source_path(File.expand_path(path))
    expect(original_path).to eq(path)
    expect(original_path).to be_frozen
    first = current.methods_at(original_path, 1, :immediate).fetch(0)
    callback = current.methods_at(original_path, 2, :callback).fetch(0)
    expect(current.methods_at(original_path, 2, :immediate)).to be_empty
    expect(current.method_hashes).to eq(current.signature([first, callback]))
    expect(current.deferred_methods).to eq([callback])
    expect(current.method_hashes).to be_frozen
    expect(current.deferred_methods).to be_frozen
  end

  it "refuses invalid dependency records" do
    current = graph(source)
    expect(current.signature(nil)).to be_nil
    expect(current.signature(["invented"])).to be_nil
  end

  it "records every form of method body without changing its result" do
    code = <<~RUBY
      def self.endless(value) = value + 1
      def self.rescued(value)
        Integer(value)
      rescue ArgumentError
        0
      ensure
        value.to_s
      end
      def self.only_rescue
      rescue ArgumentError
        0
      end
      def self.threaded(value) = Thread.new { endless(value) }.value
      def self.keywords(value:, &block) = block ? yield(value) : value
      def self.heredoc_argument = [<<~TEXT, 1]
        text
      TEXT
      def self.heredoc(value)
        [<<~TEXT, endless(value)]
          text \#{endless(value)}
        TEXT
      end
    RUBY
    scope = instrumented(code)
    names = ->(keys) { keys.map { |key| key.split(":").last }.sort }
    { -> { scope.endless(1) } => [2, %w[endless]],
      -> { scope.rescued("x") } => [0, %w[rescued]],
      -> { scope.only_rescue } => [nil, []],
      -> { scope.threaded(1) } => [2, %w[endless threaded]],
      -> { scope.keywords(value: 3) { |value| value * 2 } } => [6, %w[keywords]],
      -> { scope.heredoc(1) } => [["text 2\n", 2], %w[endless heredoc]],
      -> { scope.heredoc_argument } => [["text\n", 1], %w[heredoc_argument]] }.each do |run, (expected, methods)|
      value, keys = entered(&run)
      expect([value, names.call(keys)]).to eq([expected, methods])
    end
  end

  it "permits empty methods and fingerprints changes to methods defined on arbitrary receivers" do
    code = <<~RUBY
      def self.empty; end
      target = Object.new
      def target.label = 1
    RUBY
    current = graph(code)
    scope = instrumented(code)

    expect(current.structure_hash).not_to be_nil
    expect(entered { scope.empty }).to eq([nil, []])
    expect(graph(code.sub("target.label = 1", "target.label = 2")).structure_hash).not_to eq(current.structure_hash)
  end

  it "separates a method with a heredoc from the other methods" do
    code = <<~RUBY
      def self.first
        [<<~A, <<~B].map { |text| text.strip }
          one
        A
          two
        B
      end
      def self.second = 2
      def self.shift(list) list << (<<~TEXT) end
        three
      TEXT
    RUBY
    old_graph = graph(code)
    changed = lambda do |from, to|
      current = graph(code.sub(from, to))
      hashes = old_graph.method_hashes
      [current.structure_hash == old_graph.structure_hash, hashes.keys.reject { |key| hashes[key] == current.method_hashes[key] }.size]
    end
    expect([%w[one 1], %w[two 2], ["text.strip", "text"], ["= 2", "= 3"]].map { |edit| changed.call(*edit) }).to all(eq([true, 1]))
    expect(changed.call("three", "3")).to eq([true, 1])
  end

  it "ignores comments between methods unless they are directives or the code reads line numbers" do
    code = <<~RUBY
      # frozen_string_literal: true

      class Sample
        # Doubles the value.
        def double(value)
          value * 2
        end

        TEXT = <<~X
          # text
        X
        def last = 1
      end
    RUBY
    same = lambda do |from, to, base = code|
      edited = base.sub(from, to)
      expect(edited).not_to eq(base)
      before, after = [base, edited].map { |source| graph(source) }
      [before.structure_hash == after.structure_hash, before.method_hashes == after.method_hashes]
    end
    { "# Doubles the value." => "# Returns twice the value.\n  # The value is a number.", "  # Doubles the value.\n" => "",
      "  def last" => "  # \u3042\n  def last", "    value * 2" => "    # Fast.\n    value * 2", /end\n\z/ => "end\n# end\n" }
      .each { |from, to| expect(same.call(from, to)).to eq([true, true]) }
    [["# frozen_string_literal: true", "# frozen_string_literal: false"], ["# text", "# other"], ["# Doubles", "# ripr:disable-next-line"],
     ["# Doubles", "X = 1 #"]].each { |from, to| expect(same.call(from, to)).to eq([false, true]) }
    expect(same.call("  # Doubles the value.\n", "", code.sub("last = 1", "last = __LINE__")).first).to be(false)
    expect(same.call("# First", "# Second", "# First\n#{code}")).to eq([true, true])
    ["\n", "\r\n"].each do |newline|
      continued = "LIMIT = pick 10 \\#{newline}  -9\n#{code}"
      expect(same.call("  -9", "  # note\n  -9", continued).first).to be(false)
    end
    expect(same.call("= 1", "= 2", "#{code}# No newline")).to eq([true, false])
  end

  it "fingerprints bodies that can define methods or execute a detached heredoc conservatively" do
    code = <<~RUBY
      def self.busy
        def nested; 1; end
      end
      def self.heredoc = <<~TEXT; puts <<~MORE
        original
      TEXT
        more
      MORE
    RUBY
    old_graph = graph(code)
    expect(graph(code.sub("nested; 1;", "nested; 2;")).structure_hash).not_to eq(old_graph.structure_hash)
    expect(graph(code.sub("original", "changed")).structure_hash).not_to eq(old_graph.structure_hash)
  end
end
