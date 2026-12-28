# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"
require "ripr/config"
require "ripr/engine/runner"
require "ripr/integration/rails"

RSpec.describe Ripr::Engine::Scheduler do
  it "gives mutation workers time for covered tests, static boot, and Rails database setup" do
    source = "class Sample; LIMIT = 10; def score = 20; end"
    analysis = Ripr::Core::Analyzer.call(source, "lib/sample.rb", operators: ["integer_literal"], static: true)
    mutations = analysis.fetch(:mutants).map { |attributes| Ripr::Engine::Mutant.from_analysis(attributes, invalid: nil) }
    static = mutations.find(&:static)
    dynamic = mutations.find { |mutant| !mutant.static }
    score_test = "SampleTest#test_score"
    baseline = { "tests" => { score_test => { "duration_ms" => 40 }, "SampleTest#test_limit" => { "duration_ms" => 60 } },
                 "probe" => { "reach" => { dynamic.site => [score_test] }, "infect" => {}, "samples" => {},
                              "load_reached" => [static.site] } }
    cache = instance_double(Ripr::Engine::ResultCache, result_for: nil, previous_killer: nil)
    rails = instance_double(Ripr::Integration::Rails, worker_timeout_ms: 30_000)
    budgets = []
    allow(Ripr::Engine::Child).to receive(:batch) do |tasks, timeout:, **|
      budgets << tasks.to_h { |task| [task.fetch("full_id"), timeout.call(task)] }
      tasks.map { |task| [task, { "status" => "timeout" }] }
    end

    [nil, rails].each do |integration|
      config = Ripr::Config.load({ rails: !integration.nil?, static: true, jobs: 1, timeout: { "base_ms" => 120, "factor" => 3.0 } })
      static_run = Ripr::Engine::StaticRun.new(config, ["lib/sample.rb"], boot_ms: 91)
      scheduler = described_class.new(config, baseline, {}, cache, targets: -> { {} }, warnings: [], metrics: {},
                                                                   rails: integration, static_run: static_run)
      scheduler.call([dynamic, static], nil)
    end

    expect(budgets).to eq([{ dynamic.full_id => 240, static.full_id => 602 }, { dynamic.full_id => 720, static.full_id => 1806 },
                           { dynamic.full_id => 30_240, static.full_id => 30_602 },
                           { dynamic.full_id => 90_720, static.full_id => 91_806 }])
  end
end

