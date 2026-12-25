# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"
require "tmpdir"

RSpec.describe "Mutation timeouts" do
  let(:executable) { File.expand_path("../exe/ripr", __dir__) }

  def run_ripr(source, tests, *arguments)
    Dir.mktmpdir("ripr-timeout") do |directory|
      Dir.mkdir(File.join(directory, "lib"))
      Dir.mkdir(File.join(directory, "test"))
      File.write(File.join(directory, "lib/sample.rb"), source)
      File.write(File.join(directory, "test/sample_test.rb"), "require \"minitest/autorun\"\nrequire \"sample\"\n#{tests}")
      output, error, status = Open3.capture3(RbConfig.ruby, executable, "--full", "--jobs", "1", "--profile", "--reporter", "agent-v2",
                                             *arguments, chdir: directory)
      expect(status).to be_success, error
      [JSON.parse(output), JSON.parse(File.read(File.join(directory, ".ripr/report/profile.json")))]
    end
  end

  it "stops an endless loop without waiting for the deadline when the mutation is outside the loop" do
    report, profile = run_ripr(<<~RUBY, <<~TESTS, "--operators", "statement_removal,comparison", "--timeout-base", "120000")
      module Sample
        def self.sum(numbers)
          total = 0
          last = numbers.size - 1
          (0..last).each { |index| total += numbers[index].to_i if index >= 0 }
          total
        end
      end
    RUBY
      class SampleTest < Minitest::Test
        def test_sum = assert_equal(6, Sample.sum([1, 2, 3]))
      end
    TESTS

    expect(report.fetch("summary")).to include("timeout" => 1, "error" => 0)
    expect(profile.fetch("mutations").fetch("attempts").map { |attempt| attempt.fetch("duration_ms") }).to all(be < 60_000)
    expect(profile.fetch("verification").fetch("attempted")).to eq(0)
  end

  it "does not take work that only the first test pays for as an endless loop" do
    report, = run_ripr(<<~RUBY, <<~TESTS, "--operators", "comparison", "--timeout-base", "120000")
      module Sample
        def self.table = @table ||= (1..120_000).select { |number| number > 0 }
        def self.first?(value) = table.include?(value) && value > 5
        def self.second?(value) = table.include?(value) && value > 5
      end
    RUBY
      class SampleTest < Minitest::Test
        def test_first = refute_nil(Sample.first?(5))
        def test_second = refute_nil(Sample.second?(5))
      end
    TESTS

    expect(report.fetch("summary")).to include("timeout" => 0, "killed" => 0, "survived" => 3)
  end

  it "stops repeating an endless loop once it does far more work than the baseline" do
    _, profile = run_ripr(<<~RUBY, <<~TESTS, "--operators", "comparison,arithmetic", "--timeout-base", "1000")
      module Sample
        def self.table = (1..1_000_000).count { |number| number > 0 }
        def self.countdown(value)
          value = value - 1 while value > 0
          value
        end
      end
    RUBY
      class SampleTest < Minitest::Test
        def test_table = assert_equal(1_000_000, Sample.table)
        def test_countdown = assert_equal(0, Sample.countdown(3))
      end
    TESTS

    expect(profile.fetch("verification").fetch("attempts").map { |attempt| attempt.fetch("duration_ms") }).to match([be < 2_500])
  end

  it "does not count a run that finishes within a longer deadline as detected" do
    report, profile = run_ripr(<<~RUBY, <<~TESTS, "--operators", "comparison", "--timeout-base", "1000")
      module Sample
        def self.adult?(age) = age >= 18
      end
    RUBY
      class SampleTest < Minitest::Test
        def test_adult
          File.write("runs", "run\\n", mode: "a")
          sleep 10 if File.readlines("runs").size == 2
          Sample.adult?(18)
        end
      end
    TESTS

    expect(report.fetch("summary")).to include("timeout" => 0, "survived" => 1)
    expect(profile.fetch("verification").fetch("attempted")).to eq(1)
  end

  it "reuses a timeout that a longer deadline confirmed" do
    Dir.mktmpdir("ripr-timeout-reuse") do |directory|
      %w[lib test].each { |name| Dir.mkdir(File.join(directory, name)) }
      File.write(File.join(directory, "lib/sample.rb"), "module Sample\n  def self.pause(age) = age >= 18 ? 0 : 60\nend\n")
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require "sample"
        class SampleTest < Minitest::Test
          def test_pause = assert_equal(0, sleep(Sample.pause(18)))
        end
      RUBY
      reports = Array.new(2) do
        output, error, status = Open3.capture3(RbConfig.ruby, executable, "--jobs", "1", "--operators", "comparison",
                                               "--timeout-base", "300", "--reporter", "agent-v2", chdir: directory)
        expect(status).to be_success, error
        JSON.parse(output)
      end

      expect(reports.map { |report| report.fetch("summary").fetch("timeout") }).to eq([1, 1])
      expect(reports.map { |report| report.dig("run", "metrics", "reused") }).to eq([0, 1])
    end
  end

  it "stops an endless loop in a light test before the deadline that a heavy test extends" do
    report, profile = run_ripr(<<~RUBY, <<~TESTS, "--operators", "arithmetic", "--timeout-factor", "500")
      module Sample
        def self.countdown(value)
          value = value - 1 while value > 0
          value
        end
      end
    RUBY
      class SampleTest < Minitest::Test
        def test_light = assert_equal(0, Sample.countdown(3))
        def test_heavy = assert_equal(0, Sample.countdown(1_000_000))
      end
    TESTS

    expect(report.fetch("summary")).to include("timeout" => 1, "survived" => 0)
    expect(profile.fetch("verification").fetch("attempted")).to eq(1)
  end
end
