# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"

RSpec.describe "Critical files" do
  let(:executable) { File.expand_path("../exe/ripr", __dir__) }

  def with_fixture
    Dir.mktmpdir("ripr-critical") do |directory|
      %w[lib/auth test].each { |name| FileUtils.mkdir_p(File.join(directory, name)) }
      File.write(File.join(directory, "lib/auth/policy.rb"), "module Policy; def self.adult?(age) = age >= 18; end\n")
      File.write(File.join(directory, "lib/label.rb"), "module Label; def self.long?(size) = size >= 10; end\n")
      write_test(directory, "assert Policy.adult?(20)")
      yield directory
    end
  end

  def write_test(directory, assertion)
    File.write(File.join(directory, "test/policy_test.rb"), <<~RUBY)
      require "minitest/autorun"
      require "auth/policy"
      require "label"
      class PolicyTest < Minitest::Test
        def test_policy = #{assertion}
      end
    RUBY
  end

  def command(directory, *arguments, exit_code: 0)
    output, error, status = Open3.capture3({ "GITHUB_WORKSPACE" => nil }, RbConfig.ruby, executable, *arguments,
                                           "--operators", "comparison", chdir: directory)
    expect(status.exitstatus).to eq(exit_code), "#{output}#{error}"
    [output.force_encoding(Encoding::UTF_8), error]
  end

  it "fails until every mutation in a critical file is detected" do
    with_fixture do |directory|
      command(directory)
      critical = ["--critical", "lib/auth/**/*.rb"]
      output, = command(directory, *critical, exit_code: 2)
      expect(output).to match(%r{Not detected in critical files: 1\n  not infected lib/auth/policy\.rb:1 id=\h{10}\n})
      output, = command(directory, *critical, "--reporter", "github", exit_code: 2)
      expect(output.lines.map { |line| line[/::\w+ file=[^,]+/] })
        .to contain_exactly("::error file=lib/auth/policy.rb", "::warning file=lib/label.rb")
      output, = command(directory, *critical, "--reporter", "agent-v2", exit_code: 2)
      report = JSON.parse(output)
      expect(report.dig("summary", "critical_undetected")).to eq(1)
      expect(report.fetch("gaps").select { |gap| gap["critical"] }.map { |gap| gap.dig("location", "file") }).to eq(["lib/auth/policy.rb"])

      write_test(directory, "assert(Policy.adult?(18)) || flunk")
      File.write(File.join(directory, ".ripr.yml"), "critical: [lib/auth/**/*.rb]\n")
      output, = command(directory)
      expect(output).not_to include("critical")
      expect(output).to include("not reached lib/label.rb")
    end
  end

  it "applies to merged shard results" do
    with_fixture do |directory|
      File.write(File.join(directory, ".gitignore"), ".ripr/\n")
      git = ["git", "-C", directory, "-c", "user.name=Ripr Test", "-c", "user.email=test@example.test"]
      [%w[init -q], %w[add .], %w[commit -qm fixture]].each { |arguments| expect(system(*git, *arguments)).to be(true) }
      command(directory, "shard-plan", "2")
      fragments = (1..2).map do |index|
        path = ".ripr/part-#{index}"
        command(directory, "--shard", "#{index}/2", "--report-dir", path)
        File.join(path, "shard.json")
      end
      command(directory, "merge", *fragments)
      output, = command(directory, "merge", *fragments, "--critical", "lib/auth/*.rb", exit_code: 2)
      expect(output).to include("Not detected in critical files: 1")
    end
  end

  it "rejects a pattern that matches no file" do
    with_fixture do |directory|
      _, error = command(directory, "--critical", "lib/auht/*.rb", exit_code: 1)
      expect(error).to include("critical matches no files: lib/auht/*.rb")
    end
  end
end
