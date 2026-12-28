# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"
require "tmpdir"
require "ripr/snapshot"

RSpec.describe "Baseline split across workers" do
  let(:executable) { File.expand_path("../exe/ripr", __dir__) }

  def with_project(test_source)
    Dir.mktmpdir("ripr-split-baseline") do |directory|
      Dir.mkdir(File.join(directory, "lib"))
      Dir.mkdir(File.join(directory, "test"))
      File.write(File.join(directory, "lib/sample.rb"), <<~RUBY)
        module Sample
          def self.adult?(age) = age >= 18
          def self.greeting(name) = name == "" ? "hello" : name
        end
      RUBY
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require "sample"
        #{test_source}
      RUBY
      yield directory
    end
  end

  def run_ripr(directory, *arguments, full: true)
    arguments = ["--full", *arguments] if full
    Open3.capture3(RbConfig.ruby, executable, "--operators", "comparison", "--reporter", "agent-v2", *arguments, chdir: directory)
  end

  def probe(directory)
    JSON.parse(File.read(File.join(directory, ".ripr/snapshot.json"))).fetch("baseline").fetch("probe")
  end

  it "observes the same reach, infection, and samples as a run in one process" do
    with_project(<<~RUBY) do |directory|
      class SampleTest < Minitest::Test
        6.times do |index|
          define_method("test_age_\#{index}") do
            File.write("processes", "\#{Process.pid}\\n", mode: "a")
            assert_equal index >= 2, Sample.adult?(16 + index)
          end
          define_method("test_name_\#{index}") { assert Sample.greeting("n\#{index}") }
        end
      end
    RUBY
      observations = %w[1 3].map do |jobs|
        File.write(File.join(directory, "processes"), "")
        output, error, status = run_ripr(directory, "--jobs", jobs)
        expect(status).to be_success, error
        expect(error).to be_empty
        processes = File.readlines(File.join(directory, "processes"), chomp: true).first(6).uniq
        [processes.length, JSON.parse(output).fetch("summary"), probe(directory)]
      end

      serial, split = observations
      expect(serial.first).to eq(1)
      expect(split.first).to be > 1
      expect(split.drop(1)).to eq(serial.drop(1))
    end
  end

  it "runs tests that need each other in one process and says so" do
    with_project(<<~RUBY) do |directory|
      class SampleTest < Minitest::Test
        def test_a_prepares = assert($prepared = Sample.adult?(18))
        def test_b_depends = assert($prepared)
      end
    RUBY
      output, error, status = run_ripr(directory, "--jobs", "2")
      expect(status).to be_success, error
      expect(error).to include("ripr: baseline tests failed when split across workers and passed in one process",
                               "SampleTest#test_b_depends: Expected nil to be truthy.")
      expect(JSON.parse(output).fetch("summary")).to include("killed" => 1)
    end
  end

  it "repeats only the tests around an unstable test and names it" do
    with_project(<<~RUBY) do |directory|
      class SampleTest < Minitest::Test
        20.times do |index|
          define_method(format("test_%02d", index)) do
            File.write("runs", "\#{index}\\n", mode: "a")
            assert Sample.adult?(18)
            assert_operator File.readlines("runs", chomp: true).count("7"), :>, 1, "unstable" if index == 7
          end
        end
      end
    RUBY
      output, error, status = run_ripr(directory, "--jobs", "2")
      expect(status).to be_success, error
      expect(error).to include("ripr: baseline tests failed and passed when repeated", "SampleTest#test_07: unstable")
      runs = File.readlines(File.join(directory, "runs"), chomp: true).first(25).tally
      expect(runs.values.tally).to eq(1 => 15, 2 => 5)
      expect(runs.fetch("7")).to eq(2)
      expect(JSON.parse(output).dig("run", "metrics")).to include("baseline_tests_run" => 20)
    end
  end

  it "does not count the failure of an unstable test as a detected mutation" do
    with_project(<<~RUBY) do |directory|
      class SampleTest < Minitest::Test
        def test_name = assert_equal("hello", Sample.greeting(""))
        def test_unstable
          Sample.adult?(18)
          File.write("runs", "x", mode: "a")
          refute_includes File.read("failures").split.map(&:to_i), File.size("runs"), "unstable"
        end
        def test_other = assert(Sample.greeting("name"))
      end
    RUBY
      statuses = lambda do |failures, full: true|
        File.write(File.join(directory, "runs"), "")
        File.write(File.join(directory, "failures"), failures)
        _, error, status = run_ripr(directory, "--jobs", "2", full: full)
        expect(status).to be_success, error
        snapshot = JSON.parse(File.read(File.join(directory, ".ripr/snapshot.json")))
        snapshot.fetch("mutants").values.to_h { |mutant| [mutant.fetch("subject"), mutant.fetch("status")] }
      end
      expect(statuses.call("1 3")).to eq("Sample.adult?" => "not_revealed", "Sample.greeting" => "killed")
      expect(statuses.call("1 3 4 5")).to include("Sample.adult?" => "killed")
      expect(statuses.call("2 3")).to include("Sample.adult?" => "not_revealed")
      # The second run saved a detection, and this run reuses the baseline. It fails once and then passes.
      expect(statuses.call("1", full: false)).to include("Sample.adult?" => "not_revealed")
    end
  end

  it "does not count a collision between workers as a detected mutation" do
    with_project(<<~RUBY) do |directory|
      class SampleTest < Minitest::Test
        def test_name = assert_equal("hello", Sample.greeting(""))
        def test_shared_file
          Sample.adult?(18)
          File.write("runs", "x", mode: "a")
          File.open("runs", File::CREAT | File::EXCL | File::WRONLY) if File.size("runs") == 2
        end
        def test_missing_file = File.read(Sample.greeting("") == "hello" ? "runs" : "missing")
      end
    RUBY
      File.write(File.join(directory, "runs"), "")
      _, error, status = run_ripr(directory, "--jobs", "1")
      expect(status).to be_success, error
      snapshot = JSON.parse(File.read(File.join(directory, ".ripr/snapshot.json")))
      expect(snapshot.fetch("mutants").values.to_h { |mutant| [mutant.fetch("subject"), mutant.fetch("status")] })
        .to eq("Sample.adult?" => "not_revealed", "Sample.greeting" => "killed")
    end
  end

  it "does not count tests that collide in each parallel run as detected mutations" do
    with_project(<<~RUBY) do |directory|
      class SampleTest < Minitest::Test
        def test_shared_database
          6.times { |index| Sample.public_send("check\#{index}", 18) }
          begin
            Dir.mkdir("row")
          rescue SystemCallError
            raise "duplicate key value violates unique constraint"
          end
          sleep 0.3
          Dir.rmdir("row")
        end
      end
    RUBY
      methods = Array.new(6) { |index| "def self.check#{index}(age) = age >= 18" }
      File.write(File.join(directory, "lib/sample.rb"), "module Sample\n#{methods.join("\n")}\nend\n")
      _, error, status = run_ripr(directory, "--jobs", "6")
      expect(status).to be_success, error
      records = Ripr::Snapshot.new(File.join(directory, ".ripr/snapshot.json")).read.fetch("mutants").values
      expect(records.map { |record| record.fetch("status") }).to all(eq("not_detected").or(eq("not_revealed")))
    end
  end

  it "reports an error instead of a detection when a test fails from then on without a mutation" do
    with_project(<<~RUBY) do |directory|
      class SampleTest < Minitest::Test
        def test_name = assert_equal("hello", Sample.greeting(""))
        def test_left_data
          Sample.adult?(18)
          File.write("runs", "x", mode: "a")
          raise "duplicate key value violates unique constraint" if File.size("runs") > 1
        end
      end
    RUBY
      File.write(File.join(directory, "runs"), "")
      _, error, status = run_ripr(directory, "--jobs", "2")
      expect(status).to be_success, error
      records = Ripr::Snapshot.new(File.join(directory, ".ripr/snapshot.json")).read.fetch("mutants").values
      expect(records.to_h { |record| [record.fetch("subject"), record.fetch("status")] })
        .to eq("Sample.adult?" => "error", "Sample.greeting" => "killed")
      expect(records.filter_map { |record| record["error"] })
        .to contain_exactly(start_with("SampleTest#test_left_data also fails alone without the mutation"))
    end
  end

  it "reports a failing test from the run in one process" do
    with_project(<<~RUBY) do |directory|
      class SampleTest < Minitest::Test
        def test_adult = assert(Sample.adult?(18))
        def test_wrong = assert(Sample.adult?(17), "seventeen is not adult")
      end
    RUBY
      _, error, status = run_ripr(directory, "--jobs", "2")
      expect(status.exitstatus).to eq(4)
      expect(error).to include("baseline failed: SampleTest#test_wrong: seventeen is not adult")
      expect(error).to include("If these tests pass without ripr, they may share files or ports.", "try --jobs 1")
      expect(error).not_to include("split across workers")
    end
  end

  it "limits the reported failures and tells how to skip a test" do
    with_project(<<~RUBY) do |directory|
      class SampleTest < Minitest::Test
        12.times { |index| define_method(format("test_%02d", index)) { assert(Sample.adult?(17), "wrong") } }
      end
    RUBY
      _, error, status = run_ripr(directory, "--jobs", "1")
      expect(status.exitstatus).to eq(4)
      expect(error.lines.grep(/SampleTest#/).length).to eq(10)
      expect(error).to end_with(<<~TEXT)
        SampleTest#test_09: wrong
        and 2 more
        If a test only fails in ripr, skip it with: skip "reason" if defined?(Ripr)
        To continue without all failing tests, use --skip-failing-tests
      TEXT
    end
  end

  it "continues without failing tests on request and reports them in every run" do
    with_project(<<~RUBY) do |directory|
      class SampleTest < Minitest::Test
        def test_adult = assert(Sample.adult?(18))
        def test_name = assert_equal("hello", Sample.greeting(""))
        def test_wrong = assert(Sample.adult?(17), "wrong")
        def test_broken = raise("broken")
      end
    RUBY
      [[2, 0], [0, 2]].each do |tests_run, reused|
        output, error, status = Open3.capture3(RbConfig.ruby, executable, "--skip-failing-tests", "--operators", "comparison",
                                               "--reporter", "agent-v2", chdir: directory)
        expect(status).to be_success, error
        expect(error).to include("skipped 2 tests that fail in the baseline: SampleTest#test_broken, SampleTest#test_wrong")
        expect(JSON.parse(output).dig("run", "metrics")).to include("baseline_tests_run" => tests_run, "reused" => reused)
      end
      _, error, status = run_ripr(directory)
      expect(status.exitstatus).to eq(4)
      expect(error).to include("baseline failed: ", "SampleTest#test_wrong: wrong")
    end
  end

  it "fails when no test passes even if failing tests may be skipped" do
    with_project("class SampleTest < Minitest::Test; def test_wrong = assert(Sample.adult?(17), 'wrong'); end") do |directory|
      _, error, status = run_ripr(directory, "--skip-failing-tests")
      expect(status.exitstatus).to eq(4)
      expect(error).to include("baseline failed: SampleTest#test_wrong: wrong")
    end
  end

  it "stops at a timeout without repeating the tests in one process" do
    with_project(<<~RUBY) do |directory|
      Process.singleton_class.prepend(Module.new do
        def clock_gettime(clock, ...)
          time = super
          clock == Process::CLOCK_MONOTONIC ? time * 2000 : time
        end
      end)

      class SampleTest < Minitest::Test
        def test_adult = assert(Sample.adult?(18))
        def test_slow
          File.write("runs", "slow\n", mode: "a")
          sleep 5
        end
      end
    RUBY
      _, error, status = run_ripr(directory, "--jobs", "2")
      expect(status.exitstatus).to eq(4)
      expect(error).to include("baseline failed: timeout after 600 seconds; allow more time with --timeout-base MS")
      expect(File.readlines(File.join(directory, "runs")).size).to eq(1)
    end
  end
end
