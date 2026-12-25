# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"
require "tmpdir"

RSpec.describe "ripr repeated baselines" do
  let(:executable) { File.expand_path("../exe/ripr", __dir__) }

  def with_project(tests, framework: :minitest)
    Dir.mktmpdir("ripr-stability") do |directory|
      Dir.chdir(directory) do
        Dir.mkdir("lib")
        File.write("lib/sample.rb", "module Sample; def self.adult?(age); age >= 18; end; end\n")
        if framework == :minitest
          Dir.mkdir("test")
          File.write("test/sample_test.rb", <<~RUBY)
            require "minitest/autorun"
            require "sample"
            class SampleTest < Minitest::Test
              #{tests}
            end
          RUBY
        else
          Dir.mkdir("spec")
          File.write("spec/sample_spec.rb", <<~RUBY)
            require "sample"
            RSpec.describe Sample do
              #{tests}
            end
          RUBY
        end
        yield
      end
    end
  end

  def command(*arguments, expected: 0)
    output, error, status = Open3.capture3(RbConfig.ruby, executable, "--reporter", "agent", "--operators", "comparison", *arguments)
    expect(status.exitstatus).to eq(expected), error
    [output.empty? ? nil : JSON.parse(output), error]
  end

  it "quarantines changing outcomes, reports observed time and randomness, and uses a fresh retained baseline" do
    with_project(<<~RUBY) do
      def test_flaky
        Time.now
        rand
        seen = File.exist?("marker")
        File.write("marker", "seen")
        refute seen
      end

      def test_stable
        assert Sample.adult?(18)
      end
    RUBY
      report, warnings = command("--baseline-runs", "2")
      expect(warnings).to include("SampleTest#test_flaky", "outcome changed", "clock", "random")
      expect(report.fetch("summary").fetch("killed")).to eq(1)
      expect(report.fetch("run").fetch("metrics")).to include("baseline_tests_run" => 6, "reused" => 0)
      expect(File).not_to exist(".ripr/snapshot.json")
    end
  end

  it "attributes quarantine hints to clock and random calls made by the project" do
    Dir.mktmpdir("ripr-external-helper") do |directory|
      helper = File.join(directory, "helper.rb")
      File.write(helper, <<~RUBY)
        require "securerandom"

        module ExternalHelper
          def self.sample
            Process.clock_gettime(Process::CLOCK_MONOTONIC)
            SecureRandom.random_number(10)
            Date.today
            DateTime.now
          end
        end
      RUBY

      with_project(<<~RUBY) do
        require "date"
        require #{helper.dump}

        def test_clock
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
          change_outcome
        end

        def test_date
          Date.today
          change_outcome
        end

        def test_datetime
          DateTime.now
          change_outcome
        end

        def test_seed
          Random.new_seed
          change_outcome
        end

        def test_secure_random
          SecureRandom.random_number(10)
          change_outcome
        end

        def test_external_helper
          ExternalHelper.sample
          change_outcome
        end

        def test_lookalikes
          clock_gettime
          random_number
          today
          now
          change_outcome
        end

        def test_stable
          assert Sample.adult?(18)
        end

        def clock_gettime = 0
        def random_number = 1
        def today = 2
        def now = 3

        def change_outcome
          seen = File.exist?(name)
          File.write(name, "seen")
          refute seen
        end
      RUBY
        report, warnings = command("--baseline-runs", "2")
        expect(warnings.lines.grep(/\Aripr: quarantined /).map(&:strip)).to contain_exactly(
          "ripr: quarantined SampleTest#test_clock: outcome changed (observed clock calls)",
          "ripr: quarantined SampleTest#test_date: outcome changed (observed clock calls)",
          "ripr: quarantined SampleTest#test_datetime: outcome changed (observed clock calls)",
          "ripr: quarantined SampleTest#test_seed: outcome changed (observed random calls)",
          "ripr: quarantined SampleTest#test_secure_random: outcome changed (observed random calls)",
          "ripr: quarantined SampleTest#test_external_helper: outcome changed",
          "ripr: quarantined SampleTest#test_lookalikes: outcome changed"
        )
        expect(report.fetch("summary").fetch("killed")).to eq(1)
      end
    end
  end

  it "quarantines variable mutation reach even when both test outcomes pass" do
    with_project(<<~RUBY) do
      def test_conditional
        Sample.adult?(18) unless File.exist?("marker")
        File.write("marker", "seen")
        assert true
      end

      def test_stable
        assert true
      end
    RUBY
      report, warnings = command("--baseline-runs", "2")
      expect(warnings).to include("SampleTest#test_conditional", "mutation reach changed")
      expect(report.fetch("summary").fetch("not_reached")).to eq(1)
    end
  end

  it "quarantines varying infection when the test still reaches the same mutation" do
    with_project(<<~RUBY) do
      def test_conditional
        assert Sample.adult?(File.exist?("marker") ? 21 : 18)
        File.write("marker", "seen")
      end

      def test_stable
        assert Sample.adult?(18)
      end
    RUBY
      report, warnings = command("--baseline-runs", "2")
      expect(warnings).to include("test_conditional: mutation infection changed")
      expect(report.fetch("summary").fetch("killed")).to eq(1)
    end
  end

  it "quarantines changes at earlier sites when the same test reaches an unchanged site last" do
    with_project(<<~RUBY) do
      def test_conditional
        seen = File.exist?("marker")
        Sample.adult?(18) unless seen
        assert Sample.eligible?(seen ? 22 : 21)
        assert Sample.senior?(65)
        File.write("marker", "seen")
      end

      def test_stable
        assert Sample.senior?(65)
      end
    RUBY
      File.write("lib/sample.rb", <<~RUBY)
        module Sample
          def self.adult?(age) = age >= 18
          def self.eligible?(age) = age >= 21
          def self.senior?(age) = age >= 65
        end
      RUBY

      report, warnings = command("--baseline-runs", "2")
      warning = "ripr: quarantined SampleTest#test_conditional: mutation reach changed, mutation infection changed"
      expect(warnings.lines.grep(/\Aripr: quarantined /).map(&:strip)).to eq([warning])
      expect(report.fetch("run").fetch("metrics")).to include("baseline_tests_run" => 6)
      expect(report.fetch("summary")).to include("killed" => 1, "not_reached" => 2)
    end
  end

  it "fails if a test always fails even when its mutation reach changes" do
    with_project(<<~RUBY) do
      def test_failing
        Sample.adult?(18) unless File.exist?("marker")
        File.write("marker", "seen")
        flunk "always fails"
      end

      def test_stable
        assert Sample.adult?(18)
      end
    RUBY
      _report, error = command("--baseline-runs", "2", expected: 4)
      expect(error).to include("SampleTest#test_failing", "always fails")
    end
  end

  it "fails when quarantining a test makes a previously passing test fail" do
    with_project(<<~RUBY) do
      def test_flaky
        $initialized = true
        seen = File.exist?("marker")
        File.write("marker", "seen")
        refute seen
      end

      def test_stable
        assert $initialized, "requires setup from another test"
        assert Sample.adult?(18)
      end
    RUBY
      _report, error = command("--baseline-runs", "2", expected: 4)
      expect(error).to include("SampleTest#test_flaky", "requires setup from another test")
    end
  end

  it "does not credit a kill when a retained test fails alone on original code" do
    with_project(<<~RUBY) do
      def test_a_flaky
        seen = File.exist?("marker")
        File.write("marker", "seen")
        refute seen
      end

      def test_b_sets_up_state
        $initialized = true
        assert true
      end

      def test_c_covers_mutation
        adult = Sample.adult?(18)
        assert $initialized, "requires setup from another test"
        assert adult
      end
    RUBY
      report, warnings = command("--baseline-runs", "2")
      expect(warnings).to include("could not verify kill", "on original code", "requires setup from another test")
      expect(report.fetch("summary")).to include("killed" => 0, "error" => 1)
    end
  end

  it "rejects changed mutation evidence when rerunning the retained tests" do
    with_project(<<~RUBY) do
      def test_a_flaky
        $full_suite = true
        seen = File.exist?("initial-run")
        File.write("initial-run", "seen")
        refute seen
      end

      def test_b_retained
        assert Sample.adult?(age)
      end

      def test_c_retained
        assert Sample.adult?(age)
        File.write("retained-run", "seen") unless $full_suite
      end

      def age
        $full_suite || File.exist?("retained-run") ? 18 : 21
      end
    RUBY
      _report, error = command("--baseline-runs", "2", expected: 4)
      expect(error).to include("retained tests changed across runs: SampleTest#test_b_retained, SampleTest#test_c_retained",
                               "quarantined SampleTest#test_a_flaky: outcome changed")
    end
  end

  it "rejects changing RSpec execution order when both examples still pass" do
    with_project(<<~RUBY, framework: :rspec) do
      RSpec.configure do |config|
        config.register_ordering(:alternate) { |items| File.exist?("first-run") ? items.reverse : items }
      end

      context "with varying execution order", order: :alternate do
        after(:context) { File.write("first-run", "seen") }

        it "runs the first example" do
          File.open("order", "a") { |file| file.write("1") }
          expect(Sample.adult?(18)).to be(true)
        end

        it "runs the second example" do
          File.open("order", "a") { |file| file.write("2") }
          expect(Sample.adult?(21)).to be(true)
        end
      end
    RUBY
      _report, error = command("--baseline-runs", "2", expected: 4)
      expect(File.read("order")).to eq("1221")
      expect(error).to include("test execution order changed across runs")
    end
  end

  it "rejects a stable failing baseline" do
    with_project("def test_failing; assert Sample.adult?(17), 'always fails'; end") do
      _report, error = command("--baseline-runs", "2", expected: 4)
      expect(error).to include("always fails")
    end
  end

  it "reports each quarantine when no stable test remains" do
    with_project(<<~RUBY) do
      def refute_repeat(marker)
        seen = File.exist?(marker)
        File.write(marker, "seen")
        yield if seen && block_given?
        refute seen
      end

      def test_clock_and_random
        refute_repeat("clock-and-random") do
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
          Random.random_number
          Sample.adult?(18)
        end
      end

      def test_fresh_seed
        refute_repeat("fresh-seed") { Random.new_seed }
      end

      def test_plain
        refute_repeat("plain")
      end
    RUBY
      _report, error = command("--baseline-runs", "2", expected: 4)
      diagnostics = error.lines.map(&:chomp).grep(/\A(?:ripr: baseline failed:|quarantined )/)
      expect(diagnostics).to eq([
                                  "ripr: baseline failed: no stable tests remain",
                                  "quarantined SampleTest#test_clock_and_random: outcome changed, mutation reach changed, " \
                                  "mutation infection changed (observed clock and random calls)",
                                  "quarantined SampleTest#test_fresh_seed: outcome changed (observed random calls)",
                                  "quarantined SampleTest#test_plain: outcome changed"
                                ])
    end
  end

  it "detects an RSpec example changing between pending and passed" do
    with_project(<<~RUBY, framework: :rspec) do
      it "changes outcome" do
        seen = File.exist?("marker")
        File.write("marker", "seen")
        skip "not run this time" unless seen
      end

      it "kills the mutant" do
        expect(Sample.adult?(18)).to eq(true)
      end
    RUBY
      report, warnings = command("--baseline-runs", "2")
      expect(warnings).to include("sample_spec.rb", "outcome changed")
      expect(report.fetch("summary").fetch("killed")).to eq(1)
    end
  end

  it "fails when only a declared RSpec skip remains after quarantine" do
    with_project(<<~RUBY, framework: :rspec) do
      RSpec.configure { |config| config.before(:suite) { Sample.adult?(18) } }

      it "changes outcome" do
        seen = File.exist?("marker")
        File.write("marker", "seen")
        expect(seen).to be(false)
      end

      it "is always skipped", skip: true do
        raise "must never run"
      end
    RUBY
      _report, error = command("--baseline-runs", "2", expected: 4)
      expect(error).to include("sample_spec.rb", "quarantined", "no stable tests remain")
    end
  end

  it "fails if mutation reach changes outside an example" do
    with_project(<<~RUBY, framework: :rspec) do
      before(:context) do
        Sample.adult?(18) unless File.exist?("marker")
        File.write("marker", "seen")
      end

      it "kills the mutant" do
        expect(Sample.adult?(18)).to eq(true)
      end
    RUBY
      _report, error = command("--baseline-runs", "2", expected: 4)
      expect(error).to include("unattributed mutation reach changed")
    end
  end

  it "reports a suite failure even when an example also fails" do
    with_project(<<~RUBY, framework: :rspec) do
      RSpec.configure { |config| config.after(:suite) { raise "suite failure" } }

      it "fails" do
        expect(Sample.adult?(17)).to eq(true)
      end
    RUBY
      _report, error = command("--baseline-runs", "2", expected: 4)
      expect(error).to include("suite failure")
    end
  end

  it "preserves the prior snapshot when the repeated baseline worker exits without a result" do
    with_project(<<~RUBY) do
      def test_stable
        exit! 17 if File.exist?("exit-worker")
        assert Sample.adult?(18)
      end
    RUBY
      command
      snapshot = File.binread(".ripr/snapshot.json")
      File.write("exit-worker", "")

      report, error = command("--baseline-runs", "2", expected: 4)
      expect(report).to be_nil
      expect(error).to include("baseline failed: child exited without a valid result")
      expect(File.binread(".ripr/snapshot.json")).to eq(snapshot)
    end
  end

  it "uses the configured timeout base for repeated baseline workers" do
    with_project(<<~RUBY) do
      Process.singleton_class.prepend(Module.new do
        def clock_gettime(clock, ...)
          time = super
          clock == Process::CLOCK_MONOTONIC ? time * 2000 : time
        end
      end)

      def test_slow
        sleep 0.5
        assert Sample.adult?(18)
      end
    RUBY
      report, error = command("--baseline-runs", "2", expected: 4)
      expect(report).to be_nil
      expect(error).to include("baseline failed: timeout")
      expect(File).not_to exist(".ripr/snapshot.json")

      report, = command("--baseline-runs", "2", "--timeout-base", "60000000")
      expect(report.fetch("run").fetch("metrics")).to include("baseline_tests_run" => 2, "reused" => 0)
      expect(report.fetch("summary")).to include("killed" => 1, "timeout" => 0)
    end
  end

  it "preserves a previous snapshot and still reruns a stable baseline" do
    with_project("def test_stable; assert Sample.adult?(18); end") do
      command
      snapshot = File.binread(".ripr/snapshot.json")
      report, = command("--baseline-runs", "3")
      expect(report.fetch("run").fetch("metrics")).to include("baseline_tests_run" => 3, "reused" => 0)
      expect(File.binread(".ripr/snapshot.json")).to eq(snapshot)
    end
  end

  it "rejects a zero baseline count" do
    _report, error = command("--baseline-runs", "0", expected: 1)
    expect(error).to include("baseline-runs must be a positive integer")
  end
end
