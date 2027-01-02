# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "json_schemer"
require "open3"
require "rbconfig"
require "tmpdir"

RSpec.describe "agent diagnosis and triage" do
  let(:root) { File.expand_path("..", __dir__) }
  let(:v2_schema_path) { File.join(root, "schema/agent-v2.json") }

  def ripr(directory, *options)
    output, error, status = Open3.capture3(RbConfig.ruby, File.join(root, "exe/ripr"), "--jobs", "1", *options, chdir: directory)
    expect(status).to be_success, error
    output.force_encoding(Encoding::UTF_8)
  end

  def agent_report(directory, *options)
    flags = %w[--jobs 1 --reporter agent-v2 --reporter agent] + options
    output, error, status = Open3.capture3(RbConfig.ruby, File.join(root, "exe/ripr"), *flags, chdir: directory)
    expect(status).to be_success, error
    reports = output.force_encoding(Encoding::UTF_8).lines.map { |line| JSON.parse(line) }
    expect(reports.map { |report| report.fetch("schema") }).to eq(%w[ripr.agent/v2 ripr.agent/v1])
    reports.zip([v2_schema_path, File.join(root, "schema/agent-v1.json")]).each do |report, path|
      schema = JSONSchemer.schema(Pathname.new(path))
      expect(schema.validate(report).to_a).to be_empty
    end
    current, legacy = reports
    stages = %w[not_propagated not_revealed]
    summary = current.fetch("summary")
    expected_summary = summary.except(*stages).merge("not_detected" => summary.fetch("not_detected") + summary.values_at(*stages).sum)
    expect(legacy.fetch("summary")).to eq(expected_summary)
    expected_gaps = current.fetch("gaps").to_h do |gap|
      stage = gap.fetch("stage")
      kind = stages.include?(stage) ? "not_detected" : stage
      suggested_inputs = stage == "not_infected" ? gap["suggested_inputs"] : nil
      [gap.fetch("full_id"), [kind, suggested_inputs, gap["propagation"]]]
    end
    legacy_gaps = legacy.fetch("gaps").to_h { |gap| [gap.fetch("full_id"), gap.values_at("kind", "suggested_inputs", "propagation")] }
    expect(legacy_gaps).to eq(expected_gaps)
    current
  end

  def git(directory, *arguments)
    _output, error, status = Open3.capture3("git", *arguments, chdir: directory)
    raise error unless status.success?
  end

  it "names a condition that had one value in all tests instead of a possible equivalent mutation" do
    Dir.mktmpdir("ripr-constant-condition") do |directory|
      %w[lib test].each { |name| FileUtils.mkdir_p(File.join(directory, name)) }
      File.write(File.join(directory, "lib/frames.rb"), <<~RUBY)
        module Frames
          def self.check(numbers)
            raise ArgumentError, "invalid" unless numbers.size < 9

            numbers.size
          end
        end
      RUBY
      test = lambda do |inputs|
        File.write(File.join(directory, "test/frames_test.rb"), <<~RUBY)
          require "minitest/autorun"
          require_relative "../lib/frames"

          class FramesTest < Minitest::Test
            [[1], [1, 2], [3]].each { |numbers| define_method("test_\#{numbers.join}") { assert_equal numbers.size, Frames.check(numbers) } }
            #{inputs}
          end
        RUBY
      end
      arguments = %w[--full --operators integer_literal,condition_negation]
      hint = "The condition around this mutation was always true in the tests. Add a test where it is false."
      test.call("")
      gap = agent_report(directory, *arguments).fetch("gaps").first
      expect(gap).to include("operator" => "integer_literal", "stage" => "not_propagated", "hint" => hint)
      expect(gap).not_to have_key("equivalence_suspected")
      expect(ripr(directory, *arguments)).to include(hint)

      test.call("def test_other = assert_raises(ArgumentError) { Frames.check([1] * 20) }")
      expect(ripr(directory, *arguments)).not_to include("The condition around")
    end
  end

  it "names the condition that skipped a removed statement in all tests" do
    Dir.mktmpdir("ripr-skipped-statement") do |directory|
      %w[lib test].each { |name| FileUtils.mkdir_p(File.join(directory, name)) }
      File.write(File.join(directory, "lib/plan.rb"), <<~RUBY)
        class Plan
          def self.build(count)
            return new if count.nil?
            count = 9 unless count < 9
            @last = count if count > 1
            if count > 2
              @size = 1
            else
              @size = 2
            end
            new
          end

          def self.size(count)
            return 0 if count.nil?

            count + 1
          end
        end
      RUBY
      File.write(File.join(directory, "test/plan_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/plan"

        class PlanTest < Minitest::Test
          def test_build = assert_kind_of(Plan, Plan.build(5))
          3.times { |index| define_method("test_size_\#{index}") { assert_equal index + 1, Plan.size(index) } }
        end
      RUBY
      arguments = %w[--operators statement_removal,condition_negation]
      hints = lambda do |*flags|
        agent_report(directory, *arguments, *flags).fetch("gaps").select { |gap| gap["operator"] == "statement_removal" }
                                                   .to_h { |gap| [gap.fetch("original").lines.first.chomp, gap] }
      end
      gaps = hints.call("--full")
      values = gaps.transform_values { |gap| gap.fetch("hint")[/\AThe condition of this statement was always (\w+) in the tests/, 1] }
      expect(values).to include("return new if count.nil?" => "false", "count = 9 unless count < 9" => "true",
                                "return 0 if count.nil?" => "false", "@last = count if count > 1" => nil, "if count > 2" => nil)
      expect(gaps.fetch("return 0 if count.nil?")).to include("stage" => "not_propagated")
      expect(gaps.fetch("return new if count.nil?")).to include("stage" => "not_detected")
      expect(gaps.values.flat_map(&:keys)).not_to include("equivalence_suspected")
      expect(hints.call).to eq(gaps)
    end
  end

  it "says which input separates the operators && and ||" do
    require "ripr/reporters"

    hint = lambda do |original, tests: 1, **fields|
      covering = Array.new(tests) { |index| { "id" => "test#{index}" } }
      location = { "file" => "lib/sample.rb", "line" => 1, "column" => 1, "end_line" => 1, "end_column" => 2 }
      mutant = { "id" => "a", "status" => "not_propagated", "operator" => "boolean_connector", "original" => original, "mutated" => "",
                 "covering_tests" => covering, "location" => location, **fields }
      Ripr::Reporters.mte([mutant], { "lib/sample.rb" => "" }, {}).dig("files", "lib/sample.rb", "mutants", 0, "statusReason")
    end
    pair = "Add a test where only one of `a && b.size > 1` and `!c` is true."
    expect(hint.call("a && b.size > 1 || !c")).to eq("not_propagated. #{pair}")
    expect(hint.call("a && b.size > 1 || !c", tests: 3, "constant_condition" => true)).to eq("not_propagated. #{pair}")
    expect(hint.call("a &&\n  b", tests: 3)).to include("only one of `a` and `b` is true. Possible equivalent mutation.")
    ["a && [\n1].any?", "a && #{'b' * 61}"].each do |original|
      expect(hint.call(original)).to include("only one side of the expression is true")
    end
  end

  it "names only the value of a condition that is still the same in all current tests" do
    Dir.mktmpdir("ripr-condition-values") do |directory|
      %w[lib test].each { |name| FileUtils.mkdir_p(File.join(directory, name)) }
      File.write(File.join(directory, "lib/sample.rb"), <<~RUBY)
        module Sample
          def self.price(value, member)
            rate = 1
            rate = value * 0 + 1 if member && value > 3
            rate
          end
        end
      RUBY
      hints = lambda do |*members, arguments: []|
        members.each_with_index do |member, index|
          File.write(File.join(directory, "test/sample#{index}_test.rb"), <<~RUBY)
            require "minitest/autorun"
            require_relative "../lib/sample"
            class Sample#{index}Test < Minitest::Test
              def test_price = assert_equal(1, #{member.nil? ? 1 : "Sample.price(9, #{member})"})
            end
          RUBY
        end
        ripr(directory, *arguments).scan(/was always (\w+) in the tests/).flatten.uniq
      end
      expect(hints.call(true, nil)).to eq(["true"])
      # Only the test that saw the other value runs again.
      expect(hints.call(false, nil)).to eq(["false"])
      expect(hints.call(true, nil)).to eq(["true"])
      # The first test is the same, so the results of the mutations that only it reaches are reused.
      expect(hints.call(true, false)).to be_empty
    end
  end

  it "lists the mutations of one expression together and those of literals last" do
    Dir.mktmpdir("ripr-literal-order") do |directory|
      %w[lib test].each { |name| FileUtils.mkdir_p(File.join(directory, name)) }
      File.write(File.join(directory, "lib/layout.rb"), <<~RUBY)
        module Layout
          def self.width(size)
            padding = 12
            size += padding
            size > 40
          end
        end
      RUBY
      File.write(File.join(directory, "test/layout_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/layout"
        class LayoutTest < Minitest::Test
          def test_width = refute_nil(Layout.width(10))
        end
      RUBY
      arguments = %w[--full --operators comparison,integer_literal]
      operators = agent_report(directory, *arguments).fetch("gaps").map { |gap| gap.fetch("operator") }
      expect(operators).to eq(operators.sort).and include("comparison", "integer_literal")
      lines = ripr(directory, *arguments).lines.grep(/ id=/)
      expect(lines.grep(/:3:15 "12"/)).to contain_exactly(/ "12" → "\d+" id=\h+, "\d+" id=\h+, "\d+" id=\h+$/)
    end
  end

  it "shortens long code around the change and long lists of tests in the text report only" do
    Dir.mktmpdir("ripr-long-report") do |directory|
      %w[lib test].each { |name| FileUtils.mkdir_p(File.join(directory, name)) }
      condition = Array.new(20) { |index| "value == #{index + 10}" }.join(" || ")
      File.binwrite(File.join(directory, "lib/long.rb"), <<~RUBY.encode("EUC-JP"))
        # encoding: euc-jp
        module Long
          def self.any?(value)
            #{condition} || value == "\u3042"
          end
        end
      RUBY
      File.write(File.join(directory, "test/long_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/long"
        class LongTest < Minitest::Test
          7.times { |index| define_method("test_\#{index}") { refute_nil Long.any?(index) } }
        end
      RUBY
      arguments = %w[--full --operators boolean_connector,return_nil]
      gaps = agent_report(directory, *arguments).fetch("gaps")
      expect(gaps.map { |gap| gap.fetch("original").length }.max).to be > 300

      output = ripr(directory, *arguments)
      changes = output.scan(/"(.*)" → "(.*)" id=/)
      expect(changes.flatten.map(&:length).max).to be < 140
      expect(changes.map { |change| change.map { |code| code.include?(" && ") } }.uniq).to eq([[false, true]])
      expect(output.scan(" reached)").size).to eq(5)
      expect(output).to include("reached)\n  and 1 more. ")
    end
  end

  it "keeps the published agent v2 schema frozen" do
    fingerprint = "d29d1627b508fb90d59121f021060e5753afa44a6949f43b3af83f56a9b10bcd"
    message = "Keep schema/agent-v2.json as published. Add a new schema version for contract changes."
    expect(Digest::SHA256.file(v2_schema_path).hexdigest).to eq(fingerprint), message
  end

  it "ranks method gaps and weak tests with the native diagnostic stages" do
    Dir.mktmpdir("ripr-triage") do |directory|
      fixture = File.join(root, "test/fixtures/projects/minitest_basic")
      %w[lib test].each { |path| FileUtils.cp_r(File.join(fixture, path), directory) }
      report = agent_report(directory, "--full")
      expect(report.fetch("schema")).to eq("ripr.agent/v2")
      expect(report.fetch("summary")).to include("not_revealed" => 3, "not_propagated" => 2)

      gaps = report.fetch("gaps")
      discount = gaps.find { |gap| gap["subject"] == "Sample.discount" }
      expect(discount).to include("stage" => "not_revealed", "priority" => 2, "action" => "strengthen_assertion")
      expect(discount.fetch("propagation")).to include("test_id" => "SampleTest#test_discount_runs")
      expect(gaps.find { |gap| gap["subject"] == "Sample.unused" }).to include("stage" => "not_reached", "priority" => 2)
      expect(gaps.find { |gap| gap["stage"] == "not_infected" }).to include("priority" => 1, "suggested_inputs" => [[18, 18]])

      card = report.fetch("methods").find { |method| method["subject"] == "Sample.discount" }
      expect(card).to include("file" => "lib/sample.rb", "stages" => { "not_revealed" => 3 }, "first_gap" => discount.fetch("full_id"))
      expect(report.fetch("weak_tests")).to contain_exactly(include("id" => "SampleTest#test_discount_runs", "reached" => 3))

      expect(ripr(directory)).to include(
        "Sample.discount (lib/sample.rb) · 3 not revealed · Start with #{discount.fetch('id')}",
        "SampleTest#test_discount_runs (3 reached)"
      )

      git(directory, "init", "-q")
      git(directory, "add", "lib", "test")
      git(directory, "-c", "user.name=ripr", "-c", "user.email=ripr@example.test", "commit", "-qm", "original")
      source = File.join(directory, "lib/sample.rb")
      File.write(source, File.read(source).sub("0.9", "0.85"))
      edited = agent_report(directory, "--since", "HEAD")
      expect(edited.fetch("gaps")).not_to be_empty
      expect(edited.fetch("gaps")).to all(include("subject" => "Sample.discount", "stage" => "not_revealed", "priority" => 3))
    end
  end

  it "shows literal case inputs for gaps in untested branch bodies" do
    Dir.mktmpdir("ripr-case-input") do |directory|
      FileUtils.mkdir_p(%w[lib test].map { |path| File.join(directory, path) })
      File.write(File.join(directory, "lib/sample.rb"), <<~RUBY)
        module Sample
          def self.amount(options)
            case options.fetch(:kind)
            when "used"
              0
            when "tail", :finished, 81
              123
            when "mixed", extra_kind
              456
            end
          end

          def self.extra_kind = :extra

          def self.heredoc_amount
            case String(<<~KIND)
              example
            KIND
            when "tail"
              789
            end
          end
        end
      RUBY
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"

        class SampleTest < Minitest::Test
          def test_used
            assert_equal 0, Sample.amount({ kind: "used" })
          end
        end
      RUBY

      flags = %w[--full --operators integer_literal]
      gaps = agent_report(directory, *flags).fetch("gaps").group_by { |gap| gap.fetch("original") }
      guidance = { "expression" => "options.fetch(:kind)", "patterns" => ['"tail"', ":finished", "81"] }
      literal = gaps.fetch("123")
      expect(literal).to all(include("stage" => "not_reached", "branch_condition" => guidance))
      other_gaps = %w[456 81 789].flat_map { |source| gaps.fetch(source) }
      expect(other_gaps.flat_map(&:keys)).not_to include("branch_condition")
      expect(ripr(directory, *flags)).to include('options.fetch(:kind) must match "tail" or :finished or 81 after earlier clauses.')
    end
  end

  it "flags possible equivalence only when method exits match across several covering tests" do
    Dir.mktmpdir("ripr-equivalence") do |directory|
      FileUtils.mkdir_p(%w[lib test].map { |path| File.join(directory, path) })
      File.write(File.join(directory, "lib/sample.rb"), <<~RUBY)
        module Sample
          def self.hidden(value)
            value >= 18
            true
          end

          def self.limited(value)
            value >= 18
            true
          end

          def self.visible(value)
            value >= 18
          end
        end
      RUBY
      File.write(File.join(directory, "test/sample_test.rb"), <<~'RUBY')
        require "minitest/autorun"
        require_relative "../lib/sample"

        class SampleTest < Minitest::Test
          [18, 19, 20].each do |age|
            define_method("test_age_#{age}") do
              assert Sample.hidden(age)
              assert Sample.limited(age) unless age == 20
              refute_nil Sample.visible(age)
            end
          end
        end
      RUBY

      arguments = %w[--operators comparison]
      report = agent_report(directory, "--full", "--reporter", "html", *arguments)
      gaps = report.fetch("gaps").to_h { |gap| [gap.fetch("subject"), gap] }
      hint = "Possible equivalent mutation. Observed method exits matched in all 3 covering tests. Review side effects before accepting."
      hidden = gaps.fetch("Sample.hidden")
      expect(hidden).to include("stage" => "not_propagated", "equivalence_suspected" => true, "hint" => hint)
      expect(hidden.fetch("covering_tests").length).to eq(3)
      limited = gaps.fetch("Sample.limited")
      expect(limited).to include("stage" => "not_propagated", "hint" => a_string_including("Try inputs"))
      expect(limited.fetch("covering_tests").length).to eq(2)
      expect(limited).not_to have_key("equivalence_suspected")
      expect(gaps.fetch("Sample.visible")).to include("stage" => "not_revealed")
      expect(gaps.fetch("Sample.visible")).not_to have_key("equivalence_suspected")
      expect(report.fetch("summary")).to include("not_propagated" => 2, "not_revealed" => 1, "survived" => 3, "score" => 0.0)
      expect(File.binread(File.join(directory, ".ripr/report/index.html"))).to include(hint)
      mte = JSON.parse(File.binread(File.join(directory, ".ripr/report/mutation.json")))
      reasons = mte.fetch("files").fetch("lib/sample.rb").fetch("mutants").map { |mutant| mutant.fetch("statusReason") }
      expect(reasons.grep(/Possible equivalent mutation/)).to eq(["not_propagated. #{hint}"])

      expect(ripr(directory, *arguments).scan(hint).length).to eq(1)

      legacy = JSON.parse(ripr(directory, *arguments, "--reporter", "agent"))
      schema = JSONSchemer.schema(Pathname.new(File.join(root, "schema/agent-v1.json")))
      expect(schema.validate(legacy).to_a).to be_empty
      expect(legacy.fetch("gaps").flat_map(&:keys)).not_to include("equivalence_suspected")
      expect(legacy.fetch("gaps").find { |gap| gap["subject"] == "Sample.hidden" }.fetch("hint")).to eq(limited.fetch("hint"))
    end
  end
end
