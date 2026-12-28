# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"
require "ripr/snapshot"

RSpec.describe "call-graph reuse" do
  let(:executable) { File.expand_path("../exe/ripr", __dir__) }

  it "retains independent trial dependencies while rerunning callers of an edited method" do
    Dir.mktmpdir("ripr-trial-dependencies") do |directory|
      FileUtils.mkdir_p(%w[lib test].map { |path| File.join(directory, path) })
      source = File.join(directory, "lib/sample.rb")
      File.write(source, <<~RUBY)
        module Sample
          def self.threshold(age)
            age >= 18
          end

          def self.caller(age)
            threshold(age) && age >= 18
          end

          def self.independent(age)
            age >= 5
          end
        end
      RUBY
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"

        class SampleTest < Minitest::Test
          def test_caller = assert(Sample.caller(18))
          def test_independent = assert(Sample.independent(5))
        end
      RUBY
      command = [RbConfig.ruby, executable, "--jobs", "1", "--operators", "comparison", "--reporter", "agent"]
      output, error, status = Open3.capture3(*command, chdir: directory)
      expect(status).to be_success, error
      expect(JSON.parse(output).fetch("summary")).to include("killed" => 3, "error" => 0)

      File.write(source, File.read(source).sub("age >= 18", "age >= 17"))
      output, error, status = Open3.capture3(*command, chdir: directory)
      expect(status).to be_success, error
      report = JSON.parse(output)
      expect(report.dig("run", "metrics")).to include("reused" => 1, "baseline_tests_run" => 2)
      expect(report.fetch("summary")).to include("killed" => 2, "not_infected" => 1, "error" => 0)
      snapshot = JSON.parse(File.read(File.join(directory, ".ripr/snapshot.json")))
      reused = snapshot.fetch("mutants").values.select { |record| record["reused"] }
      expect(reused.map { |record| record.fetch("subject") }).to eq(["Sample.independent"])

      _, error, status = Open3.capture3(*command, "--no-call-graph-reuse", chdir: directory)
      expect(status).to be_success, error
      original = File.read(source)
      File.write(source, original.sub("age >= 17", "age >= 16"))
      output, error, status = Open3.capture3(*command, "--no-call-graph-reuse", chdir: directory)
      expect(status).to be_success, error
      expect(JSON.parse(output).dig("run", "metrics")).to include("reused" => 0, "baseline_tests_run" => 2)
      File.write(source, original)

      File.write(File.join(directory, "test/input.txt"), "new auxiliary input\n")
      output, error, status = Open3.capture3(*command, chdir: directory)
      expect(status).to be_success, error
      report = JSON.parse(output)
      expect(report.dig("run", "metrics")).to include("reused" => 0, "baseline_tests_run" => 2)
      expect(report.fetch("summary")).to include("killed" => 2, "not_infected" => 1, "error" => 0)
    end
  end

  it "reuses results that neither an edited method nor an edited test can change" do
    Dir.mktmpdir("ripr-both-edits") do |directory|
      FileUtils.mkdir_p(%w[lib test].map { |path| File.join(directory, path) })
      names = { "first" => 18, "second" => 20, "third" => 18 }
      methods = names.keys.map { |name| "def self.#{name}(age)\n    age >= 18\n  end" }
      source = File.join(directory, "lib/sample.rb")
      File.write(source, "module Sample\n  #{methods.join("\n  ")}\nend\n")
      names.each do |name, age|
        File.write(File.join(directory, "test/#{name}_test.rb"), <<~RUBY)
          require "minitest/autorun"
          require_relative "../lib/sample"
          class #{name.capitalize}Test < Minitest::Test
            def test_adult = assert(Sample.#{name}(#{age}))
          end
        RUBY
      end
      run = lambda do
        output, error, status = Open3.capture3(RbConfig.ruby, executable, "--jobs", "1", "--operators", "comparison", "--reporter", "agent",
                                               chdir: directory)
        expect(status).to be_success, error
        records = Ripr::Snapshot.new(File.join(directory, ".ripr/snapshot.json")).read.fetch("mutants").values
        [JSON.parse(output).dig("run", "metrics", "reused"),
         records.to_h { |record| [record.fetch("subject"), [record.fetch("status"), record["reused"]]] }]
      end
      expect(run.call.first).to eq(0)

      File.write(source, File.read(source).sub("age >= 18", "age >= 17"))
      test = File.join(directory, "test/second_test.rb")
      File.write(test, File.read(test).sub("\nend\n", "\n  def test_boundary = assert(Sample.second(18))\nend\n"))
      expect(run.call).to eq([1, { "Sample.first" => ["not_infected", nil], "Sample.second" => ["killed", nil],
                                   "Sample.third" => ["killed", true] }])
    end
  end

  it "reuses results of methods that an edit moved to other lines" do
    Dir.mktmpdir("ripr-moved-methods") do |directory|
      FileUtils.mkdir_p(%w[lib test].map { |path| File.join(directory, path) })
      source = File.join(directory, "lib/sample.rb")
      File.write(source, <<~RUBY)
        module Sample
          def self.adult?(age)
            age >= 18
          end

          def self.member?(years)
            years >= 5
          end
        end
      RUBY
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"

        class SampleTest < Minitest::Test
          def test_adult = assert(Sample.adult?(18))
          def test_member = assert(Sample.member?(5))
        end
      RUBY
      command = [RbConfig.ruby, executable, "--jobs", "1", "--operators", "comparison", "--reporter", "agent", "--call-graph-reuse"]
      _, error, status = Open3.capture3(*command, chdir: directory)
      expect(status).to be_success, error

      File.write(source, File.read(source).sub("age >= 18", "age >=\n      18"))
      output, error, status = Open3.capture3(*command, chdir: directory)
      expect(status).to be_success, error
      report = JSON.parse(output)
      expect(report.dig("run", "metrics", "reused")).to eq(1)
      expect(report.fetch("summary")).to include("killed" => 2, "survived" => 0)
      record = JSON.parse(File.read(File.join(directory, ".ripr/snapshot.json"))).fetch("mutants").values.find { |mutant| mutant["reused"] }
      expect(record.values_at("subject", "status")).to eq(["Sample.member?", "killed"])
      expect(record.dig("location", "line")).to eq(8)
    end
  end

  it "reuses RSpec kills and endless loops across an edit that adds an expression elsewhere" do
    Dir.mktmpdir("ripr-rspec-reuse") do |directory|
      FileUtils.mkdir_p(%w[lib spec].map { |path| File.join(directory, path) })
      source = File.join(directory, "lib/sample.rb")
      File.write(source, <<~RUBY)
        module Sample
          def self.edited(value)
            value + 1
          end

          def self.names(count)
            count > 1 ? %w[first second] : []
          end

          def self.countdown(value)
            value = value - 1 while value > 0
            value
          end
        end
      RUBY
      File.write(File.join(directory, "spec/sample_spec.rb"), <<~RUBY)
        require_relative "../lib/sample"

        describe Sample do
          it("edits") { Sample.edited(1).should == 2 }
          it("names") { [Sample.names(2), Sample.names(1)].should == [%w[first second], []] }
          it("counts") { Sample.countdown(3).should == 0 }
        end
      RUBY
      command = [RbConfig.ruby, executable, "--jobs", "1", "--operators", "comparison,arithmetic", "--timeout-base", "120000",
                 "--reporter", "agent", "--call-graph-reuse"]
      statuses = lambda do
        JSON.parse(File.read(File.join(directory, ".ripr/snapshot.json"))).fetch("mutants").values.to_h do |record|
          [record.values_at("subject", "original", "mutated"), record.values_at("status", "reused")]
        end
      end
      _, error, status = Open3.capture3(*command, chdir: directory)
      expect(status).to be_success, error
      before = statuses.call.reject { |(subject, *), _| subject == "Sample.edited" }
      expect(before.values.map(&:first)).to include("killed", "timeout")

      File.write(source, File.read(source).sub("value + 1", "value + 3 - 2"))
      _, error, status = Open3.capture3(*command, chdir: directory)
      expect(status).to be_success, error
      edited, others = statuses.call.partition { |(subject, *), _| subject == "Sample.edited" }
      expect(edited.map(&:last)).to all(eq(["killed", nil]))
      expect(others.to_h.transform_values(&:first)).to eq(before.transform_values(&:first))
      expect(others.map { |_, (_, reused)| reused }).to all(be(true))
    end
  end
end
