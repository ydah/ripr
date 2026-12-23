# frozen_string_literal: true

require "fileutils"
require "io/wait"
require "json"
require "open3"
require "rbconfig"
require "timeout"
require "tmpdir"

RSpec.describe "Watch mode" do
  let(:executable) { File.expand_path("../exe/ripr", __dir__) }

  def write(directory, name, contents)
    path = File.join(directory, name)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, contents)
  end

  def write_test(directory, *ages)
    write(directory, "test/sample_test.rb", <<~RUBY)
      require "minitest/autorun"
      require "sample"
      class SampleTest < Minitest::Test
        def test_adult = assert([#{ages.join(', ')}].all? { |age| Sample.adult?(age) })
      end
    RUBY
  end

  def with_project
    Dir.mktmpdir("ripr-watch") do |directory|
      write(directory, ".gitignore", "/.ripr/\n/ignored.txt\n")
      write(directory, "lib/sample.rb", "module Sample\n  def self.adult?(age) = age >= 18\nend\n")
      write_test(directory, 30)
      git = ["git", "-C", directory, "-c", "user.name=Ripr Test", "-c", "user.email=test@example.test"]
      [%w[init -q], %w[add .], %w[commit -qm base]].each { |arguments| expect(system(*git, *arguments)).to be(true) }
      yield directory
    end
  end

  def summary(output)
    JSON.parse(Timeout.timeout(60) { output.gets }).fetch("summary")
  end

  def watching(errors)
    Timeout.timeout(60) { nil until errors.gets.include?("watching for changes") }
  end

  it "checks uncommitted changes again after each edit and stops on Ctrl-C" do
    with_project do |directory|
      command = [RbConfig.ruby, executable, "--watch", "--jobs", "1", "--operators", "comparison", "--reporter", "agent-v2"]
      Open3.popen3(*command, chdir: directory, pgroup: true) do |_input, output, errors, thread|
        expect(summary(output)).to include("killed" => 0, "survived" => 0)
        watching(errors)

        write_test(directory, 30, 40)
        expect(summary(output)).to include("killed" => 0, "survived" => 1)
        watching(errors)

        write(directory, "ignored.txt", "ignored")
        expect(output.wait_readable(2)).to be_nil
        write_test(directory, 18, 30)
        expect(summary(output)).to include("killed" => 1, "survived" => 0)
        watching(errors)

        Process.kill("INT", -thread.pid)
        expect(Timeout.timeout(60) { thread.value }.exitstatus).to eq(130)
        expect(output.read).to be_empty
      ensure
        Process.kill("KILL", -thread.pid) if thread.alive?
      end
    end
  end

  it "rejects commands that do not run mutation tests" do
    with_project do |directory|
      [%w[list mutants], %w[--dry-run]].each do |arguments|
        _, error, status = Open3.capture3(RbConfig.ruby, executable, *arguments, "--watch", chdir: directory)
        expect(status.exitstatus).to eq(1)
        expect(error).to include("--watch requires run without --shard or --dry-run")
      end
    end
  end
end
