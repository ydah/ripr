# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"
require "tmpdir"

RSpec.describe "Mutations per line" do
  let(:executable) { File.expand_path("../exe/ripr", __dir__) }

  def with_fixture
    Dir.mktmpdir("ripr-mutants-per-line") do |directory|
      %w[lib test].each { |name| Dir.mkdir(File.join(directory, name)) }
      File.write(File.join(directory, "lib/sample.rb"), <<~RUBY)
        module Sample
          def self.adult?(age)
            age >= 18
          end

          def self.unused(age) = age >= 5
        end
      RUBY
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require "sample"
        class SampleTest < Minitest::Test
          def test_adult
            assert Sample.adult?(18)
            refute Sample.adult?(17)
          end
        end
      RUBY
      yield directory
    end
  end

  def command(directory, *arguments, exit_code: 0)
    output, error, status = Open3.capture3(RbConfig.ruby, executable, "--jobs", "1", "--reporter", "json", *arguments, chdir: directory)
    expect(status.exitstatus).to eq(exit_code), "#{output}#{error}"
    error
  end

  def results(directory)
    JSON.parse(File.read(File.join(directory, ".ripr/snapshot.json"))).fetch("mutants")
  end

  it "tests the same preferred mutations with a cold or warm cache" do
    with_fixture do |directory|
      error = command(directory, "--mutants-per-line", "1")
      left_out = error[/mutants per line: (\d+) mutations were not tested/, 1].to_i
      expect(left_out).to be_positive
      first = results(directory).select { |_, record| record["status"] == "killed" }
      expect(first.size).to eq(1)
      expect(first.values.first.fetch("operator")).to eq("comparison")

      expect(command(directory, "--mutants-per-line", "1")).to include("mutants per line: #{left_out} mutations")
      expect(results(directory).select { |_, record| record["status"] == "killed" }.keys).to eq(first.keys)

      expect(command(directory)).to be_empty
      expect(results(directory).values.count { |record| record["status"] == "killed" }).to be > left_out
      expect(command(directory, "--mutants-per-line", "1")).to be_empty
    end
  end

  it "always tests critical files and requested mutations" do
    with_fixture do |directory|
      expect(command(directory, "--full", "--mutants-per-line", "1", "--critical", "lib/other.rb", exit_code: 1)).to include("critical")
      error = command(directory, "--full", "--mutants-per-line", "1", "--critical", "lib/**/*.rb", exit_code: 2)
      expect(error).not_to include("mutants per line")
      ids = results(directory).values.select { |record| record["subject"] == "Sample.adult?" }.map { |record| record.fetch("id") }
      expect(command(directory, "--mutants-per-line", "1", "--only", ids.join(","))).to be_empty
    end
  end

  it "rejects invalid limits and sharded runs" do
    with_fixture do |directory|
      expect(command(directory, "--mutants-per-line", "0", exit_code: 1)).to include("mutants-per-line must be a positive integer")
      expect(command(directory, "--mutants-per-line", "1", "--shard", "1/2", exit_code: 1)).to include("cannot be combined with --shard")
    end
  end
end
