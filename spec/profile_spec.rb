# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"

RSpec.describe "ripr profiling" do
  let(:executable) { File.expand_path("../exe/ripr", __dir__) }
  let(:fixture) { File.expand_path("../test/fixtures/projects/minitest_basic", __dir__) }

  def command(directory, *arguments)
    output, error, status = Open3.capture3(RbConfig.ruby, executable, "--jobs", "2", "--reporter", "agent",
                                           *arguments, chdir: directory)
    expect(status).to be_success, error
    JSON.parse(output)
  end

  def with_fixture
    Dir.mktmpdir("ripr-profile") do |directory|
      %w[lib test].each { |path| FileUtils.cp_r(File.join(fixture, path), directory) }
      yield directory
    end
  end

  def profile(directory, report_dir = ".ripr/report")
    JSON.parse(File.read(File.join(directory, report_dir, "profile.json")))
  end

  it "exports cumulative phase milliseconds and nearest-rank worker latencies" do
    require "ripr/engine/profile"

    recorder = Class.new(Ripr::Engine::Profile) do
      attr_accessor :timestamp

      def now = timestamp
    end.new
    recorder.timestamp = 3.0
    recorder.phase("plan", 1.0)
    recorder.timestamp = 4.25
    recorder.phase("instrument", 4.0)
    recorder.timestamp = 5.0
    recorder.phase("plan", 4.0)
    [["b", 20], ["a", 10], ["d", 40], ["c", 30]].each do |id, duration|
      recorder.record_mutation({ "id" => id }, { "tests" => { "test" => {} } }, duration)
    end
    recorder.record_diagnosis({ "id" => "a" }, { "tests" => { "test" => {} } }, 50)

    Dir.mktmpdir("ripr-profile-values") do |directory|
      recorder.write(directory, 4, { "baseline_tests_run" => 1, "reused" => 0 }, { "tests" => { "test" => {} } })
      stats = profile(directory, ".")

      expect(stats.fetch("phases_ms")).to eq(
        "plan" => 2750.0, "instrument" => 250.0, "boot" => 0.0, "baseline" => 0.0, "mutation" => 0.0, "report" => 0.0
      )
      expect(stats.fetch("mutations")).to include(
        "attempted" => 4, "tests_run" => 4, "unknown_test_counts" => 0,
        "latency_ms" => { "p50" => 20, "p95" => 40 }
      )
      expect(stats.fetch("mutations").fetch("attempts").map { |attempt| attempt.fetch("id") }).to eq(%w[a b c d])
      expect(stats.fetch("diagnosis")).to include(
        "attempted" => 1, "tests_run" => 1, "tests_per_mutation" => 1.0,
        "latency_ms" => { "p50" => 50, "p95" => 50 }
      )
    end
  end

  it "writes phase timings and actual mutation test counts without changing the agent report" do
    with_fixture do |directory|
      report = command(directory, "--profile", "--report-dir", "results")
      stats = profile(directory, "results")
      expect(report).to include("schema" => "ripr.agent/v1")
      expect(report.fetch("run").fetch("metrics")).to include("baseline_tests_run" => 2, "reused" => 0)
      expect(stats.fetch("schema")).to eq("ripr.profile/v1")
      expect(stats.fetch("phases_ms").keys).to contain_exactly("plan", "instrument", "boot", "baseline", "mutation", "report")
      expect(stats.fetch("phases_ms").values).to all(be > 0.0)
      expect(stats.fetch("baseline")).to include("tests_run" => 2, "tests_reused" => 0)
      expect(stats.fetch("mutations")).to include("attempted" => 7, "probe_skipped" => 5, "cached" => 0, "tests_run" => 7,
                                                  "tests_per_mutation" => 1.0, "skipped_fraction" => be_within(0.0001).of(5.0 / 12))
      latency = stats.fetch("mutations").fetch("latency_ms")
      expect(latency.fetch("p50")).to be > 0.0
      expect(latency.fetch("p95")).to be >= latency.fetch("p50")
      expect(stats.fetch("mutations").fetch("attempts").map { |item| item.fetch("tests_run") }).to eq([1] * 7)
    end
  end

  it "counts reused baseline tests and cached mutant verdicts separately from new executions" do
    with_fixture do |directory|
      command(directory)
      expect(File).not_to exist(File.join(directory, ".ripr/report/profile.json"))
      command(directory, "--profile")
      stats = profile(directory)
      expect(stats.fetch("baseline")).to include("tests_run" => 0, "tests_reused" => 2, "cache_hit_fraction" => 1.0)
      expect(stats.fetch("mutations")).to include("attempted" => 0, "cached" => 12, "probe_skipped" => 0, "tests_run" => 0,
                                                  "skipped_fraction" => 1.0, "cache_hit_fraction" => 1.0,
                                                  "latency_ms" => { "p50" => nil, "p95" => nil }, "attempts" => [])
    end
  end

  it "counts repeated baseline executions without cache reuse" do
    with_fixture do |directory|
      command(directory)
      report = command(directory, "--profile", "--baseline-runs", "2")

      expect(report.fetch("run").fetch("metrics")).to include("baseline_tests_run" => 4, "baseline_reused" => false)
      expect(profile(directory).fetch("baseline")).to eq("tests_run" => 4, "tests_reused" => 0, "cache_hit_fraction" => 0.0)
    end
  end

  it "profiles dry runs without reporting planned mutants as avoided executions" do
    with_fixture do |directory|
      command(directory, "--profile", "--dry-run")
      stats = profile(directory)
      expect(stats.fetch("phases_ms")).to include("boot" => 0.0, "baseline" => 0.0, "mutation" => 0.0)
      expect(stats.fetch("baseline")).to eq("tests_run" => 0, "tests_reused" => 0, "cache_hit_fraction" => nil)
      expect(stats.fetch("mutations")).to include("selected" => 12, "attempted" => 0, "probe_skipped" => 0,
                                                  "skipped_fraction" => nil, "cache_hit_fraction" => nil)
    end
  end

  it "marks test counts unknown for interrupted mutants and counts completed tests and replays" do
    with_fixture do |directory|
      File.write(File.join(directory, "lib/sample.rb"), <<~RUBY)
        module Sample
          def self.count = 1
          def self.estimate = 1
        end
      RUBY
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"

        class SampleTest < Minitest::Test
          def test_count
            value = Sample.count
            sleep(30) if value.zero?
            assert_equal 1, value
          end

          def test_estimate
            assert_kind_of Integer, Sample.estimate
          end
        end
      RUBY
      report = command(directory, "--profile", "--operators", "integer_literal", "--timeout-base", "1000", "--verify-killed")
      expect(report.fetch("summary")).to include("timeout" => 1, "killed" => 1, "survived" => 2)
      stats = profile(directory)
      mutations = stats.fetch("mutations")
      expect(mutations).to include("attempted" => 4, "unknown_test_counts" => 1, "tests_run" => 3, "tests_per_mutation" => 1.0)
      expect(mutations.fetch("attempts").map { |item| item.fetch("tests_run") }).to contain_exactly(nil, 1, 1, 1)
      expect(stats.fetch("verification")).to include("attempted" => 1, "tests_run" => 1, "unknown_test_counts" => 0)
    end
  end
end
