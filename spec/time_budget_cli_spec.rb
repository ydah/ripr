# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"
require "timeout"
require "tmpdir"

RSpec.describe "Time budget" do
  let(:executable) { File.expand_path("../exe/ripr", __dir__) }

  def with_fixture
    Dir.mktmpdir("ripr-time-budget") do |directory|
      %w[lib test].each { |name| Dir.mkdir(File.join(directory, name)) }
      File.write(File.join(directory, "lib/sample.rb"), "module Sample; def self.adult?(age) = age >= 18; end\n")
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require "sample"
        class SampleTest < Minitest::Test
          def test_adult
            sleep 0.4
            assert Sample.adult?(18)
            assert Sample.adult?(30)
          end
        end
      RUBY
      yield directory
    end
  end

  def command(directory, *arguments, exit_code: 0)
    output, error, status = Open3.capture3(RbConfig.ruby, executable, "--jobs", "1", "--reporter", "agent-v2", *arguments, chdir: directory)
    expect(status.exitstatus).to eq(exit_code), error
    [output.empty? ? nil : JSON.parse(output), error]
  end

  it "leaves mutations pending when time runs out and finishes them in later runs" do
    with_fixture do |directory|
      report, error = command(directory, "--time-budget", "0.6")
      pending = report.dig("summary", "pending")
      expect(pending).to be_positive
      expect(report.dig("summary", "killed")).to be_positive
      expect(report.fetch("weak_tests")).to be_empty
      expect(error).to include("time budget reached: #{pending} mutations were not tested")

      complete, error = command(directory)
      expect(error).to be_empty
      expect(complete.dig("summary", "pending")).to eq(0)
      expect(complete.dig("run", "metrics", "reused")).to be >= report.dig("summary", "killed")

      full, = command(directory, "--full")
      expect(full.fetch("summary")).to eq(complete.fetch("summary"))
      expect(full.fetch("gaps").map { |gap| gap.values_at("id", "stage") })
        .to eq(complete.fetch("gaps").map { |gap| gap.values_at("id", "stage") })
    end
  end

  it "keeps time to verify kills" do
    with_fixture do |directory|
      sites = (1..30).map { |number| "  def self.over_#{number}?(age) = age > #{number}\n" }.join
      File.write(File.join(directory, "lib/sample.rb"), "module Sample\n#{sites}end\n")
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require "sample"
        class SampleTest < Minitest::Test
          (1..30).each do |number|
            define_method("test_over_\#{number}") do
              sleep 0.2
              assert_equal([false, true], [number, number + 1].map { |age| Sample.public_send("over_\#{number}?", age) })
            end
          end
        end
      RUBY

      report, = command(directory, "--time-budget", "4", "--verify-killed", "--operators", "comparison")
      expect(report.fetch("summary")).to include("killed" => be_positive, "pending" => be_positive, "error" => 0)
    end
  end

  it "does not wait for a mutation that is still running" do
    with_fixture do |directory|
      path = File.join(directory, "test/sample_test.rb")
      File.write(path, File.read(path).sub("sleep 0.4", "File.exist?('ran') ? sleep(60) : File.write('ran', '')"))

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      report, = command(directory, "--time-budget", "1", "--timeout-base", "120000")
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 30
      expect(report.dig("summary", "pending")).to be_positive
      expect(report.fetch("summary")).to include("killed" => 0, "timeout" => 0, "error" => 0)
    end
  end

  { "INT" => 130, "TERM" => 143 }.each do |signal, exit_code|
    it "keeps finished results after SIG#{signal}" do
      with_fixture do |directory|
        reader, writer = IO.pipe
        arguments = ["--jobs", "1", "--reporter", "agent-v2", "--time-budget", "600"]
        source = File.read(File.join(directory, "test/sample_test.rb")).sub("sleep 0.4", "File.write('runs', '.', mode: 'a'); sleep 0.4")
        File.write(File.join(directory, "test/sample_test.rb"), source)
        pid = Process.spawn(RbConfig.ruby, executable, *arguments, chdir: directory, out: writer, err: File::NULL)
        writer.close
        runs = File.join(directory, "runs")
        Timeout.timeout(60) { sleep 0.05 until File.exist?(runs) && File.size(runs) >= 3 }
        Process.kill(signal, pid)
        report = JSON.parse(reader.read)
        _, status = Process.wait2(pid)

        expect(status.exitstatus).to eq(exit_code)
        expect(report.dig("summary", "pending")).to be_positive
        complete, = command(directory)
        expect(complete.dig("summary", "pending")).to eq(0)
        expect(complete.dig("run", "metrics", "reused")).to be_positive
      end
    end
  end

  it "says which survivors were not diagnosed because the time ran out" do
    with_fixture do |directory|
      File.write(File.join(directory, "lib/sample.rb"), "module Sample; def self.adult?(age) = age + 1; end\n")
      path = File.join(directory, "test/sample_test.rb")
      File.write(path, File.read(path).sub("sleep 0.4", "sleep 1"))
      arguments = ["--full", "--operators", "integer_literal", "--timeout-base", "60000"]
      complete, error = command(directory, *arguments)
      survivors = complete.fetch("gaps").size
      expect(survivors).to be_positive
      expect(complete.dig("summary", "not_detected")).to eq(0)
      expect(error).not_to include("no time was left")

      report, error = command(directory, *arguments, "--time-budget", (survivors + 0.9).to_s)
      undiagnosed = report.fetch("gaps").select { |gap| gap.fetch("stage") == "not_detected" }
      expect(undiagnosed).not_to be_empty
      expect(undiagnosed.map { |gap| gap.fetch("hint") }).to all(start_with("ripr had no time left to compare the method exits."))
      expect(error).to include("time budget reached: #{undiagnosed.size} surviving mutations are not_detected because no time was left")
    end
  end

  it "does not count a mutation whose worker got the signal that stopped the run" do
    with_fixture do |directory|
      path = File.join(directory, "test/sample_test.rb")
      File.write(path, File.read(path).sub("sleep 0.4", <<~RUBY))
        File.write("runs", ".", mode: "a")
        raise SignalException, "TERM" if File.size("runs") == 3
        if File.size("runs") == 4
          Process.kill("TERM", Process.ppid)
          sleep 30
        end
      RUBY
      report, error = command(directory, "--full", exit_code: 143)
      expect(report.fetch("summary")).to include("error" => 0, "pending" => be >= 2)
      expect(error).to include("interrupted: #{report.dig('summary', 'pending')} mutations were not tested")
    end
  end

  it "rejects invalid budgets and sharded runs" do
    with_fixture do |directory|
      _, error = command(directory, "--time-budget", "0", exit_code: 1)
      expect(error).to include("time-budget must be a positive number of seconds")
      _, error = command(directory, "--time-budget", "1", "--shard", "1/2", exit_code: 1)
      expect(error).to include("--time-budget cannot be combined with --shard")
    end
  end
end
