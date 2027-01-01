# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "stringio"
require "tmpdir"
require "ripr/config"
require "ripr/core/analyzer"
require "ripr/reporters"

RSpec.describe "integer literal comparison inputs" do
  let(:source) do
    <<~RUBY
      class Sample
        def label(value)
          sign = value >= 0 ? "+" : "-"
          sec = value.abs % 60
          "\#{sign}\#{sec > 0 ? sec : ''}"
        end
      end
    RUBY
  end

  def in_project
    Dir.mktmpdir("ripr-literal-inputs") do |directory|
      %w[lib test].each { |name| FileUtils.mkdir_p(File.join(directory, name)) }
      File.write(File.join(directory, "lib/sample.rb"), source)
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"
        class SampleTest < Minitest::Test
          def test_existing_boundaries
            {0 => "+", 3600 => "+", -3600 => "-", 1503 => "+3"}.each do |value, expected|
              assert_equal expected, Sample.new.label(value)
            end
          end
        end
      RUBY
      yield directory
    end
  end

  def run_report(directory, *flags, full: true)
    variants = Ripr::Core::Analyzer.call(source, "lib/sample.rb").fetch(:mutants).select do |variant|
      ["value >= 0", "sec > 0", "0"].include?(variant.fetch(:original))
    end
    executable = File.expand_path("../exe/ripr", __dir__)
    arguments = [RbConfig.ruby, executable, "run", *(["--full"] if full), "--jobs", "1",
                 "--only", variants.map { |variant| variant.fetch(:id) }.join(","), *flags, "lib/sample.rb"]
    output, error, status = Open3.capture3(*arguments, chdir: directory)
    expect(status).to be_success, error
    output
  end

  it "reports native boundary pairs for diagnosed literal gaps through the real CLI" do
    in_project do |directory|
      modern, legacy = run_report(directory, "--reporter", "agent-v2", "--reporter", "agent").lines.map { |line| JSON.parse(line) }
      gaps = modern.fetch("gaps")
      expect(gaps.map { |gap| gap.fetch("stage") }).to eq(%w[not_propagated not_propagated])
      expect(gaps.map { |gap| gap.fetch("suggested_inputs", nil) }).to eq([[[-1, 0]], [[1, 0]]])
      expect(gaps.map { |gap| gap.fetch("observed") }).to eq([[], []])
      expect(gaps.first.fetch("hint")).to include("value >= 0", "Make value evaluate to -1 (Integer)", "false", "true")
      expect(gaps.last.fetch("hint")).to include("sec > 0", "Make sec evaluate to 1 (Integer)", "true", "false")
      standalone = JSON.parse(run_report(directory, "--reporter", "agent", full: false))
      expect(legacy.except("run")).to eq(standalone.except("run"))
      expect(legacy.fetch("gaps").flat_map(&:keys)).not_to include("suggested_inputs")

      cached = JSON.parse(run_report(directory, "--reporter", "agent-v2", full: false))
      expect(cached.dig("run", "metrics", "baseline_tests_run")).to eq(0)
      expect(cached.fetch("gaps")).to eq(gaps)
      output = run_report(directory, "--reporter", "text", "--reporter", "json", full: false)
      expect(output).to include("suggested inputs: [[-1,0]]", "suggested inputs: [[1,0]]", "sec > 0")
      mte = JSON.parse(File.binread(File.join(directory, ".ripr/report/mutation.json")))
      reasons = mte.dig("files", "lib/sample.rb", "mutants").to_h { |entry| [entry.fetch("id"), entry.fetch("statusReason")] }
      gaps.each { |gap| expect(reasons.fetch(gap.fetch("id"))).to include(JSON.generate(gap.fetch("suggested_inputs"))) }
      snapshot = JSON.parse(File.binread(File.join(directory, ".ripr/snapshot.json")))
      expect(snapshot.fetch("mutants").values.flat_map(&:keys)).not_to include("literal_suggestion", "suggested_inputs")

      disabled = JSON.parse(run_report(directory, "--reporter", "agent-v2", "--no-samples"))
      expect(disabled.fetch("gaps").flat_map(&:keys)).not_to include("suggested_inputs")
      File.write(File.join(directory, "test/boundaries_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"
        class BoundariesTest < Minitest::Test
          def test_negative_one
            assert_equal "-1", Sample.new.label(-1)
          end

          def test_positive_one
            assert_equal "+1", Sample.new.label(1)
          end
        end
      RUBY
      killed = JSON.parse(run_report(directory, "--reporter", "agent-v2"))
      expect(killed.fetch("gaps")).to be_empty
    end
  end

  def report_for(expression: "value >= 0", replacement: "-1", samples: [[0, 0], [3600, 0], [-3600, 0]], code: nil, report_source: nil)
    code ||= "def label(value)\n  #{expression} ? '+' : '-'\nend"
    records = JSON.parse(JSON.generate(Ripr::Core::Analyzer.call(code, "lib/sample.rb").fetch(:mutants))).map do |entry|
      observed = %w[arithmetic comparison].include?(entry.fetch("operator")) ? samples : []
      entry.merge("status" => "killed", "observed" => observed, "covering_tests" => [])
    end
    target = records.find { |entry| entry.fetch("operator") == "integer_literal" && entry.fetch("replacement") == replacement }
    target["status"] = "not_propagated"
    yield records, target if block_given?
    context = Data.define(:sources, :static, :framework, :metrics, :changed_source_lines, :public_subjects)
                  .new({ "lib/sample.rb" => report_source || code }, 0, "minitest", { "reused" => 0, "baseline_tests_run" => 1 }, {}, {})
    output = StringIO.new
    Ripr::Reporters.write(records, context, Ripr::Config.load({ reporters: ["agent-v2"] }), stdout: output)
    JSON.parse(output.string).fetch("gaps")
  end

  it "verifies native comparison divergence while retaining the literal operand" do
    %w[>= > <= < == !=].each do |operator|
      ["value #{operator} 0", "0 #{operator} value"].each do |expression|
        samples = expression.start_with?("value") ? [[10, 0]] : [[0, 10]]
        gap = report_for(expression: expression, replacement: "1", samples: samples).first
        pairs = gap.fetch("suggested_inputs")
        expect(pairs.size).to eq(1)
        left, right = pairs.first
        if expression.start_with?("value")
          expect(right).to eq(0)
          expect(left.public_send(operator, right)).not_to eq(left.public_send(operator, 1))
        else
          expect(left).to eq(0)
          expect(left.public_send(operator, right)).not_to eq(1.public_send(operator, right))
        end
      end
    end
    expect(report_for(expression: "value >= 18", replacement: "19", samples: [[20, 18]]).first.fetch("suggested_inputs"))
      .to eq([[18, 18]])
  end

  it "does not vary fixed comparison operands hidden by parentheses" do
    { "0 >= (2)" => [[0, 2]], "(2) <= 0" => [[2, 0]],
      "0 == ((2))" => [[0, 2]], "((2)) != 0" => [[2, 0]] }.each do |expression, samples|
      expect(report_for(expression: expression, samples: samples).flat_map(&:keys)).not_to include("suggested_inputs")
    end
  end

  it "requires a variable or a call that can return the proposed input" do
    { "0 >= (2 + 3)" => [[0, 5]], "(2 + 3) <= 0" => [[5, 0]],
      "value.abs >= 0" => [[20, 0]], "value + 2 >= 0" => [[20, 0]] }.each do |expression, samples|
      expect(report_for(expression: expression, samples: samples).flat_map(&:keys)).not_to include("suggested_inputs")
    end
    expect(report_for(expression: "@value >= 0").first.fetch("suggested_inputs")).to eq([[-1, 0]])
  end

  it "suggests a result of a call without arguments, but no negative number unless a test had one" do
    inputs = lambda do |expression, replacement, *samples|
      report_for(expression:, replacement:, samples:).first["suggested_inputs"]
    end
    expect(inputs.call("total >= 1_000", "1001", [3000, 1000])).to eq([[1000, 1000]])
    %w[999 0].each { |replacement| expect(inputs.call("cart.total >= 1_000", replacement, [3000, 1000])).to eq([[999, 1000]]) }
    expect(inputs.call("value.to_i >= 0", "-1", [5, 0])).to be_nil
    expect(inputs.call("value.to_i >= 0", "-1", [5, 0], [-7, 0])).to eq([[-1, 0]])
    ["value.round(1) >= 1_000", "list.count { _1 } >= 1_000"].each do |expression|
      expect(inputs.call(expression, "999", [3000, 1000])).to be_nil
    end
  end

  it "suggests a value that changes the result of a multiplication or a division" do
    pairs = lambda do |expression, replacement, samples|
      report_for(code: "def label(value)\n  #{expression}\nend", replacement: replacement, samples: samples).first["suggested_inputs"]
    end
    expect(pairs.call("value * 3", "2", [[0, 3]])).to eq([[3, 3]])
    expect(pairs.call("value / 60", "59", [[1, 60]])).to eq([[59, 60]])
    expect(pairs.call("value % 25", "26", [[1, 25]])).to eq([[25, 25]])
    expect(pairs.call("1 / value", "2", [[5, 1], [1, 5]])).to be_nil
    expect(pairs.call("1 / value", "2", [[1, 5]])).to eq([[1, 1]])
    expect(pairs.call("value / 1", "0", [[5, 1]])).to be_nil
    expect(pairs.call("value * 3", "2", [[0, 3], [9, 3]])).to be_nil
    expect(pairs.call("value + 3", "2", [[0, 3]])).to be_nil
  end

  it "suggests an input without a comparison of the method exits, unless an observed input already changes the result" do
    suggested = lambda do |samples|
      report_for(samples: samples) { |_records, target| target["status"] = "not_detected" }.first["suggested_inputs"]
    end
    expect(suggested.call([[0, 0], [3600, 0]])).to eq([[-1, 0]])
    expect(suggested.call([[0, 0], [-1, 0]])).to be_nil
    expect(suggested.call([[0, 0], [3600, 0], [1, 0]])).to be_nil
  end

  it "keeps other stages and serialized suggestions generic" do
    %w[not_reached not_infected not_revealed killed accepted].each do |stage|
      gaps = report_for do |_records, target|
        target["status"] = stage
        target["literal_suggestion"] = { "inputs" => [[-1, 0]], "reason" => "untrusted hint" }
      end
      expect(gaps.flat_map(&:keys)).not_to include("suggested_inputs")
      expect(gaps.map { |gap| gap.fetch("hint") }.join).not_to include("untrusted hint")
    end
  end

  it "requires unambiguous native Integer observations with the original fixed literal" do
    [nil, {}, [], [nil], [[0]], [["0", 0]], [[0, 0.0]], [[0, 1]], [[true, 0]]].each do |samples|
      expect(report_for(samples: samples).flat_map(&:keys)).not_to include("suggested_inputs")
    end
  end

  it "does not invoke project Integer comparison overrides" do
    native = Integer.instance_method(:>=)
    gaps = begin
      Integer.define_method(:>=) do |other|
        raise "called project comparison" if [self, other] == [-1, 0]

        native.bind_call(self, other)
      end
      report_for
    ensure
      Integer.define_method(:>=, native)
    end
    expect(gaps.flat_map(&:keys)).not_to include("suggested_inputs")
  end

  it "rejects records marked invalid or static even when their source identity matches" do
    %w[invalid static].each do |flag|
      %w[comparison integer_literal].each do |operator|
        gaps = report_for do |records, target|
          record = operator == "integer_literal" ? target : records.find { |entry| entry.fetch("operator") == operator }
          record[flag] = true
        end
        expect(gaps.flat_map(&:keys)).not_to include("suggested_inputs")
      end
    end
  end

  it "requires exact current identities and source spans for both records" do
    %w[id full_id site subject operator replacement mode original mutated method_hash start_offset end_offset location
       original_operator fixed_operands]
      .each do |key|
      gaps = report_for do |records, _target|
        records.find { |entry| entry.fetch("operator") == "comparison" }[key] = nil
      end
      expect(gaps.flat_map(&:keys)).not_to include("suggested_inputs")
    end
    %w[id full_id site subject operator replacement mode original mutated method_hash start_offset end_offset].each do |key|
      gaps = report_for { |_records, target| target[key] = nil }
      expect(gaps.flat_map(&:keys)).not_to include("suggested_inputs")
    end
    expect(report_for { |_records, target| target.fetch("location")["column"] += 1 }.flat_map(&:keys)).not_to include("suggested_inputs")
    shifted = "# shifted\ndef label(value)\n  value >= 0 ? '+' : '-'\nend"
    expect(report_for(report_source: shifted).flat_map(&:keys)).not_to include("suggested_inputs")
    expect(report_for(report_source: "def broken(").flat_map(&:keys)).not_to include("suggested_inputs")
  end

  it "requires the immediate live parent comparison and excludes load and disabled evidence" do
    gaps = report_for do |records, target|
      records.reject! { |entry| entry.fetch("operator") == "comparison" }
      target["literal_suggestion"] = { "inputs" => [[-1, 0]], "reason" => "untrusted hint" }
    end
    expect(gaps.flat_map(&:keys)).not_to include("suggested_inputs")
    expect(gaps.map { |gap| gap.fetch("hint") }.join).not_to include("untrusted hint")
    %w[comparison integer_literal].each do |operator|
      gaps = report_for do |records, target|
        record = operator == "integer_literal" ? target : records.find { |entry| entry.fetch("operator") == operator }
        record["load_reached"] = true
      end
      expect(gaps.flat_map(&:keys)).not_to include("suggested_inputs")
    end
    expect(report_for(expression: "value >= 0 + 2").flat_map(&:keys)).not_to include("suggested_inputs")
    expect(report_for(expression: "2 >= 0", samples: [[2, 0]]).flat_map(&:keys)).not_to include("suggested_inputs")
    code = "def label(value)\n  value >= 0 ? '+' : '-'\nend"
    ["using Module.new\n#{code}", code.sub("  value", "  # ripr:disable-next-line comparison\n  value")].each do |unsupported|
      expect(report_for(code: unsupported).flat_map(&:keys)).not_to include("suggested_inputs")
    end
  end
end