RSpec.describe "mutations with many tests" do
  # Six tests of growing length reach the method, and only the longest ones detect a mutation.
  def run_project(directory, *options)
    script = "Ripr::Engine::Scheduler.send(:remove_const, :SLICE_MS); Ripr::Engine::Scheduler::SLICE_MS = 60; exit Ripr::CLI.start(ARGV)"
    _, error, status = Open3.capture3(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-r", "ripr/cli",
                                      "-r", "ripr/engine/runner", "-e", script, "--", "--operators", "comparison", "--profile",
                                      "--reporter", "agent", *options, chdir: directory)
    expect(status).to be_success, error
    records = Ripr::Snapshot.new(File.join(directory, ".ripr/snapshot.json")).read.fetch("mutants").values
    profile = JSON.parse(File.read(Dir.glob(File.join(directory, ".ripr/**/profile.json")).first))
    workers = Dir.glob(File.join(directory, "workers/*")).map { |path| File.readlines(path).size }
    FileUtils.rm_f(Dir.glob(File.join(directory, "workers/*")))
    [records.to_h { |record| [record.fetch("subject"), record] }, profile, workers]
  end

  def with_project
    Dir.mktmpdir("ripr-many-tests") do |directory|
      FileUtils.mkdir_p(%w[lib test].map { |path| File.join(directory, path) })
      File.write(File.join(directory, "lib/sample.rb"), <<~RUBY)
        module Sample
          def self.adult?(age) = age >= 18
        end
      RUBY
      tests = Array.new(6) do |index|
        <<~RUBY
          def test_#{index}
            File.write("workers/\#{Process.pid}", "#{index}\\n", mode: "a") if Dir.exist?("workers")
            sleep(#{0.03 * (index + 1)})
            adult = Sample.adult?(18)
            #{'assert adult' if index > 3}
          end
        RUBY
      end
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"

        class SampleTest < Minitest::Test
          #{tests.join}
        end
      RUBY
      yield directory
    end
  end

  it "shares the tests among workers and reports the first test that detects a mutation" do
    with_project do |directory|
      Dir.mkdir(File.join(directory, "workers"))
      records, profile, workers = run_project(directory, "--jobs", "4", "--full")
      expect(records.fetch("Sample.adult?")).to include("status" => "killed", "killed_by" => "SampleTest#test_4")
      expect(profile.dig("mutations", "attempts").map { |attempt| attempt.fetch("tests_run") }).to eq([5])
      expect(workers.max).to be < 5

      records, _, workers = run_project(directory, "--jobs", "1", "--full")
      expect(records.fetch("Sample.adult?")).to include("status" => "killed", "killed_by" => "SampleTest#test_4")
      expect(workers.max).to be >= 5
    end
  end

  it "finds every detecting test and all dependencies across the workers" do
    with_project do |directory|
      records, = run_project(directory, "--jobs", "4", "--full", "--call-graph-reuse", "--kill-matrix")
      record = records.fetch("Sample.adult?")
      expect(record.fetch("killers")).to eq(%w[SampleTest#test_4 SampleTest#test_5])
      expect(record.fetch("dependency_hashes").keys).to contain_exactly(end_with(":adult?"))
    end
  end
end

RSpec.describe "historical mutation test ordering" do
  let(:executable) { File.expand_path("../exe/ripr", __dir__) }
  let(:fast) { "FastTest#test_count" }
  let(:slow) { "SlowTest#test_count" }

  def run_mutations(directory, *arguments)
    output, error, status = Open3.capture3(RbConfig.ruby, executable, "--operators", "integer_literal",
                                           "--reporter", "agent", "--jobs", "1", *arguments, chdir: directory)
    expect(status).to be_success, error
    JSON.parse(output)
  end

  def with_history
    Dir.mktmpdir("ripr-kill-order") do |directory|
      FileUtils.mkdir_p(File.join(directory, "lib"))
      FileUtils.mkdir_p(File.join(directory, "test"))
      File.write(File.join(directory, "lib/sample.rb"), "module Sample; def self.count = 10; end\n")
      File.write(File.join(directory, "test/fast_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"

        Ripr::Integration::Minitest.prepend(Module.new do
          def run(...)
            super.tap do |result|
              result.fetch("tests").each do |id, test|
                test["duration_ms"] = id.start_with?("FastTest#") ? 1 : 100
              end
            end
          end
        end)

        class FastTest < Minitest::Test
          def test_count
            File.open("mutation-order", "a") { |file| file.puts "fast" } if File.exist?("record-order")
            assert_includes [0, 10], Sample.count
          end
        end
      RUBY
      File.write(File.join(directory, "test/slow_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"

        class SlowTest < Minitest::Test
          def test_count
            File.open("mutation-order", "a") { |file| file.puts "slow" } if File.exist?("record-order")
            assert_equal 10, Sample.count
          end
        end
      RUBY
      run_mutations(directory)
      path = File.join(directory, ".ripr/snapshot.json")
      snapshot = JSON.parse(JSON.generate(Ripr::Snapshot.new(path).read))
      mutants = snapshot.fetch("mutants").values
      zero = mutants.find { |record| record["replacement"] == "0" }
      upper = mutants.find { |record| record["replacement"] == "11" }
      expect(zero.fetch("killed_by")).to eq(slow)
      expect(upper.fetch("killed_by")).to eq(fast)
      yield directory, path, snapshot, zero, upper
    end
  end

  it "runs the mutant's previous killing test first even when another test is faster" do
    with_history do |directory, path, snapshot, _zero, mutant|
      tests = snapshot.fetch("baseline").fetch("tests")
      tests.fetch(fast)["duration_ms"] = 100
      tests.fetch(slow)["duration_ms"] = 1
      File.write(path, JSON.generate(snapshot))
      File.write(File.join(directory, "record-order"), "")

      result = run_mutations(directory, "--only", mutant.fetch("id"))
      expect(result.fetch("summary").fetch("killed")).to eq(1)
      expect(result.dig("run", "metrics", "baseline_tests_run")).to eq(0)
      expect(File.readlines(File.join(directory, "mutation-order"), chomp: true).uniq).to eq(["fast"])
      expect(JSON.parse(File.read(path)).dig("mutants", mutant.fetch("full_id"), "killed_by")).to eq(fast)
    end
  end

  it "falls back to the last killing test from another variant at the same site" do
    with_history do |directory, path, snapshot, zero, upper|
      mutant = snapshot.fetch("mutants").values.find { |record| record["replacement"] == "9" }
      zero["recorded_at"] = "2026-11-25T00:01:00Z"
      upper["recorded_at"] = "2026-11-25T00:00:00Z"
      snapshot["mutants"] = { zero.fetch("full_id") => zero, upper.fetch("full_id") => upper }
      tests = snapshot.fetch("baseline").fetch("tests")
      tests.fetch(fast)["duration_ms"] = 1
      tests.fetch(slow)["duration_ms"] = 100
      File.write(path, JSON.generate(snapshot))
      File.write(File.join(directory, "record-order"), "")

      run_mutations(directory, "--only", mutant.fetch("id"))
      expect(File.readlines(File.join(directory, "mutation-order"), chomp: true).uniq).to eq(["slow"])
      expect(JSON.parse(File.read(path)).dig("mutants", mutant.fetch("full_id"), "killed_by")).to eq(slow)
    end
  end

  it "ignores history for a killing test whose file changed" do
    with_history do |directory, path, snapshot, zero, mutant|
      snapshot["mutants"] = { zero.fetch("full_id") => zero }
      File.write(path, JSON.generate(snapshot))
      File.open(File.join(directory, "test/slow_test.rb"), "a") { |file| file.puts "# Change the file fingerprint." }

      run_mutations(directory, "--only", mutant.fetch("id"))
      expect(JSON.parse(File.read(path)).dig("mutants", mutant.fetch("full_id"), "killed_by")).to eq(fast)
    end
  end

  it "ignores malformed kill records and orders tests with equal durations by ID" do
    with_history do |directory, path, snapshot, zero, mutant|
      zero["covering_tests"] = [1]
      snapshot["mutants"] = { zero.fetch("full_id") => zero }
      baseline = snapshot.fetch("baseline")
      baseline.fetch("tests").each_value { |test| test["duration_ms"] = 1 }
      baseline.dig("probe", "reach").fetch(mutant.fetch("site")).reverse!
      File.write(path, JSON.generate(snapshot))
      File.write(File.join(directory, "record-order"), "")

      run_mutations(directory, "--only", mutant.fetch("id"))
      expect(File.readlines(File.join(directory, "mutation-order"), chomp: true).uniq).to eq(["fast"])
    end
  end

  def prepare_diff(directory, snapshot_path, test_file)
    [%w[init -q], %w[add lib test], %w[commit -qm fixture]].each do |arguments|
      _, error, status = Open3.capture3("git", "-c", "user.name=Ripr", "-c", "user.email=ripr@example.test",
                                        *arguments, chdir: directory)
      expect(status).to be_success, error
    end
    source = File.join(directory, "lib/sample.rb")
    test = File.join(directory, test_file)
    File.write(source, "#{File.read(source).chomp} # Changed source.\n")
    File.write(test, File.read(test).sub("def test_count\n", "def test_count # Changed declaration.\n"))
    run_mutations(directory)
    snapshot = JSON.parse(File.read(snapshot_path))
    snapshot.fetch("baseline").fetch("tests").each_value do |metadata|
      metadata["duration_ms"] = metadata.fetch("file") == test_file ? 100 : 1
    end
    snapshot["mutants"] = {}
    File.write(snapshot_path, JSON.generate(snapshot))
  end

  it "runs a changed test declaration first in diff mode when there is no previous killer" do
    with_history do |directory, path, _snapshot, mutant, _upper|
      prepare_diff(directory, path, "test/slow_test.rb")
      result = run_mutations(directory, "--since", "HEAD", "--only", mutant.fetch("id"), "--profile")
      expect(result.fetch("summary").fetch("killed")).to eq(1)
      expect(result.dig("run", "metrics", "baseline_tests_run")).to eq(0)
      snapshot = JSON.parse(File.read(path))
      expect(snapshot.dig("baseline", "tests").keys).to contain_exactly(fast, slow)
      expect(snapshot.dig("mutants", mutant.fetch("full_id"), "killed_by")).to eq(slow)
      profile = JSON.parse(File.read(File.join(directory, ".ripr/report/profile.json")))
      expect(profile.fetch("mutations")).to include("attempted" => 1, "tests_run" => 1)
    end
  end

  it "runs remaining covering tests after a changed test passes in diff mode" do
    with_history do |directory, path, _snapshot, mutant, _upper|
      prepare_diff(directory, path, "test/fast_test.rb")
      result = run_mutations(directory, "--since", "HEAD", "--only", mutant.fetch("id"), "--profile")

      expect(result.fetch("summary").fetch("killed")).to eq(1)
      expect(result.dig("run", "metrics", "baseline_tests_run")).to eq(0)
      saved = JSON.parse(File.read(path))
      expect(saved.dig("mutants", mutant.fetch("full_id"), "killed_by")).to eq(slow)
      profile = JSON.parse(File.read(File.join(directory, ".ripr/report/profile.json")))
      expect(profile.fetch("mutations")).to include("attempted" => 1, "tests_run" => 2)
    end
  end

  it "keeps duration order for code reached during test file loading in diff mode" do
    with_history do |directory, path, _snapshot, _zero, mutant|
      File.open(File.join(directory, "test/fast_test.rb"), "a") { |file| file.puts "Sample.count" }
      prepare_diff(directory, path, "test/slow_test.rb")
      result = run_mutations(directory, "--since", "HEAD", "--only", mutant.fetch("id"), "--profile")

      expect(result.fetch("summary").fetch("killed")).to eq(1)
      record = JSON.parse(File.read(path)).fetch("mutants").fetch(mutant.fetch("full_id"))
      expect(record).to include("load_reached" => true, "killed_by" => fast)
      profile = JSON.parse(File.read(File.join(directory, ".ripr/report/profile.json")))
      expect(profile.fetch("mutations")).to include("attempted" => 1, "tests_run" => 1)
    end
  end

  it "schedules mutations by their covering tests' recorded costs" do
    Dir.mktmpdir("ripr-worker-order") do |directory|
      FileUtils.mkdir_p(%w[lib test].map { |path| File.join(directory, path) })
      File.write(File.join(directory, "lib/sample.rb"), <<~RUBY)
        module Sample
          def self.aaa_slow?(age) = age >= 18
          def self.zzz_fast?(age) = age >= 18
        end
      RUBY
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"

        class SampleTest < Minitest::Test
          def test_slow
            value = Sample.aaa_slow?(18)
            File.open("worker-order", "a") { |file| file.puts "slow" } unless value
            assert value
          end

          def test_fast
            value = Sample.zzz_fast?(18)
            File.open("worker-order", "a") { |file| file.puts "fast" } unless value
            assert value
          end
        end
      RUBY
      command = [RbConfig.ruby, executable, "--jobs", "1", "--operators", "comparison", "--reporter", "agent"]
      _, error, status = Open3.capture3(*command, chdir: directory)
      expect(status).to be_success, error
      path = File.join(directory, ".ripr/snapshot.json")
      snapshot = JSON.parse(File.read(path))
      snapshot.fetch("baseline").fetch("tests").fetch("SampleTest#test_slow")["duration_ms"] = 100
      snapshot.fetch("baseline").fetch("tests").fetch("SampleTest#test_fast")["duration_ms"] = 1
      ids = snapshot.fetch("mutants").values.map { |mutant| mutant.fetch("id") }
      File.write(path, JSON.generate(snapshot))
      File.write(File.join(directory, "worker-order"), "")

      output, error, status = Open3.capture3(*command, "--only", ids.join(","), chdir: directory)
      expect(status).to be_success, error
      expect(JSON.parse(output).dig("run", "metrics", "baseline_tests_run")).to eq(0)
      expect(File.readlines(File.join(directory, "worker-order"), chomp: true)).to eq(%w[fast slow])
    end
  end

  it "runs only infecting tests when a value mutation also has unchanged observations" do
    Dir.mktmpdir("ripr-infecting-tests") do |directory|
      FileUtils.mkdir_p(%w[lib test].map { |path| File.join(directory, path) })
      File.write(File.join(directory, "lib/sample.rb"), "module Sample; def self.adult?(age) = age >= 18; end\n")
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"

        class SampleTest < Minitest::Test
          def test_same
            File.open("mutation-order", "a") { |file| file.puts "same" } if File.exist?("record-order")
            assert Sample.adult?(19)
          end

          def test_boundary
            File.open("mutation-order", "a") { |file| file.puts "boundary" } if File.exist?("record-order")
            assert Sample.adult?(18)
          end
        end
      RUBY
      command = [RbConfig.ruby, executable, "--jobs", "1", "--operators", "comparison", "--reporter", "agent"]
      _, error, status = Open3.capture3(*command, chdir: directory)
      expect(status).to be_success, error
      path = File.join(directory, ".ripr/snapshot.json")
      snapshot = JSON.parse(File.read(path))
      mutant = snapshot.fetch("mutants").values.fetch(0)
      snapshot.fetch("baseline").fetch("tests").fetch("SampleTest#test_same")["duration_ms"] = 1
      snapshot.fetch("baseline").fetch("tests").fetch("SampleTest#test_boundary")["duration_ms"] = 100
      snapshot["mutants"] = {}
      File.write(path, JSON.generate(snapshot))
      File.write(File.join(directory, "record-order"), "")

      output, error, status = Open3.capture3(*command, "--only", mutant.fetch("id"), chdir: directory)
      expect(status).to be_success, error
      expect(JSON.parse(output).fetch("summary")).to include("killed" => 1)
      expect(JSON.parse(output).dig("run", "metrics", "baseline_tests_run")).to eq(0)
      expect(File.readlines(File.join(directory, "mutation-order"), chomp: true).uniq).to eq(["boundary"])
    end
  end
end

RSpec.describe "verification of probe verdicts" do
  let(:executable) { File.expand_path("../exe/ripr", __dir__) }

  %w[minitest rspec].product(%w[dynamic static]).each do |framework, mode|
    it "rejects a #{mode} kill when its #{framework} test is skipped on replay" do
      Dir.mktmpdir("ripr-replay-skip") do |directory|
        FileUtils.mkdir_p(File.join(directory, "lib"))
        definition = if mode == "static"
                       "VALID = 18 >= 18; def self.valid? = VALID"
                     else
                       "def self.valid? = 18 >= 18"
                     end
        File.write(File.join(directory, "lib/sample.rb"), "module Sample; #{definition}; end\n")
        replay = <<~'RUBY'
          File.write("runs", "run\n", mode: "a")
          skip "skipped in replay" if File.readlines("runs").length == 3
        RUBY
        if framework == "minitest"
          FileUtils.mkdir_p(File.join(directory, "test"))
          File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
            require "minitest/autorun"
            require_relative "../lib/sample"
            class SampleTest < Minitest::Test
              def test_boundary
                #{replay}
                assert Sample.valid?
              end
            end
          RUBY
          id = "SampleTest#test_boundary"
        else
          FileUtils.mkdir_p(File.join(directory, "spec"))
          File.write(File.join(directory, "spec/sample_spec.rb"), <<~RUBY)
            require_relative "../lib/sample"
            RSpec.describe "boundary" do
              it "accepts the boundary" do
                #{replay}
                expect(Sample.valid?).to be(true)
              end
            end
          RUBY
          id = "./spec/sample_spec.rb[1:1]"
        end

        flags = %w[--jobs 1 --operators comparison --reporter agent --verify-killed --timeout-base 5000]
        flags << "--static" if mode == "static"
        output, error, status = Open3.capture3(RbConfig.ruby, executable, "--framework", framework, *flags, chdir: directory)
        expect(status).to be_success, error
        expect(File.readlines(File.join(directory, "runs"), chomp: true)).to eq(%w[run run run])
        expect(JSON.parse(output).fetch("summary")).to include("killed" => 0, "error" => 1)
        record = JSON.parse(File.read(File.join(directory, ".ripr/snapshot.json"))).fetch("mutants").values.fetch(0)
        expect(record).to include("status" => "error", "killed_by" => nil, "error" => a_string_including(id, "did not pass"))
        expect(error).to include(record.fetch("error"))
      end
    end
  end

  it "reports an original replay crash or timeout without keeping the mutant's killing test" do
    Dir.mktmpdir("ripr-replay-failure") do |directory|
      FileUtils.mkdir_p(%w[lib test].map { |path| File.join(directory, path) })
      File.write(File.join(directory, "lib/sample.rb"), <<~RUBY)
        module Sample
          def self.crash?(age) = age >= 18
          def self.timeout?(age) = age >= 18
          def self.slow?(age) = age >= 18
        end
      RUBY
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"

        class SampleTest < Minitest::Test
          def test_crash
            File.open("crash-runs", "a") { |file| file.puts "run" }
            exit! 23 if File.readlines("crash-runs").size == 3
            assert Sample.crash?(18)
          end

          def test_timeout
            File.open("timeout-runs", "a") { |file| file.puts "run" }
            sleep 30 if File.readlines("timeout-runs").size >= 3
            assert Sample.timeout?(18)
          end

          def test_slow_once
            File.open("slow-runs", "a") { |file| file.puts "run" }
            sleep 30 if File.readlines("slow-runs").size == 3
            assert Sample.slow?(18)
          end
        end
      RUBY

      output, error, status = Open3.capture3(RbConfig.ruby, executable, "--jobs", "1", "--operators", "comparison",
                                             "--reporter", "agent", "--verify-killed", "--timeout-base", "500", chdir: directory)
      expect(status).to be_success, error
      expect(JSON.parse(output).fetch("summary")).to include("error" => 2, "killed" => 1, "timeout" => 0)
      snapshot = JSON.parse(File.read(File.join(directory, ".ripr/snapshot.json")))
      results = snapshot.fetch("mutants").values.to_h { |mutant| [mutant.fetch("subject"), mutant] }
      details = { "Sample.crash?" => "child exited without a valid result", "Sample.timeout?" => "timeout" }
      details.each do |subject, detail|
        result = results.fetch(subject)
        message = "could not verify kill #{result.fetch('id')} on original code (#{detail})"
        expect(result).to include("status" => "error", "killed_by" => nil, "error" => message)
        expect(result.keys).not_to include("test_ids", "verification_status")
        expect(error).to include(message)
      end
      expect(results.fetch("Sample.slow?")).to include("status" => "killed")
      { "crash" => 3, "timeout" => 4, "slow" => 4 }.each do |name, runs|
        expect(File.readlines(File.join(directory, "#{name}-runs")).size).to eq(runs)
      end
    end
  end

  it "preserves a crashed worker's error without replaying it as a killed mutation" do
    Dir.mktmpdir("ripr-worker-verdict") do |directory|
      FileUtils.mkdir_p(%w[lib test].map { |path| File.join(directory, path) })
      File.write(File.join(directory, "lib/sample.rb"), <<~RUBY)
        module Sample
          def self.crash?(age) = age >= 18
          def self.boundary?(age) = age >= 18
        end
      RUBY
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"

        class SampleTest < Minitest::Test
          def test_crash
            File.open("crash-tests", "a") { |file| file.puts "run" }
            exit! 23 unless Sample.crash?(18)
            assert true
          end

          def test_boundary
            assert Sample.boundary?(18)
          end
        end
      RUBY

      output, error, status = Open3.capture3(RbConfig.ruby, executable, "--jobs", "1", "--operators", "comparison",
                                             "--reporter", "agent", "--verify-killed", chdir: directory)
      expect(status).to be_success, error
      expect(JSON.parse(output).fetch("summary")).to include("error" => 1, "killed" => 1)
      snapshot = JSON.parse(File.read(File.join(directory, ".ripr/snapshot.json")))
      results = snapshot.fetch("mutants").values.to_h { |mutant| [mutant.fetch("subject"), mutant] }
      expect(results.fetch("Sample.crash?")).to include(
        "status" => "error", "killed_by" => nil, "error" => "child exited without a valid result"
      )
      expect(results.fetch("Sample.boundary?")).to include(
        "status" => "killed", "killed_by" => "SampleTest#test_boundary", "error" => nil
      )
      expect(File.readlines(File.join(directory, "crash-tests"), chomp: true)).to eq(%w[run run])
      expect(error).not_to include("could not verify kill")
    end
  end

  [
    %w[minitest dynamic skipped],
    %w[minitest dynamic unreached],
    %w[rspec graph skipped],
    %w[rspec graph unreached],
    %w[minitest static skipped],
    %w[minitest static unreached],
    %w[minitest static passed],
    %w[minitest return unreached],
    %w[minitest return passed],
    %w[minitest dynamic crashed]
  ].each do |framework, mode, outcome|
    it "checks #{framework} #{mode} non-infection verification for #{outcome} tests" do
      Dir.mktmpdir("ripr-probe-replay") do |directory|
        FileUtils.mkdir_p(File.join(directory, "lib"))
        static = mode == "static"
        definition = case mode
                     when "static" then "BOUNDARY = 19 >= 18"
                     when "return" then "def self.boundary? = [].first"
                     else "def self.boundary? = 19 >= 18"
                     end
        File.write(File.join(directory, "lib/sample.rb"), "module Sample; #{definition}; end\n")
        pass_without_reach = framework == "minitest" ? "return assert(true)" : "next expect(true).to be(true)"
        replay = case outcome
                 when "skipped" then 'skip "skipped in replay" if File.exist?("baseline-ran")'
                 when "crashed" then 'exit! 23 if File.exist?("baseline-ran")'
                 when "unreached" then %(#{pass_without_reach} if File.exist?("baseline-ran"))
                 end
        setup = <<~RUBY
          #{replay}
          File.write("baseline-ran", "yes")
          require_relative "../lib/sample"
        RUBY
        if framework == "minitest"
          assertion = case mode
                      when "static" then "assert Sample::BOUNDARY"
                      when "return" then "assert_nil Sample.boundary?"
                      else "assert Sample.boundary?"
                      end
          second_test = <<~RUBY if mode == "dynamic" && outcome == "unreached"
            def test_still_reaches
              require_relative "../lib/sample"
              assert Sample.boundary?
            end
          RUBY
          FileUtils.mkdir_p(File.join(directory, "test"))
          File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
            require "minitest/autorun"
            class SampleTest < Minitest::Test
              def test_boundary
                #{setup}
                #{assertion}
              end
              #{second_test}
            end
          RUBY
          id = "SampleTest#test_boundary"
        else
          FileUtils.mkdir_p(File.join(directory, "spec"))
          File.write(File.join(directory, "spec/sample_spec.rb"), <<~RUBY)
            RSpec.describe "boundary" do
              it "accepts a value beyond the boundary" do
                #{setup}
                expect(Sample.boundary?).to be(true)
              end
            end
          RUBY
          id = "./spec/sample_spec.rb[1:1]"
        end

        operator = mode == "return" ? "return_nil" : "comparison"
        flags = %w[--jobs 1 --reporter agent --verify-not-infected --timeout-base 5000] + ["--operators", operator]
        flags << "--static" if static
        flags << "--call-graph-reuse" if mode == "graph"
        output, error, status = Open3.capture3(RbConfig.ruby, executable, "--framework", framework, *flags, chdir: directory)
        expect(status).to be_success, error
        record = JSON.parse(File.read(File.join(directory, ".ripr/snapshot.json"))).fetch("mutants").values.fetch(0)
        expect(record.fetch("graph_context")).to be_a(String) if mode == "graph"
        expect(JSON.parse(output).fetch("summary")).to include("killed" => 0, "error" => outcome == "passed" ? 0 : 1)
        if outcome == "passed"
          expect(record).to include("status" => "not_infected", "verified" => true)
          expect(record.fetch("static")).to be(true) if static
        else
          expect(record).to include("status" => "error", "killed_by" => nil)
          expect(record).not_to have_key("verified")
          if outcome == "crashed"
            expect(record.fetch("error")).to eq("child exited without a valid result")
          else
            message = outcome == "skipped" ? "did not pass" : "did not reach the mutation"
            expect(record.fetch("error")).to include(id, message)
            expect(error).to include("verification discrepancy #{record.fetch('id')}:", record.fetch("error"))
          end
        end
      end
    end
  end

  %w[dynamic static].each do |mode|
    it "reports replay reach absent from the #{mode} baseline" do
      Dir.mktmpdir("ripr-verify-reached") do |directory|
        FileUtils.mkdir_p(File.join(directory, "lib"))
        FileUtils.mkdir_p(File.join(directory, "test"))
        static = mode == "static"
        source = static ? "module Sample; ENABLED = true; end\n" : "module Sample; def self.enabled? = true; end\n"
        File.write(File.join(directory, "lib/sample.rb"), source)
        variants = Ripr::Core::Analyzer.call(source, "lib/sample.rb", operators: ["boolean_literal"], static: static).fetch(:mutants)
        mutation = variants.fetch(0)
        if static
          File.write(File.join(directory, "boot.rb"), <<~RUBY)
            if File.exist?("baseline-ran")
              require_relative "lib/sample"
              File.write("replay-value", Sample::ENABLED.to_s)
            end
          RUBY
        end
        test_replay = <<~RUBY unless static
          if File.exist?("baseline-ran")
            require_relative "../lib/sample"
            File.write("replay-value", Sample.enabled?.to_s)
          end
        RUBY
        File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
          require "minitest/autorun"
          class SampleTest < Minitest::Test
            def test_enabled
              #{test_replay}
              File.write("baseline-ran", "yes")
              assert true
            end
          end
        RUBY

        flags = %w[--jobs 1 --operators boolean_literal --reporter agent --timeout-base 5000]
        flags.push("--static", "--boot", "boot.rb") if static
        output, error, status = Open3.capture3(RbConfig.ruby, executable, *flags, "--only", mutation.fetch(:id), chdir: directory)
        expect(status).to be_success, error
        expect(File.read(File.join(directory, "replay-value"))).to eq("false")
        expect(JSON.parse(output).fetch("summary")).to include("not_reached" => 0, "killed" => 0, "error" => 1)
        record = Ripr::Snapshot.new(File.join(directory, ".ripr/snapshot.json")).read.fetch("mutants").values.fetch(0)
        expect(record).to include("status" => "error", "covering_tests" => [], "killed_by" => nil)
        expect(record).not_to have_key("verified")
        detail = static ? "the mutation ran outside a test" : "SampleTest#test_enabled reached the mutation"
        expect(error).to include("verification discrepancy #{mutation.fetch(:id)}:", detail)
      end
    end
  end

  it "keeps not_reached when an unrelated test fails in the replay" do
    Dir.mktmpdir("ripr-verify-unrelated") do |directory|
      %w[lib test].each { |name| FileUtils.mkdir_p(File.join(directory, name)) }
      File.write(File.join(directory, "lib/sample.rb"), "module Sample\n  def self.used = 1\n  def self.unused(x) = x > 1\nend\n")
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"
        class SampleTest < Minitest::Test
          def test_used
            File.write("runs", "run\n", mode: "a")
            assert_operator File.readlines("runs").size, :<, 2, "x" * 30_000
            assert_equal 1, Sample.used
          end
        end
      RUBY
      ripr = lambda do |*flags|
        FileUtils.rm_rf(File.join(directory, ".ripr"))
        File.write(File.join(directory, "runs"), "")
        output, error, status = Open3.capture3(RbConfig.ruby, executable, "--jobs", "1", "--reporter", "agent", *flags, chdir: directory)
        expect(status).to be_success, error
        [JSON.parse(output), error]
      end
      report, = ripr.call("--full", "--operators", "comparison")
      id = report.fetch("gaps").first.fetch("id")
      report, error = ripr.call("--operators", "comparison", "--only", id)
      expect(report.fetch("summary")).to include("not_reached" => 1, "error" => 0, "killed" => 0)
      expect(error).to include("could not verify #{id}: SampleTest#test_used failed without reaching the mutation")

      report, = ripr.call("--full", "--operators", "return_nil")
      expect(report.fetch("summary")).to include("not_reached" => 1)
      File.write(File.join(directory, "runs"), "")
      arguments = %w[--jobs 1 --reporter text --full --operators return_nil,integer_literal --verify-killed]
      output, error, = Open3.capture3(RbConfig.ruby, executable, *arguments, chdir: directory)
      expect(output.force_encoding(Encoding::UTF_8)).to match(/not infected\) · Error [1-9]\d* · Score/)
      expect(error.lines.map(&:size).max).to be < 500
      expect(error).to include("could not verify kill")
    end
  end

  it "reports a failed replay before any mutation reach without counting a kill" do
    Dir.mktmpdir("ripr-verify-failure-without-reach") do |directory|
      FileUtils.mkdir_p(File.join(directory, "lib"))
      FileUtils.mkdir_p(File.join(directory, "test"))
      File.write(File.join(directory, "lib/sample.rb"), "module Sample; def self.adult? = 19 >= 18; end\n")
      File.write(File.join(directory, "test/sample_test.rb"), <<~'RUBY')
        require "minitest/autorun"
        require_relative "../lib/sample"
        class SampleTest < Minitest::Test
          def test_adult
            File.write("runs", "run\n", mode: "a")
            raise Minitest::Assertion, ENV.fetch("REPLAY_FAILURE_MESSAGE") if File.readlines("runs").size > 1
            assert Sample.adult?
          end
        end
      RUBY

      flags = %w[--full --jobs 1 --operators comparison --reporter agent --verify-not-infected]
      ["failed before reach", ""].product([[], ["--verify-killed"]]).each do |message, options|
        File.write(File.join(directory, "runs"), "")
        environment = { "REPLAY_FAILURE_MESSAGE" => message }
        output, error, status = Open3.capture3(environment, RbConfig.ruby, executable, *flags, *options, chdir: directory)
        expect(status).to be_success, error
        expect(JSON.parse(output).fetch("summary")).to include("killed" => 0, "error" => 1)
        record = JSON.parse(File.read(File.join(directory, ".ripr/snapshot.json"))).fetch("mutants").values.fetch(0)
        expect(record).to include("status" => "error", "killed_by" => nil)
        expect(record).not_to have_key("verified")
        detail = "verification discrepancy #{record.fetch('id')}: SampleTest#test_adult failed before the mutation ran"
        detail += " (#{message})" unless message.empty?
        expect(record.fetch("error")).to eq(detail)
        expect(error).to include(detail)
        expect(File.readlines(File.join(directory, "runs"), chomp: true)).to eq(%w[run run])
      end
    end
  end

  %w[dynamic static].each do |mode|
    it "requires #{mode} mutation reach before replaying an apparent kill on original code" do
      Dir.mktmpdir("ripr-verify-kill-reach") do |directory|
        FileUtils.mkdir_p(File.join(directory, "lib"))
        FileUtils.mkdir_p(File.join(directory, "test"))
        static = mode == "static"
        definition = static ? "ADULT = 18 >= 18" : "def self.adult? = 18 >= 18"
        read = static ? "Sample::ADULT" : "Sample.adult?"
        File.write(File.join(directory, "lib/sample.rb"), "module Sample; #{definition}; end\n")
        File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
          require "minitest/autorun"
          class SampleTest < Minitest::Test
            def test_adult
              File.write("runs", "run\\n", mode: "a")
              flunk "failed before reach" if File.readlines("runs").size == 2
              require_relative "../lib/sample"
              assert #{read}
            end
          end
        RUBY

        flags = %w[--jobs 1 --operators comparison --reporter agent --verify-killed --timeout-base 5000]
        flags << "--static" if static
        output, error, status = Open3.capture3(RbConfig.ruby, executable, *flags, chdir: directory)
        expect(status).to be_success, error
        expect(JSON.parse(output).fetch("summary")).to include("killed" => 0, "error" => 1)
        record = JSON.parse(File.read(File.join(directory, ".ripr/snapshot.json"))).fetch("mutants").values.fetch(0)
        expect(record).to include("status" => "error", "killed_by" => nil)
        expect(record).not_to have_key("verified")
        expect(error).to include("could not verify kill #{record.fetch('id')}:", "SampleTest#test_adult failed before the mutation ran")
        expect(File.readlines(File.join(directory, "runs"), chomp: true)).to eq(%w[run run])
      end
    end
  end

  it "keeps verified non-infection and reports a discrepancy when replay kills a mutant" do
    Dir.mktmpdir("ripr-verify-probe") do |directory|
      FileUtils.mkdir_p(File.join(directory, "lib"))
      FileUtils.mkdir_p(File.join(directory, "test"))
      File.write(File.join(directory, "lib/sample.rb"), <<~RUBY)
        module Sample
          def self.stable?(age) = age >= 18
          def self.stateful?(age) = age >= 18
          def self.uncovered?(age) = age >= 18
        end
      RUBY
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"

        class SampleTest < Minitest::Test
          def test_stable
            assert Sample.stable?(19)
          end

          def test_stateful
            age = File.exist?("external-state") ? 18 : 19
            File.write("external-state", "baseline ran")
            assert Sample.stateful?(age)
          end
        end
      RUBY

      command = [RbConfig.ruby, executable, "--jobs", "1", "--operators", "comparison", "--reporter", "agent", "--profile"]
      output, error, status = Open3.capture3(*command, "--verify-not-infected", chdir: directory)
      expect(status).to be_success, error
      expect(JSON.parse(output).fetch("summary")).to include("not_infected" => 1, "not_reached" => 1, "killed" => 1)
      snapshot = JSON.parse(File.read(File.join(directory, ".ripr/snapshot.json")))
      mutations = snapshot.fetch("mutants").values.to_h { |mutant| [mutant.fetch("subject"), mutant] }
      expect(mutations.fetch("Sample.stable?")).to include("status" => "not_infected", "verified" => true)
      uncovered = mutations.fetch("Sample.uncovered?")
      expect(uncovered).to include("status" => "not_reached")
      expect(uncovered).not_to have_key("verified")
      killed = mutations.fetch("Sample.stateful?")
      expect(killed).to include("status" => "killed", "verified" => true, "killed_by" => "SampleTest#test_stateful")
      expect(error.lines.grep(/verification discrepancy/).map(&:chomp)).to eq(
        ["ripr: verification discrepancy #{killed.fetch('id')}: expected not_infected, got killed"]
      )

      profile_path = File.join(directory, ".ripr/report/profile.json")
      profile = JSON.parse(File.read(profile_path)).fetch("mutations")
      attempts = profile.fetch("attempts").map { |attempt| attempt.values_at("id", "tests_run") }
      expect(attempts).to contain_exactly([mutations.fetch("Sample.stable?").fetch("id"), 1], [killed.fetch("id"), 1])

      File.unlink(File.join(directory, "external-state"))
      output, error, status = Open3.capture3(*command, "--verify-not-infected", chdir: directory)
      expect(status).to be_success, error
      report = JSON.parse(output)
      expect(report.dig("run", "metrics")).to include("baseline_tests_run" => 0)
      expect(report.fetch("summary")).to include("not_infected" => 2, "not_reached" => 1, "killed" => 0)
      expect(JSON.parse(File.read(profile_path)).dig("mutations", "attempted")).to eq(2)

      output, error, status = Open3.capture3(*command, "--only", uncovered.fetch("id"), chdir: directory)
      expect(status).to be_success, error
      expect(JSON.parse(output).fetch("summary")).to include("not_reached" => 1, "error" => 0)
      profile = JSON.parse(File.read(profile_path)).fetch("mutations")
      expect(profile).to include("attempted" => 1, "tests_run" => 2)
    end
  end
end
