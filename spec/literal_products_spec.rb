# frozen_string_literal: true

require "fileutils"
require "json"
require "json_schemer"
require "open3"
require "rbconfig"
require "tmpdir"
require "stringio"
require "ripr/config"
require "ripr/core/analyzer"
require "ripr/literal_products"
require "ripr/engine/child"
require "ripr/reporters"
require "ripr/snapshot"

RSpec.describe "native zero product literal diagnosis" do
  let(:source) do
    <<~RUBY
      module Sample
        class Outcome
          attr_reader :seconds
          def initialize(seconds) = @seconds = seconds
        end
        def self.compute(minute)
          seconds = minute * 60
          Outcome.new(seconds)
        end
      end
    RUBY
  end

  def in_project(code: source, test_body: nil)
    Dir.mktmpdir("ripr-literal-products") do |directory|
      %w[lib test].each { |path| FileUtils.mkdir_p(File.join(directory, path)) }
      File.write(File.join(directory, "lib/sample.rb"), code)
      test_body ||= (1..3).map { |index| "def test_zero_#{index} = assert_equal(0, Sample.compute(0).seconds)" }.join("\n")
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"
        class SampleTest < Minitest::Test
          #{test_body}
        end
      RUBY
      yield directory
    end
  end

  def run_report(directory, *flags, full: true, command: [])
    output, error, status = Open3.capture3(RbConfig.ruby, File.expand_path("../exe/ripr", __dir__),
                                           *command, *(["--full"] if full), "--jobs", "1", "--operators", "arithmetic,integer_literal",
                                           *flags, *(["lib/sample.rb"] unless command.first == "merge"), chdir: directory)
    expect(status).to be_success, error
    output
  end

  def literal_gaps(report)
    report.fetch("gaps").select { |gap| gap["operator"] == "integer_literal" && gap["original"] == "60" }
  end

  it "diagnoses opaque zero products, reports a real witness, and kills every literal variant with that witness" do
    in_project do |directory|
      output = run_report(directory, "--reporter", "agent-v2", "--reporter", "agent", "--reporter", "json")
      modern, legacy = output.lines.map { |line| JSON.parse(line) }
      gaps = literal_gaps(modern)
      expect(gaps.size).to eq(3)
      expect(gaps.map { |gap| gap.fetch("stage") }).to eq(["not_propagated"] * 3)
      expect(gaps.map { |gap| gap["suggested_inputs"] }).to eq([[[3, 60]]] * 3)
      expect(gaps.map { |gap| gap.fetch("hint") }).to all(include("minute * 60", "180", "native Integer", "zero"))
      expect(gaps.map { |gap| gap.fetch("hint") }.join).to include("177", "183", "returns 0")
      expect(gaps.flat_map(&:keys)).not_to include("equivalence_suspected", "literal_product")
      expect(gaps.map { |gap| gap.fetch("hint") }.join).not_to include("method exits matched", "equivalent")
      schema = JSONSchemer.schema(Pathname.new(File.expand_path("../schema/agent-v2.json", __dir__)))
      expect(schema.validate(modern).to_a).to be_empty
      legacy_literals = literal_gaps(legacy)
      expect(legacy_literals.flat_map(&:keys)).not_to include("suggested_inputs", "literal_product", "stage")
      expect(legacy_literals).to all(include("kind" => "not_detected", "action" => "strengthen_assertion",
                                             "hint" => Ripr::Reporters::HINTS.fetch("not_detected")))
      standalone = JSON.parse(run_report(directory, "--reporter", "agent", full: false))
      expect(legacy.except("run")).to eq(standalone.except("run"))
      warm = JSON.parse(run_report(directory, "--reporter", "agent-v2", full: false))
      expect(warm.dig("run", "metrics", "baseline_tests_run")).to eq(0)
      expect(literal_gaps(warm)).to eq(gaps)
      text = run_report(directory, "--reporter", "text", "--reporter", "json", full: false)
      expect(text).to include("suggested inputs: [[3,60]]", "minute * 60", "180")
      mte = JSON.parse(File.read(File.join(directory, ".ripr/report/mutation.json")))
      reasons = mte.dig("files", "lib/sample.rb", "mutants").select { |mutant| gaps.any? { |gap| gap["id"] == mutant["id"] } }
      expect(reasons.map { |mutant| mutant.fetch("statusReason") }).to all(include("[[3,60]]", "native Integer", "zero"))
      expect(reasons.map { |mutant| mutant.fetch("statusReason") }.join).not_to include("method exits matched", "equivalent")
      disabled = JSON.parse(run_report(directory, "--reporter", "agent-v2", "--no-samples"))
      expect(literal_gaps(disabled).map { |gap| gap.fetch("stage") }).to eq(["not_detected"] * 3)
      expect(literal_gaps(disabled).flat_map(&:keys)).not_to include("suggested_inputs")
      File.write(File.join(directory, "test/witness_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"
        class WitnessTest < Minitest::Test
          def test_three_minutes = assert_equal(180, Sample.compute(3).seconds)
        end
      RUBY
      expect(literal_gaps(JSON.parse(run_report(directory, "--reporter", "agent-v2")))).to be_empty
    end
  end

  {
    "an opaque nonzero product" => "def test_nonzero = assert_instance_of(Sample::Outcome, Sample.compute(3))",
    "a non-Integer zero" => "def test_float = assert_equal(0.0, Sample.compute(0.0).seconds)",
    "a later nonzero call" => "def test_later; 3.times { assert_equal(0, Sample.compute(0).seconds) }; " \
                              "assert_instance_of(Sample::Outcome, Sample.compute(3)); end"
  }.each do |description, body|
    it "leaves #{description} undiagnosed" do
      in_project(test_body: body) do |directory|
        gaps = literal_gaps(JSON.parse(run_report(directory, "--reporter", "agent-v2")))
        expect(gaps.size).to eq(3)
        expect(gaps.map { |gap| gap.fetch("stage") }).to eq(["not_detected"] * 3)
        expect(gaps.flat_map(&:keys)).not_to include("suggested_inputs", "equivalence_suspected")
      end
    end
  end

  it "leaves a call beyond the complete per-test budget undiagnosed, but suggests an input" do
    in_project(test_body: "def test_many; 33.times { assert_equal(0, Sample.compute(0).seconds) }; end") do |directory|
      gaps = literal_gaps(JSON.parse(run_report(directory, "--reporter", "agent-v2")))
      expect(gaps.map { |gap| gap.fetch("stage") }).to eq(["not_detected"] * 3)
      expect(gaps.map { |gap| gap["suggested_inputs"] }).to eq([[[60, 60]]] * 3)
      expect(gaps.flat_map(&:keys)).not_to include("equivalence_suspected")
    end
  end

  it "does not transfer zero operands from a baseline with a different selected test order" do
    code = source.sub("def self.compute(minute)", "@minute = 3\n  def self.prepare = @minute = 0\n  def self.compute\n    minute = @minute")
    body = <<~RUBY
      def test_a_prepare
        Sample.prepare
        assert true
      end
      def test_b_convert
        sleep 0.01
        assert_instance_of(Sample::Outcome, Sample.compute)
      end
    RUBY
    in_project(code: code, test_body: body) do |directory|
      gaps = literal_gaps(JSON.parse(run_report(directory, "--reporter", "agent-v2")))
      expect(gaps.size).to eq(3)
      expect(gaps.map { |gap| gap.fetch("stage") }).to eq(["not_detected"] * 3)
    end
  end

  it "preserves the existing exit trials before running a separate product fallback" do
    in_project do |directory|
      run_report(directory, "--profile", "--reporter", "agent-v2")
      profile = JSON.parse(File.read(File.join(directory, ".ripr/report/profile.json")))
      expect(profile.fetch("diagnosis")).to include("attempted" => 7, "tests_run" => 21)
    end
  end

  it "diagnoses a direct argumentless getter using the source expression as its input" do
    code = source.sub("compute(minute)", "compute(datetime)").sub("minute * 60", "datetime.min * 60")
    body = "def test_zero_minute = assert_equal(0, Sample.compute(Time.utc(2020, 1, 1)).seconds)"
    in_project(code: code, test_body: body) do |directory|
      gaps = literal_gaps(JSON.parse(run_report(directory, "--reporter", "agent-v2")))
      expect(gaps.map { |gap| gap.fetch("stage") }).to eq(["not_propagated"] * 3)
      expect(gaps.map { |gap| gap["suggested_inputs"] }).to eq([[[3, 60]]] * 3)
      expect(gaps.map { |gap| gap.fetch("hint") }).to all(include("Make datetime.min evaluate to 3", "datetime.min * 60"))
      File.write(File.join(directory, "test/witness_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"
        class WitnessTest < Minitest::Test
          def test_three_minutes = assert_equal(180, Sample.compute(Time.utc(2020, 1, 1, 0, 3)).seconds)
        end
      RUBY
      expect(literal_gaps(JSON.parse(run_report(directory, "--reporter", "agent-v2")))).to be_empty
    end
  end

  it "requires stable complete call counts across the original diagnostic trials" do
    body = <<~RUBY
      def test_changing_count
        run = File.exist?("calls") ? File.read("calls").to_i : 0
        File.write("calls", (run + 1).to_s)
        (run.even? ? 1 : 2).times { assert_equal(0, Sample.compute(0).seconds) }
      end
    RUBY
    in_project(test_body: body) do |directory|
      gaps = literal_gaps(JSON.parse(run_report(directory, "--reporter", "agent-v2")))
      expect(gaps.map { |gap| gap.fetch("stage") }).to eq(["not_detected"] * 3)
    end
  end

  {
    "the first original product replay fails" => [5, nil],
    "the second original product replay fails" => [6, nil],
    "the active product replay fails" => [7, nil],
    "the active product replay uses a nonzero operand" => [nil, 7]
  }.each do |description, (failed_run, nonzero_run)|
    it "leaves a native product undiagnosed when #{description}" do
      body = <<~RUBY
        def test_zero_product
          run = File.exist?("runs") ? File.read("runs").to_i + 1 : 1
          File.write("runs", run.to_s)
          minute = run == #{nonzero_run.inspect} ? 3 : 0
          assert_instance_of Sample::Outcome, Sample.compute(minute)
          refute_equal #{failed_run.inspect}, run
        end
      RUBY
      in_project(test_body: body) do |directory|
        run_report(directory, "--reporter", "json", command: %w[list mutants])
        plan = JSON.parse(File.read(File.join(directory, ".ripr/report/mutation.json")))
        mutations = plan.fetch("files").fetch("lib/sample.rb").fetch("mutants")
        variant = mutations.find { |entry| entry["mutatorName"] == "integer_literal" && entry["replacement"] == "61" }
        id = variant.fetch("id")
        report = JSON.parse(run_report(directory, "--reporter", "agent-v2", "--only", id))
        expect(File.read(File.join(directory, "runs")).to_i).to be >= (failed_run || nonzero_run)
        gaps = literal_gaps(report)
        expect(gaps).to contain_exactly(include("id" => id, "stage" => "not_detected"))
        expect(gaps.first).not_to have_key("suggested_inputs")
      end
    end
  end

  it "leaves literals reached while loading undiagnosed" do
    in_project(code: "#{source}Sample.compute(0)\n") do |directory|
      gaps = literal_gaps(JSON.parse(run_report(directory, "--reporter", "agent-v2")))
      expect(gaps.map { |gap| gap.fetch("stage") }).to eq(["not_detected"] * 3)
      expect(gaps.map { |gap| gap.fetch("load_reached") }).to all(be(true))
      expect(gaps.flat_map(&:keys)).not_to include("suggested_inputs")
    end
  end

  it "reruns a cached result with malformed product evidence" do
    in_project do |directory|
      run_report(directory, "--reporter", "agent-v2")
      path = File.join(directory, ".ripr/snapshot.json")
      snapshot = JSON.parse(File.read(path))
      record = snapshot.fetch("mutants").values.find { |entry| entry["literal_product"] }
      id = record.fetch("full_id")
      proof = record.fetch("literal_product")
      proof.fetch("counts")[proof.fetch("counts").keys.first] = 33
      File.write(path, JSON.generate(snapshot))
      report = JSON.parse(run_report(directory, "--reporter", "agent-v2", full: false))
      expect(literal_gaps(report).map { |gap| gap.fetch("stage") }).to eq(["not_propagated"] * 3)
      fresh = Ripr::Snapshot.new(path).read.fetch("mutants").fetch(id)
      expect(fresh["reused"]).not_to be(true)
      expect(Ripr::LiteralProducts.valid_proof?(fresh)).to be(true)
    end
  end

  it "retains and validates complete product evidence through shard merge and exact reuse" do
    in_project do |directory|
      %w[init add commit].zip([["-q"], ["."], ["-qm", "fixture"]]).each do |command, arguments|
        _, error, status = Open3.capture3("git", "-c", "user.name=Ripr", "-c", "user.email=ripr@example.test",
                                          "-c", "maintenance.auto=false", command, *arguments, chdir: directory)
        expect(status).to be_success, error
      end
      run_report(directory, command: %w[shard-plan 1])
      shard = JSON.parse(run_report(directory, "--shard", "1/1", "--report-dir", ".ripr/part", "--reporter", "agent-v2"))
      artifact = File.join(directory, ".ripr/part/shard.json")
      merged = JSON.parse(run_report(directory, "--reporter", "agent-v2", command: ["merge", artifact], full: false))
      expect(literal_gaps(merged)).to eq(literal_gaps(shard))
      reused = JSON.parse(run_report(directory, "--reporter", "agent-v2", full: false))
      expect(literal_gaps(reused)).to eq(literal_gaps(merged))
      expect(reused.dig("run", "metrics", "baseline_tests_run")).to eq(0)
      bytes = File.read(artifact)
      snapshot = File.read(File.join(directory, ".ripr/snapshot.json"))
      record = JSON.parse(bytes)
      proof = record.fetch("results").find { |entry| entry["literal_product"] }.fetch("literal_product")
      proof.fetch("counts")[proof.fetch("counts").keys.first] = 33
      File.write(artifact, JSON.generate(record))
      _, error, status = Open3.capture3(RbConfig.ruby, File.expand_path("../exe/ripr", __dir__), "merge", artifact,
                                        "--jobs", "1", "--operators", "arithmetic,integer_literal", chdir: directory)
      expect(status.exitstatus).to eq(1)
      expect(error).to include("invalid shard result")
      expect(File.read(File.join(directory, ".ripr/snapshot.json"))).to eq(snapshot)
    end
  end

  it "keeps product evidence after an edit of an unrelated method" do
    code = source.sub("def self.compute(minute)", "def self.unrelated(value) = value + 10\n  def self.compute(minute)")
    in_project(code: code) do |directory|
      before = literal_gaps(JSON.parse(run_report(directory, "--call-graph-reuse", "--reporter", "agent-v2", full: false)))
      File.write(File.join(directory, "lib/sample.rb"), code.sub("value + 10", "value + 11"))
      report = JSON.parse(run_report(directory, "--call-graph-reuse", "--reporter", "agent-v2", full: false))
      # The tests ran again, so only their durations differ.
      expect(literal_gaps(report).map { |gap| gap.except("covering_tests") }).to eq(before.map { |gap| gap.except("covering_tests") })
      expect(before.map { |gap| gap.fetch("stage") }).to eq(["not_propagated"] * 3)
      snapshot = JSON.parse(File.read(File.join(directory, ".ripr/snapshot.json")))
      literals = snapshot.fetch("mutants").values.select { |entry| entry["operator"] == "integer_literal" && entry["original"] == "60" }
      expect(literals).to all(include("reused" => true, "literal_product" => a_kind_of(Hash)))
    end
  end

  it "leaves refined multiplication undiagnosed" do
    refinement = <<~RUBY
      module Multiplication
        refine Integer do
          def *(other) = 0
        end
      end
      using Multiplication
    RUBY
    in_project(code: refinement + source) do |directory|
      gaps = literal_gaps(JSON.parse(run_report(directory, "--reporter", "agent-v2")))
      expect(gaps.map { |gap| gap.fetch("stage") }).to eq(["not_detected"] * 3)
      expect(gaps.flat_map(&:keys)).not_to include("suggested_inputs")
    end
  end

  it "keeps method-exit evidence ahead of the zero-product fallback and does not mask active binary mutations" do
    code = source.sub("Outcome.new(seconds)", "seconds = seconds + 1\n    Outcome.new(seconds)")
    in_project(code: code, test_body: "def test_opaque = assert_instance_of(Sample::Outcome, Sample.compute(0))") do |directory|
      report = JSON.parse(run_report(directory, "--reporter", "agent-v2"))
      arithmetic = report.fetch("gaps").select { |gap| gap["operator"] == "arithmetic" && gap["original"] == "seconds + 1" }
      expect(arithmetic).not_to be_empty
      expect(arithmetic.map { |gap| gap.fetch("stage") }).to all(eq("not_detected"))
      snapshot = JSON.parse(File.read(File.join(directory, ".ripr/snapshot.json")))
      binary = snapshot.fetch("mutants").values.select { |record| record["operator"] == "arithmetic" }
      expect(binary.flat_map(&:keys)).not_to include("literal_product")
    end
    in_project(code: source.sub("Outcome.new(seconds)", "seconds"),
               test_body: "def test_scalar = assert_equal(0, Sample.compute(0))") do |directory|
      run_report(directory, "--reporter", "agent-v2")
      snapshot = JSON.parse(File.read(File.join(directory, ".ripr/snapshot.json")))
      literals = snapshot.fetch("mutants").values.select { |record| record["operator"] == "integer_literal" && record["original"] == "60" }
      expect(literals.map { |record| record.fetch("status") }).to eq(["not_propagated"] * 3)
      expect(literals.flat_map(&:keys)).not_to include("literal_product")
    end
  end
end

RSpec.describe Ripr::LiteralProducts do
  let(:code) { "def product(minute); minute * 60; end" }
  let(:target) do
    record = JSON.parse(JSON.generate(Ripr::Core::Analyzer.call(code, "sample.rb").fetch(:mutants)))
                 .find { |variant| variant["operator"] == "integer_literal" && variant["original"] == "60" }
    described_class.targets([record], { "sample.rb" => code }).fetch(record.fetch("full_id"))
  end

  def observe_product(left: 0, right: 60, pure: true, tests: ["t"])
    observer = described_class.new([target], tests)
    observer.observe do
      Ripr::R.current_test = "t"
      if block_given?
        yield observer
      else
        rhs = Ripr::R.lit(target.site, right)
        Ripr::R.bin(target.parent, left, rhs, pure) { |a, b, _| a * b }
      end
    end
    observer.finish
  ensure
    Ripr::R.reset
  end

  def product(_observer, left = 0)
    rhs = Ripr::R.lit(target.site, 60)
    Ripr::R.bin(target.parent, left, rhs) { |a, b, _| a * b }
  end

  it "records complete paired native calls and rejects any later invalid observation" do
    expect(observe_product.dig(target.site, "counts")).to eq("t" => 1)
    expect(observe_product(left: 1)).to eq({})
    expect(observe_product(right: 61)).to eq({})
    expect(observe_product(pure: false)).to eq({})
    expect(observe_product(tests: %w[t missing])).to eq({})
    expect(observe_product do |observer|
      product(observer)
      product(observer, 1)
      product(observer)
    end).to eq({})
    expect(observe_product { |observer| 32.times { product(observer) } }.dig(target.site, "counts")).to eq("t" => 32)
    expect(observe_product { |observer| 33.times { product(observer) } }).to eq({})
  end

  it "requires complete calls within the per-site budget for every covering test" do
    [8, 9].each do |size|
      tests = Array.new(size) { |index| "t#{index}" }
      observer = described_class.new([target], tests)
      observer.observe do
        tests.each do |test|
          Ripr::R.current_test = test
          32.times { product(observer) }
        end
      end
      proof = observer.finish
      if size == 8
        expect(proof.dig(target.site, "counts").values.sum).to eq(256)
      else
        expect(proof).to eq({})
      end
    end
  ensure
    Ripr::R.reset
  end

  it "rejects a replaced probe even if it is restored before the trial finishes" do
    result = observe_product do |observer|
      product(observer)
      Ripr::R.probe = nil
      product(observer, 3)
      Ripr::R.probe = observer
      product(observer)
    end
    expect(result).to eq({})
  end

  it "rejects a self-restoring Integer override and restores the runtime after exceptions" do
    result = Ripr::Engine::Child.call(timeout_ms: 1000) do
      Integer.class_eval do
        define_method(:*) do |other|
          Integer.class_eval { define_method(:*, Ripr::LiteralProducts::MULTIPLY) }
          Ripr::LiteralProducts::MULTIPLY.bind_call(self, other)
        end
      end
      { "proof" => observe_product }
    end
    expect(result).to eq("proof" => {})
    previous = Object.new
    Ripr::R.probe = previous
    observer = described_class.new([target], ["t"])
    expect { observer.observe { raise "trial" } }.to raise_error("trial")
    expect(Ripr::R.probe).to equal(previous)
  ensure
    Ripr::R.reset
  end

  it "rejects a temporarily missing Integer multiplication method without losing the trial result" do
    result = Ripr::Engine::Child.call(timeout_ms: 1000) do
      Integer.class_eval do
        define_method(:*) do |other|
          Integer.class_eval { remove_method(:*) }
          Ripr::LiteralProducts::MULTIPLY.bind_call(self, other)
        ensure
          Integer.class_eval { define_method(:*, Ripr::LiteralProducts::MULTIPLY) }
        end
      end
      { "proof" => observe_product }
    end
    expect(result).to eq("proof" => {})
  end

  it "rejects malformed, stale, or incomplete cached product provenance" do
    variant = JSON.parse(JSON.generate(Ripr::Core::Analyzer.call(code, "sample.rb").fetch(:mutants)))
                  .find { |record| record["operator"] == "integer_literal" && record["original"] == "60" }
    record = variant.merge("status" => "not_propagated", "covering_tests" => [{ "id" => "t" }],
                           "literal_product" => { "parent" => target.parent, "counts" => { "t" => 1 } })
    expect(described_class.valid_proof?(record)).to be(true)
    [nil, {}, { "parent" => "other", "counts" => { "t" => 1 } },
     { "parent" => target.parent, "counts" => {} }, { "parent" => target.parent, "counts" => { "t" => 0 } },
     { "parent" => target.parent, "counts" => { "t" => 33 } }, { "parent" => target.parent, "counts" => { "other" => 1 } },
     { "parent" => target.parent, "counts" => { "t" => 1.0 } }].each do |proof|
      expect(described_class.valid_proof?(record.merge("literal_product" => proof))).to be(false)
    end
    expect(described_class.valid_proof?(record.merge("status" => "not_detected"))).to be(false)
    expect(described_class.valid_proof?(record.merge("invalid_reason" => "invalid"))).to be(false)
    expect(described_class.targets([record.merge("method_hash" => "stale")], { "sample.rb" => code })).to eq({})
    expect(described_class.targets([record.merge("start_offset" => 0)], { "sample.rb" => code })).to eq({})
    expect(described_class.targets([record], { "sample.rb" => "def invalid(" })).to eq({})
    expect(described_class.targets([record.merge("load_reached" => true)], { "sample.rb" => code })).to eq({})
  end

  it "does not claim a zero product from provenance without the current source multiplication" do
    record = JSON.parse(JSON.generate(Ripr::Core::Analyzer.call(code, "sample.rb").fetch(:mutants)))
                 .find { |variant| variant["operator"] == "integer_literal" && variant["original"] == "60" }
    record.merge!("status" => "not_propagated", "observed" => [],
                  "covering_tests" => [{ "id" => "t", "file" => "test/sample_test.rb", "line" => 1 }],
                  "literal_product" => { "parent" => target.parent, "counts" => { "t" => 1 } })
    context = Data.define(:sources, :static, :framework, :metrics, :changed_source_lines, :public_subjects)
                  .new({ "sample.rb" => code.sub(" * ", " + ") }, 0, "minitest", {}, {}, {})
    output = StringIO.new
    Ripr::Reporters.write([record], context, Ripr::Config.load({ reporters: ["agent-v2"] }), stdout: output)
    gap = JSON.parse(output.string).fetch("gaps").first
    expect(gap.fetch("hint")).not_to include("native Integer", "product stayed zero")
    expect(gap).not_to have_key("suggested_inputs")
  end

  it "rejects constants, nested or implicit calls, getter arguments, blocks, and safe navigation" do
    ["Clock::MINUTE", "clock.minute.min", "minute()", "clock.min(0)", "clock.min { 0 }", "clock&.min"].each do |input|
      source = "def product(clock); #{input} * 60; end"
      records = JSON.parse(JSON.generate(Ripr::Core::Analyzer.call(source, "sample.rb").fetch(:mutants)))
      expect(described_class.targets(records, { "sample.rb" => source })).to eq({})
    end
  end

  it "requires one native product directly after the literal and rejects a caught operator exception" do
    expect(observe_product { Ripr::R.bin(target.parent, 0, 60) { 0 } }).to eq({})
    expect(observe_product { Ripr::R.lit(target.site, 60) }).to eq({})
    expect(observe_product do
      rhs = Ripr::R.lit(target.site, 60)
      Ripr::R.bin(target.parent, 0, rhs) { 0 }
    end).to eq({})
    expect(observe_product do
      rhs = Ripr::R.lit(target.site, 60)
      Ripr::R.bin(target.parent, 0, rhs) { |a, b, _| (a * b) + (a * b) }
    end).to eq({})
    expect(observe_product do
      rhs = Ripr::R.lit(target.site, 60)
      begin
        Ripr::R.bin(target.parent, 0, rhs) { raise "caught" }
      rescue RuntimeError
        nil
      end
    end).to eq({})
  end
end
