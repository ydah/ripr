# frozen_string_literal: true

require "fileutils"
require "json_schemer"
require "open3"
require "tmpdir"
require "stringio"
require "ripr/config"
require "ripr/core/analyzer"
require "ripr/reporters"

RSpec.describe "comparison chain inputs" do
  let(:source) do
    <<~RUBY
      class Sample
        attr_reader :action, :position, :element

        def initialize(action, position, element)
          @action, @position, @element = action, position, element
        end

        def ==(other)
          action == other.action && position == other.position && element == other.element
        end

        def <=>(other)
          r = action <=> other.action
          r = position <=> other.position if r.zero?
          r = element <=> other.element if r.zero?
          r
        end
      end
    RUBY
  end

  def run_report(directory, *flags, full: true, command: "run", paths: ["lib/sample.rb"], expected: 0)
    executable = File.expand_path("../exe/ripr", __dir__)
    args = [RbConfig.ruby, executable, command, *(["--full"] if full), "--jobs", "1", *flags, *paths]
    output, error, status = Open3.capture3(*args, chdir: directory)
    expect(status.exitstatus).to eq(expected), error
    yield error if block_given?
    output
  end

  def in_string_project(values: '[["b", 0, "b"], ["a", 2, "a"]]', code: source)
    Dir.mktmpdir("ripr-string-comparison-inputs") do |directory|
      %w[lib test].each { |name| FileUtils.mkdir_p(File.join(directory, name)) }
      File.write(File.join(directory, "lib/sample.rb"), code)
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"
        class SampleTest < Minitest::Test
          def test_equal_fields
            #{values}.each do |values|
              assert_equal Sample.new(*values), Sample.new(*values)
            end
          end
        end
      RUBY
      yield directory
    end
  end

  it "uses exact String observations for the remaining comparison steps without changing numeric guidance" do
    in_string_project do |directory|
      flags = %w[--reporter agent-v2 --reporter agent --reporter json]
      modern, legacy = run_report(directory, *flags).lines.map { |line| JSON.parse(line) }
      gaps = modern.fetch("gaps").select { |gap| gap.fetch("subject") == "Sample#<=>" }
      expect(gaps.count { |gap| gap.key?("comparison_inputs") }).to eq(6)
      expect(gaps.count { |gap| gap.dig("comparison_inputs", "values") == [0, 2] }).to eq(4)
      string_gaps = gaps.select { |gap| gap.dig("comparison_inputs", "values") == %w[b a] }
      expect(string_gaps.size).to eq(2)
      expect(string_gaps).to all(include("hint" => include('["b","a"]', "(left <=> right) == 1", "(right <=> left) == -1")))
      expect(legacy.except("run")).to eq(JSON.parse(run_report(directory, "--reporter", "agent", full: false)).except("run"))
      cached = JSON.parse(run_report(directory, "--reporter", "agent-v2", full: false))
      expect(cached.fetch("run").fetch("metrics").fetch("baseline_tests_run")).to eq(0)
      expect(cached.fetch("gaps")).to eq(modern.fetch("gaps"))

      output = run_report(directory, "--reporter", "text", "--reporter", "html", full: false)
      expect(output).to include('["b","a"]', "(left <=> right) == 1")
      mte = JSON.parse(File.read(File.join(directory, ".ripr/report/mutation.json"), encoding: "UTF-8"))
      mutations = mte.fetch("files").fetch("lib/sample.rb").fetch("mutants").to_h { |mutant| [mutant.fetch("id"), mutant] }
      expect(string_gaps.map { |gap| mutations.fetch(gap.fetch("id")).fetch("statusReason") })
        .to all(include('["b","a"]', "(left <=> right) == 1"))

      path = File.join(directory, ".ripr/snapshot.json")
      snapshot = JSON.parse(File.read(path))
      expect(snapshot.fetch("mutants").values.flat_map(&:keys)).not_to include("string_samples", "comparison_inputs")
      snapshot.fetch("baseline").fetch("probe").delete("string_samples")
      File.write(path, JSON.generate(snapshot))
      older = JSON.parse(run_report(directory, "--reporter", "agent-v2", full: false))
      expect(older.dig("run", "metrics", "baseline_tests_run")).to eq(0)
      expect(older.fetch("gaps").count { |gap| gap.key?("comparison_inputs") }).to eq(4)

      disabled = JSON.parse(run_report(directory, "--reporter", "agent-v2", "--no-samples"))
      expect(disabled.fetch("gaps").flat_map(&:keys)).not_to include("comparison_inputs")
      expect(JSON.parse(File.read(path)).dig("baseline", "probe").fetch("string_samples", {})).to be_empty
    end
  end

  it "declines formatted, lossy and refined String observations in real runs" do
    cases = [
      ["[[:a, 0, :left], [:b, 2, :right]]", source],
      ['[["a" * 40, 0, "x" * 40], ["b" * 40, 2, "y" * 40]]', source],
      ['[["a".encode("UTF-16LE"), 0, "x".encode("UTF-16LE")], ["b".encode("UTF-16LE"), 2, "y".encode("UTF-16LE")]]', source],
      ['[["b", 0, "b"], ["a", 2, "a"]]', "using Module.new\n#{source}"]
    ]
    cases.each do |values, code|
      in_string_project(values: values, code: code) do |directory|
        report = JSON.parse(run_report(directory, "--reporter", "agent-v2"))
        expect(report.fetch("gaps").count { |gap| gap.key?("comparison_inputs") }).to eq(4)
      end
    end
  end

  it "preserves exact String guidance through a shared shard baseline and merge" do
    in_string_project do |directory|
      File.write(File.join(directory, ".gitignore"), ".ripr/\n")
      %w[init add commit].zip([["-q"], ["."], ["-qm", "fixture"]]).each do |command, arguments|
        _, error, status = Open3.capture3("git", "-c", "user.name=Ripr", "-c", "user.email=ripr@example.test",
                                          "-c", "maintenance.auto=false", command, *arguments, chdir: directory)
        expect(status).to be_success, error
      end
      run_report(directory, "1", command: "shard-plan", full: false)
      options = %w[--reporter agent-v2]
      shard = JSON.parse(run_report(directory, *options, "--shard", "1/1", full: false))
      merged = JSON.parse(run_report(directory, *options, command: "merge", full: false, paths: [".ripr/report/shard.json"]))
      expect(merged.fetch("gaps")).to eq(shard.fetch("gaps"))
      expect(merged.fetch("gaps").count { |gap| gap.key?("comparison_inputs") }).to eq(6)

      plan_path = File.join(directory, ".ripr/shard-plan.json")
      plan = JSON.parse(File.read(plan_path))
      plan.fetch("baseline").fetch("probe")["string_samples"] = { "unknown" => [%w[a b]] }
      File.write(plan_path, JSON.generate(plan))
      artifact_path = File.join(directory, ".ripr/report/shard.json")
      artifact = JSON.parse(File.read(artifact_path)).merge("plan_digest" => Digest::SHA256.file(plan_path).hexdigest)
      File.write(artifact_path, JSON.generate(artifact))
      run_report(directory, *options, command: "merge", full: false, paths: [".ripr/report/shard.json"], expected: 1) do |error|
        expect(error).to include("invalid String observations")
      end
    end
  end

  def report_for(code = source, samples: [[0, 0], [2, 2]], report_source: code, string_samples: {})
    analysis = Ripr::Core::Analyzer.call(code, "lib/sample.rb")
    records = JSON.parse(JSON.generate(analysis.fetch(:mutants))).map do |mutant|
      mutant.merge("status" => mutant.fetch("subject").end_with?("#<=>") ? "not_reached" : "killed",
                   "observed" => mutant.fetch("original") == "position == other.position" ? samples : [], "covering_tests" => [])
    end
    yield records if block_given?
    context = Data.define(:sources, :static, :framework, :metrics, :changed_source_lines, :public_subjects)
                  .new({ "lib/sample.rb" => report_source }, 0, "minitest", { "reused" => 0, "baseline_tests_run" => 1 }, {}, {})
    output = StringIO.new
    Ripr::Reporters.write(records, context, Ripr::Config.load({ reporters: ["agent-v2"] }), stdout: output, string_samples: string_samples)
    JSON.parse(output.string).fetch("gaps")
  end

  it "asserts the sign implied by the sampled native Integer values" do
    gaps = report_for(samples: [[2, 2], [0, 0]]).select { |gap| gap.key?("comparison_inputs") }
    expect(gaps.size).to eq(4)
    gaps.each do |gap|
      expect(gap.fetch("comparison_inputs").fetch("values")).to eq([2, 0])
      expect(gap.fetch("hint")).to include("fixture instances", "(left <=> right) == 1", "(right <=> left) == -1")
    end
  end

  it "keeps numeric guidance when a native String comparison was unavailable at startup" do
    comparators = Ripr::Value::VALUE_COMPARATORS
    stub_const("Ripr::Value::VALUE_COMPARATORS", comparators.merge(String => comparators.fetch(String).merge(:<=> => nil)))

    expect(report_for.count { |gap| gap.key?("comparison_inputs") }).to eq(4)
  end

  it "renders String values as Ruby literals without calling a project dump override" do
    values = ["\#{raise \"interpolated\"}", "quote\"\\\n"]
    samples = values.map { |value| [value, value] }
    strings = {}
    original = String.instance_method(:dump)
    begin
      String.define_method(:dump) { raise "called a project String renderer" }
      gaps = report_for(samples: samples, string_samples: strings) do |records|
        equality = records.find { |record| record.fetch("original") == "position == other.position" }
        strings[equality.fetch("site")] = samples
      end
    ensure
      String.define_method(:dump, original)
    end
    guided = gaps.select { |gap| gap.key?("comparison_inputs") }
    expect(guided.size).to eq(4)
    literal = guided.first.fetch("hint")[/with values (.*?) for /, 1]
    expect(RubyVM::InstructionSequence.compile(literal).eval).to eq(values)
  end

  it "requires native Integer evidence with two distinct values" do
    [[], [[0, 0]], [%w[0 0], %w[2 2]], [[0.0, 0.0], [2.0, 2.0]], [[nil, nil], [true, false]]].each do |samples|
      expect(report_for(samples: samples).flat_map(&:keys)).not_to include("comparison_inputs")
    end
  end

  it "ignores comparison inputs supplied as serialized record metadata" do
    gaps = report_for(samples: [%w[a a], %w[b b]]) do |records|
      records.each do |record|
        record["comparison_inputs"] = { "left" => "position", "right" => "other.position", "values" => [0, 2], "zero_comparisons" => [] }
      end
    end
    expect(gaps.flat_map(&:keys)).not_to include("comparison_inputs")
    expect(gaps.map { |gap| gap.fetch("hint") }.join).not_to include("fixture instances")
  end

  it "requires a strict zero-guarded comparison chain" do
    [
      source.sub("if r.zero?", "unless r.zero?"),
      source.sub("if r.zero?", "if !r.zero?"),
      source.sub("if r.zero?", "if r.zero? || true"),
      source.sub("r = position", "s = position"),
      source.sub("    r\n", "    r + 1\n"),
      source.sub("def <=>(other)", "def <=>(other = nil)"),
      source.sub("r = position <=> other.position", "r = position <=> other&.position"),
      source.sub("r = action <=>", "r = [action] <=>")
    ].each do |code|
      expect(report_for(code).flat_map(&:keys)).not_to include("comparison_inputs")
    end
  end

  it "requires the current source and exact equality record identity and spans" do
    expect(report_for(report_source: "# shifted\n#{source}").flat_map(&:keys)).not_to include("comparison_inputs")
    expect(report_for(report_source: "class Sample; def broken(").flat_map(&:keys)).not_to include("comparison_inputs")
    %w[id full_id subject original mutated method_hash start_offset end_offset location].each do |key|
      gaps = report_for do |records|
        record = records.find { |mutant| mutant.fetch("original") == "position == other.position" }
        record[key] = nil
      end
      expect(gaps.flat_map(&:keys)).not_to include("comparison_inputs")
    end
    expect(report_for do |records|
      records.reject! { |mutant| mutant.fetch("subject") == "Sample#==" }
    end.flat_map(&:keys)).not_to include("comparison_inputs")
  end

  it "requires the target's current identity and span without changing other targets" do
    %w[id subject original mutated method_hash start_offset end_offset location].each do |key|
      damaged = nil
      gaps = report_for do |records|
        record = records.find { |mutant| mutant.fetch("original") == "r = position <=> other.position if r.zero?" }
        damaged = record.fetch("full_id")
        record[key] = case key
                      when "subject" then "Other#<=>"
                      when "location" then record.fetch(key).merge("column" => 1)
                      end
      end
      expect(gaps.find { |gap| gap.fetch("full_id") == damaged }).not_to have_key("comparison_inputs")
      expect(gaps.count { |gap| gap.key?("comparison_inputs") }).to eq(3)
    end
  end

  it "omits guidance for redefined comparison or equality methods" do
    [
      source.sub("  def <=>(other)", "  def ==(other); position == other.position; end\n  def <=>(other)"),
      source.sub("  def <=>(other)", "  def <=>(other); position <=> other.position; end\n  def <=>(other)")
    ].each do |code|
      expect(report_for(code).flat_map(&:keys)).not_to include("comparison_inputs")
    end
  end

  it "offers independently observed numeric field values for an unreached comparison chain through all reports" do
    Dir.mktmpdir("ripr-comparison-inputs") do |directory|
      %w[lib test].each { |name| FileUtils.mkdir_p(File.join(directory, name)) }
      File.write(File.join(directory, "lib/sample.rb"), source)
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"

        class SampleTest < Minitest::Test
          def test_equal_fields
            [[:a, 0, :left], [:b, 2, :right]].each do |fields|
              assert_equal Sample.new(*fields), Sample.new(*fields)
            end
          end
        end
      RUBY
      flags = %w[--reporter agent-v2 --reporter agent --reporter json]
      reports = run_report(directory, *flags).lines.map { |line| JSON.parse(line) }
      gaps = reports.first.fetch("gaps").select { |gap| gap.fetch("subject") == "Sample#<=>" }
      guided, generic = gaps.partition { |gap| gap.key?("comparison_inputs") }
      expect(guided.size).to eq(4)
      inputs = { "left" => "position", "right" => "other.position", "values" => [0, 2],
                 "zero_comparisons" => ["action <=> other.action", "element <=> other.element"] }
      expect(guided).to all(include("stage" => "not_reached", "action" => "add_test", "observed" => [], "comparison_inputs" => inputs))
      expect(generic.map { |gap| gap.fetch("original") }).to contain_exactly("r.zero?", "r = element <=> other.element if r.zero?")
      guided.each do |gap|
        expect(gap.fetch("hint")).to include("position", "action <=> other.action", "element <=> other.element", "zero", "independently",
                                             "Sample#==", "fixture instances", "(left <=> right) == -1", "(right <=> left) == 1")
      end
      expect(reports.last.fetch("gaps").select { |gap| gap.fetch("subject") == "Sample#<=>" }
                    .map { |gap| gap.fetch("id") })
        .to eq(gaps.map { |gap| gap.fetch("id") })
      expect(reports.last.fetch("gaps").flat_map(&:keys)).not_to include("comparison_inputs", "suggested_inputs")
      legacy = JSON.parse(run_report(directory, "--reporter", "agent"))
      comparison_gaps = ->(report) { report.fetch("gaps").select { |gap| gap.fetch("subject") == "Sample#<=>" } }
      expect(comparison_gaps.call(reports.last)).to eq(comparison_gaps.call(legacy))
      reports.zip(%w[agent-v2 agent-v1]).each do |report, name|
        schema = JSONSchemer.schema(Pathname.new(File.expand_path("../schema/#{name}.json", __dir__)))
        expect(schema.validate(report).to_a).to be_empty
      end

      output = run_report(directory, "--reporter", "text", "--reporter", "json")
      expect(output).to include("position <=> other.position", "[0,2]", "return zero", "independently")
      mte = JSON.parse(File.read(File.join(directory, ".ripr/report/mutation.json"), encoding: "UTF-8"))
      by_id = mte.fetch("files").fetch("lib/sample.rb").fetch("mutants").to_h { |mutant| [mutant.fetch("id"), mutant] }
      guided.each do |gap|
        expect(by_id.fetch(gap.fetch("id"))).to include("status" => "NoCoverage")
        expect(by_id.fetch(gap.fetch("id")).fetch("statusReason")).to include("[0,2]", "position <=> other.position", "return zero",
                                                                              "independently")
      end
      cached = JSON.parse(File.read(File.join(directory, ".ripr/snapshot.json"))).fetch("mutants").values
      expect(cached.flat_map(&:keys)).not_to include("comparison_inputs", "suggested_inputs")

      partial = JSON.parse(run_report(directory, "--reporter", "agent-v2", "--only", guided.first.fetch("id")))
      expect(partial.fetch("gaps").flat_map(&:keys)).not_to include("comparison_inputs", "suggested_inputs")
      no_samples = JSON.parse(run_report(directory, "--reporter", "agent-v2", "--no-samples"))
      expect(no_samples.fetch("gaps").select { |gap| gap.fetch("subject") == "Sample#<=>" }.flat_map(&:keys))
        .not_to include("comparison_inputs", "suggested_inputs")
    end
  end
end
