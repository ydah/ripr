# frozen_string_literal: true

require "json"
require "json_schemer"
require "open3"
require "rbconfig"
require "tmpdir"
require "ripr/reporters"

RSpec.describe "Kill matrix" do
  let(:executable) { File.expand_path("../exe/ripr", __dir__) }

  def mutant(id, status, tests, **fields)
    covering = tests.map { |test| { "id" => test, "file" => "test/#{test}.rb", "line" => 1 } }
    { "full_id" => id, "status" => status, "covering_tests" => covering }.merge(fields.transform_keys(&:to_s))
  end

  it "finds tests without kills, subsets, and duplicates" do
    matrix = Ripr::Reporters::KillMatrix.build(
      [mutant("m1", "killed", %w[broad narrow twin silent], killers: %w[broad narrow twin]),
       mutant("m2", "killed", %w[broad silent], killers: %w[broad]),
       mutant("m3", "not_detected", %w[broad silent]),
       mutant("m4", "accepted", %w[other])]
    )

    expect(matrix.to_h).to eq(
      mutations: 3, excluded: 0, kills: { "broad" => 2, "narrow" => 1, "twin" => 1, "silent" => 0 }, unmeasured_tests: 0,
      no_kills: ["silent"], subsumed: [{ "id" => "narrow", "by" => "broad" }, { "id" => "twin", "by" => "broad" }],
      duplicates: [%w[narrow twin]]
    )
  end

  it "makes no claim about a test that reaches a mutation without a complete result" do
    matrix = Ripr::Reporters::KillMatrix.build(
      [mutant("m1", "killed", %w[broad narrow silent], killers: %w[broad narrow]),
       mutant("m2", "killed", %w[broad], killers: %w[broad]),
       mutant("m3", "timeout", %w[narrow]),
       mutant("m4", "killed", %w[silent], killed_by: "silent")]
    )

    expect(matrix.to_h).to include(mutations: 2, excluded: 2, unmeasured_tests: 2, no_kills: [], subsumed: [], duplicates: [])
  end

  %w[minitest rspec].each do |framework|
    it "records every #{framework} test that fails and reuses the complete result" do
      Dir.mktmpdir("ripr-kill-matrix") do |directory|
        %w[lib test spec].each { |name| Dir.mkdir(File.join(directory, name)) }
        File.write(File.join(directory, "lib/sample.rb"), "module Sample; def self.adult?(age) = age >= 18; end\n")
        File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
          require "minitest/autorun"
          require "sample"
          class SampleTest < Minitest::Test
            def test_boundary = assert(Sample.adult?(18))
            def test_boundary_again = assert(Sample.adult?(18))
            def test_unasserted = Sample.adult?(18)
          end
        RUBY
        File.write(File.join(directory, "spec/sample_spec.rb"), <<~RUBY)
          require "sample"
          RSpec.describe Sample do
            it("boundary") { expect(Sample.adult?(18)).to be(true) }
            it("boundary again") { expect(Sample.adult?(18)).to be(true) }
            it("unasserted") { Sample.adult?(18) }
          end
        RUBY
        run = lambda do |*arguments|
          output, error, status = Open3.capture3(RbConfig.ruby, executable, "--framework", framework, "--operators", "comparison",
                                                 "--reporter", "agent-v2", *arguments, chdir: directory)
          expect(status).to be_success, error
          JSON.parse(output)
        end

        expect(run.call).not_to have_key("kill_matrix")
        report = run.call("--kill-matrix")
        expect(report.dig("run", "metrics", "reused")).to eq(0)
        schema = JSONSchemer.schema(Pathname.new(File.expand_path("../schema/agent-v2.json", __dir__)))
        expect(schema.validate(report).to_a).to be_empty
        matrix = report.fetch("kill_matrix")
        expect(matrix).to include("mutations" => 1, "excluded" => 0)
        expect(matrix.fetch("duplicates").map(&:size)).to eq([2])
        expect(matrix.fetch("no_kills").size).to eq(1)
        expect(report.fetch("weak_tests").map { |test| test.fetch("id") }).to eq(matrix.fetch("no_kills"))

        repeated = run.call("--kill-matrix")
        expect(repeated.dig("run", "metrics", "reused")).to eq(1)
        expect(repeated.fetch("kill_matrix")).to eq(matrix)
        expect(run.call.dig("run", "metrics", "reused")).to eq(1)
      end
    end
  end
end
