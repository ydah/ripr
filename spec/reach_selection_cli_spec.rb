# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"

RSpec.describe "ripr reach-map selection" do
  let(:executable) { File.expand_path("../exe/ripr", __dir__) }
  let(:source) do
    <<~RUBY
      module Sample
        def self.startup = 7 + 1
        START = startup
        def self.calculate = 3 + 2
        def self.positive? = 3 >= 2
      end
    RUBY
  end
  let(:minitest) do
    <<~RUBY
      require "minitest/autorun"
      require "sample"
      class SampleTest < Minitest::Test
        def test_calculate = assert_operator(Sample.calculate, :>=, 5)
        def test_positive = assert(Sample.positive?)
      end
    RUBY
  end
  let(:rspec) do
    <<~RUBY
      require "sample"
      RSpec.describe Sample do
        it("calculates") { expect(Sample.calculate).to be >= 5 }
        it("is positive") { expect(Sample.positive?).to be(true) }
      end
    RUBY
  end

  def git(directory, *args)
    output, error, status = Open3.capture3("git", "-C", directory, *args)
    raise error unless status.success?

    output.strip
  end

  def write(directory, name, contents)
    path = File.join(directory, name)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, contents)
  end

  def with_project(files)
    Dir.mktmpdir("ripr-reach-select") do |directory|
      write(directory, ".gitignore", "/.ripr/\n")
      write(directory, "lib/sample.rb", source)
      files.each { |name, contents| write(directory, name, contents) }
      git(directory, "init", "-q")
      commit(directory, "base")
      yield directory
    end
  end

  def commit(directory, message)
    git(directory, "add", ".")
    git(directory, "-c", "user.name=Ripr Test", "-c", "user.email=test@example.test", "commit", "-qm", message)
  end

  def run(directory, *args, environment: {})
    program = <<~RUBY
      require "timeout"
      executable = ARGV.shift
      $PROGRAM_NAME = executable
      Timeout.timeout(30) { load executable }
    RUBY
    Open3.capture3(environment, RbConfig.ruby, "-e", program, "--", executable, *args, "--jobs", "1", chdir: directory)
  end

  def capture(directory, environment: {})
    _, error, status = run(directory, "reach-map", environment: environment)
    expect(status.exitstatus).to eq(0), error
    git(directory, "rev-parse", "HEAD")
  end

  def report(directory, base, *args, environment: {})
    output, error, status = run(directory, "--since", base, "--reporter", "agent", *args, environment: environment)
    expect(status.exitstatus).to eq(0), error
    yield error if block_given?
    JSON.parse(output).tap do |result|
      result.fetch("gaps").each { |gap| gap.fetch("covering_tests").each { |test| test.delete("duration_ms") } }
    end
  end

  def select_report(directory, base, *args, environment: {}, &)
    report(directory, base, "--reach-map", ".ripr/reach-map.json", *args, environment: environment, &)
  end

  def baseline_count(report)
    report.dig("run", "metrics", "baseline_tests_run")
  end

  def with_load_audit
    Dir.mktmpdir("ripr-reach-load-audit") do |directory|
      script = <<~RUBY
        require "coverage"
        Coverage.start(lines: true)
        at_exit do
          executed = Coverage.peek_result.filter_map { |path, counts| path if counts.fetch(:lines).compact.any?(&:positive?) }
          File.write(ENV.fetch("RIPR_LOAD_AUDIT"), executed.join("\\n"))
        end
      RUBY
      write(directory, "audit.rb", script)
      path = File.join(directory, "loaded")
      yield({ "RUBYOPT" => [ENV.fetch("RUBYOPT", nil), "-r#{File.join(directory, 'audit.rb')}"].compact.join(" "),
              "RIPR_LOAD_AUDIT" => path }, path)
    end
  end

  def expect_file_selection(files, loads_trailing:, full_count: 2)
    with_load_audit do |environment, audit|
      with_project(files) do |directory|
        base = capture(directory, environment: environment)
        write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
        commit(directory, "edit method")
        full = report(directory, base, environment: environment)
        selected = select_report(directory, base, "--reach-map-files", files.keys.last, environment: environment) do |diagnostic|
          expect(diagnostic).not_to include("retrying with all test files")
        end

        expect(baseline_count(full)).to eq(full_count)
        expect(baseline_count(selected)).to eq(1)
        expect(selected.values_at("summary", "gaps")).to eq(full.values_at("summary", "gaps"))
        trailing = File.realpath(File.join(directory, files.keys.last))
        loaded = File.readlines(audit, chomp: true)
        loads_trailing ? expect(loaded).to(include(trailing)) : expect(loaded).not_to(include(trailing))
      end
    end
  end

  it "omits independent Minitest DSL tests with setup and teardown blocks" do
    support = <<~RUBY
      require "minitest/spec"
      Minitest::Test.extend(Minitest::Spec::DSL)
      class << Minitest::Test
        alias test it
        alias setup before
        alias teardown after
      end
    RUBY
    first = minitest.sub("  def test_positive = assert(Sample.positive?)\n", "")
                    .sub('require "sample"', "require \"sample\"\nrequire \"./test/support.rb\"")
    last = <<~RUBY
      require "minitest/autorun"
      require "sample"
      require "./test/support.rb"
      class LastTest < Minitest::Test
        setup { @ready = true }
        teardown { assert(@ready) }
        test("is positive") { assert(Sample.positive?) }
      end
    RUBY
    expect_file_selection({ "test/support.rb" => support, "test/first_test.rb" => first, "test/last_test.rb" => last },
                          loads_trailing: false)
  end

  {
    "a custom superclass" => [<<~RUBY, "class LastTest < SupportTest\n  def test_positive = assert(Sample.positive?)\nend\n"],
      class SupportTest < Minitest::Test
        def self.inherited(child)
          super
          $minimum = 5
        end
      end
    RUBY
    "a class without a superclass" => ["class LastTest < Minitest::Test; end\n", <<~RUBY],
      class LastTest
        $minimum = 5
        def test_positive = assert(Sample.positive?)
      end
    RUBY
    "a class with no tests" => [<<~RUBY, <<~RUBY],
      Minitest::Test.singleton_class.prepend(Module.new do
        def inherited(child)
          super
          $minimum = 5 if child.name == "ConfigurationTest"
        end
      end)
    RUBY
      class ConfigurationTest < Minitest::Test
        def minimum = 5
      end
      class LastTest < Minitest::Test
        def test_positive = assert(Sample.positive?)
      end
    RUBY
    "an unsupported test DSL" => [<<~RUBY, <<~RUBY],
      require "minitest/spec"
      Minitest::Test.extend(Minitest::Spec::DSL)
      Minitest::Test.singleton_class.prepend(Module.new do
        def inherited(child)
          super
          $minimum = 5 if child.name == "LastTest"
        end
      end)
    RUBY
      class LastTest < Minitest::Test
        it("is positive") { assert(Sample.positive?) }
      end
    RUBY
    "a class body setting" => ["# shared support\n", <<~RUBY]
      class LastTest < Minitest::Test
        $minimum = 5
        def test_positive = assert(Sample.positive?)
      end
    RUBY
  }.each do |declaration, (support, last)|
    it "retains trailing Minitest declarations containing #{declaration}" do
      first = minitest.sub("  def test_positive = assert(Sample.positive?)\n", "")
                      .sub('require "sample"', "require \"sample\"\nrequire \"./test/support.rb\"")
                      .sub(":>=, 5", ":>=, $minimum || 0")
      last = "require \"minitest/autorun\"\nrequire \"sample\"\nrequire \"./test/support.rb\"\n#{last}"
      expect_file_selection({ "test/support.rb" => support, "test/first_test.rb" => first, "test/last_test.rb" => last },
                            loads_trailing: true)
    end
  end

  it "retains a trailing Minitest file that imports additional test settings" do
    first = minitest.sub("  def test_positive = assert(Sample.positive?)\n", "").sub(":>=, 5", ":>=, $minimum || 0")
    last = minitest.sub("  def test_calculate = assert_operator(Sample.calculate, :>=, 5)\n", "")
                   .sub("SampleTest", "LastTest").sub('require "sample"', "require \"sample\"\nrequire \"./test/settings.rb\"")
    expect_file_selection({ "test/settings.rb" => "$minimum = 5\n", "test/first_test.rb" => first, "test/last_test.rb" => last },
                          loads_trailing: true)
  end

  {
    "relative imports" => ["require \"./test/settings.rb\"\n", 'require_relative "./test/settings.rb"',
                           { "test/settings.rb" => "$minimum = 0\n", "test/test/settings.rb" => "$minimum = 5\n" }],
    "a default require argument" => [<<~RUBY, "require", { "test/settings.rb" => "$minimum = 5\n" }],
      def require(path = "./test/settings.rb")
        super(path)
      end
    RUBY
    "a computed require argument" => ["", 'require File.expand_path("settings.rb", __dir__)', { "test/settings.rb" => "$minimum = 5\n" }]
  }.each do |loader, (setup, declaration, settings)|
    it "retains a trailing Minitest file with #{loader}" do
      first = minitest.sub("  def test_positive = assert(Sample.positive?)\n", "")
                      .sub("class SampleTest", "#{setup}class SampleTest").sub(":>=, 5", ":>=, $minimum || 0")
      last = minitest.sub("  def test_calculate = assert_operator(Sample.calculate, :>=, 5)\n", "")
                     .sub("SampleTest", "LastTest").sub('require "sample"', "require \"sample\"\n#{declaration}")
      expect_file_selection(settings.merge("test/first_test.rb" => first, "test/last_test.rb" => last),
                            loads_trailing: true)
    end
  end

  it "retains a trailing RSpec group with metadata that configures shared test settings" do
    support = <<~RUBY
      RSpec.configure do |config|
        config.on_example_group_definition do |group|
          $minimum = 5 if group.metadata[:stricter]
        end
      end
    RUBY
    first = rspec.sub("describe Sample", 'describe "first"').sub(/  it\("is positive"\).*\n/, "")
                 .sub('require "sample"', "require \"sample\"\nrequire \"./spec/support.rb\"")
                 .sub("be >= 5", "be >= ($minimum || 0)")
    last = <<~RUBY
      require "sample"
      require "./spec/support.rb"
      RSpec.describe "last", stricter: true do
        it("is positive") { expect(Sample.positive?).to be(true) }
      end
    RUBY
    expect_file_selection({ "spec/support.rb" => support, "spec/first_spec.rb" => first, "spec/last_spec.rb" => last },
                          loads_trailing: true)
  end

  %w[minitest rspec].each do |framework|
    it "loads fewer #{framework} files when a trailing declaration is independent" do
      files = if framework == "minitest"
                first = minitest.sub("  def test_positive = assert(Sample.positive?)\n", "")
                last = minitest.sub("  def test_calculate = assert_operator(Sample.calculate, :>=, 5)\n", "")
                { "test/first_test.rb" => first, "test/last_test.rb" => last.sub("SampleTest", "LastTest") }
              else
                first = rspec.sub("describe Sample", 'describe "first"').sub(/  it\("is positive"\).*\n/, "")
                last = rspec.sub("describe Sample", 'describe "last"').sub(/  it\("calculates"\).*\n/, "")
                { "spec/first_spec.rb" => first, "spec/last_spec.rb" => last }
              end
      with_load_audit do |environment, audit|
        with_project(files) do |directory|
          base = capture(directory, environment: environment)
          write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
          commit(directory, "edit method") if framework == "rspec"

          ineligible = File.realpath(File.join(directory, files.keys.last))
          select_report(directory, base, "--reach-map-files", files.keys.first, environment: environment)
          expect(File.readlines(audit, chomp: true)).to include(ineligible)

          pattern = files.keys.last.sub("/last_", "/*ast_")
          selected = select_report(directory, base, "--reach-map-files", pattern, "--reach-map-files", "unmatched/*",
                                   environment: environment) do |diagnostic|
            expect(diagnostic).not_to include("reach-map fallback")
          end
          expect(baseline_count(selected)).to eq(1)
          expect(File.readlines(audit, chomp: true)).to include(File.realpath(File.join(directory, files.keys.first)))
          expect(File.readlines(audit, chomp: true)).not_to include(File.realpath(File.join(directory, files.keys.last)))
          expect(File).not_to exist(File.join(directory, ".ripr/snapshot.json"))
          full = report(directory, base, environment: environment)
          expect(selected.values_at("summary", "gaps")).to eq(full.values_at("summary", "gaps"))

          repeated_flags = ["--reach-map-files", pattern, "--baseline-runs", "2"]
          repeated = select_report(directory, base, *repeated_flags, environment: environment) do |diagnostic|
            expect(diagnostic).to include("repeated baselines require all test files")
          end
          expect(baseline_count(repeated)).to eq(4)
          expect(File.readlines(audit, chomp: true)).to include(ineligible)
          expect(repeated.values_at("summary", "gaps")).to eq(full.values_at("summary", "gaps"))
        end
      end
    end
  end

  {
    "inherited" => ["Minitest::Test", "inherited(child)", 'child.name == "LastTest"'],
    "method_added" => ["Minitest::Test", "method_added(name)", 'self.name == "LastTest" && name == :test_positive'],
    "const_added" => ["Object", "const_added(name)", "name == :LastTest"]
  }.each do |hook, (receiver, signature, condition)|
    it "preserves verdicts with a custom Minitest #{hook} hook" do
      support = <<~RUBY
        #{receiver}.singleton_class.prepend(Module.new do
          def #{signature}
            super
            $minimum = 5 if #{condition}
          end
        end)
      RUBY
      imports = <<~RUBY
        require "minitest/autorun"
        require "sample"
        require "./test/support.rb"
      RUBY
      first = imports + <<~RUBY
        class SampleTest < Minitest::Test
          def test_calculate = assert_operator(Sample.calculate, :>=, $minimum || 0)
        end
      RUBY
      last = imports + <<~RUBY
        class LastTest < Minitest::Test
          def test_positive = assert(Sample.positive?)
        end
      RUBY

      with_project("test/first_test.rb" => first, "test/last_test.rb" => last, "test/support.rb" => support) do |directory|
        base = capture(directory)
        write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
        selected = select_report(directory, base, "--reach-map-files", "test/last_test.rb")
        full = report(directory, base)

        expect(full.fetch("summary").fetch("killed")).to eq(4)
        expect(selected.values_at("summary", "gaps")).to eq(full.values_at("summary", "gaps"))
      end
    end
  end

  it "retries with all test files when a native alias replaces the registration hook" do
    first = minitest.sub(/  def test_positive.*\n/, "") + <<~RUBY
      class Module
        alias const_added const_defined?
      end
    RUBY
    last = minitest.sub(/  def test_calculate.*\n/, "").sub("SampleTest", "LastTest")

    with_project("test/first_test.rb" => first, "test/last_test.rb" => last) do |directory|
      base = capture(directory)
      write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
      selected = select_report(directory, base, "--reach-map-files", "test/last_test.rb") do |diagnostic|
        expect(diagnostic).to include("cannot verify minitest registration hooks", "retrying with all test files")
      end
      expect(baseline_count(selected)).to eq(2)
      expect(selected.values_at("summary", "gaps")).to eq(report(directory, base).values_at("summary", "gaps"))
    end
  end

  {
    "on_example_group_definition" => <<~RUBY,
      config.on_example_group_definition do |group|
        $minimum = 5 if group.metadata[:description] == "last"
      end
    RUBY
    "define_derived_metadata" => 'config.define_derived_metadata(description: "last") { $minimum = 5 }',
    "when_first_matching_example_defined" => <<~RUBY
      config.when_first_matching_example_defined(full_description: "last is positive") { $minimum = 5 }
    RUBY
  }.each do |hook, code|
    it "preserves verdicts with the RSpec #{hook} callback" do
      support = <<~RUBY
        RSpec.configure do |config|
          #{code}
        end
      RUBY
      imports = <<~RUBY
        require "sample"
        require "./spec/support.rb"
      RUBY
      first = imports + <<~RUBY
        RSpec.describe "first" do
          it("calculates") { expect(Sample.calculate).to be >= ($minimum || 0) }
        end
      RUBY
      last = imports + <<~RUBY
        RSpec.describe "last" do
          it("is positive") { expect(Sample.positive?).to be(true) }
        end
      RUBY

      with_project("spec/first_spec.rb" => first, "spec/last_spec.rb" => last, "spec/support.rb" => support) do |directory|
        base = capture(directory)
        write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
        commit(directory, "edit method")
        selected = select_report(directory, base, "--reach-map-files", "spec/last_spec.rb")
        full = report(directory, base)

        expect(full.fetch("summary").fetch("killed")).to eq(4)
        expect(selected.values_at("summary", "gaps")).to eq(full.values_at("summary", "gaps"))
      end
    end
  end

  it "retains a trailing RSpec file that registers a global hook" do
    first = rspec.sub("describe Sample", 'describe "first"').sub(/  it\("is positive"\).*\n/, "")
    first = first.sub("be >= 5", "be >= @minimum")
    last = <<~RUBY
      require "sample"
      RSpec.configure { |config| config.before { @minimum = 5 } }
      RSpec.describe "last" do
        it("is positive") { expect(Sample.positive?).to be(true) }
      end
    RUBY
    with_load_audit do |environment, audit|
      with_project("spec/first_spec.rb" => first, "spec/last_spec.rb" => last) do |directory|
        base = capture(directory, environment: environment)
        write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
        commit(directory, "edit method")

        result = select_report(directory, base, "--reach-map-files", "spec/last_spec.rb", environment: environment) do |diagnostic|
          expect(diagnostic).not_to include("reach-map fallback")
        end
        expect(baseline_count(result)).to eq(1)
        expect(File.readlines(audit, chomp: true)).to include(File.realpath(File.join(directory, "spec/last_spec.rb")))
      end
    end
  end

  it "retains a trailing Minitest file that reopens a class from an earlier file" do
    first = minitest.sub("  def test_positive = assert(Sample.positive?)\n", "") + <<~RUBY
      class LastTest < Minitest::Test
      end
    RUBY
    last = minitest.sub("  def test_calculate = assert_operator(Sample.calculate, :>=, 5)\n", "").sub("SampleTest", "LastTest")
    with_load_audit do |environment, audit|
      with_project("test/first_test.rb" => first, "test/last_test.rb" => last) do |directory|
        base = capture(directory, environment: environment)
        write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))

        result = select_report(directory, base, "--reach-map-files", "test/last_test.rb", environment: environment)
        expect(baseline_count(result)).to eq(1)
        expect(File.readlines(audit, chomp: true)).to include(File.realpath(File.join(directory, "test/last_test.rb")))
      end
    end
  end

  it "preserves Minitest verdicts when a retained test refers to the omitted class" do
    first = minitest.sub("  def test_positive = assert(Sample.positive?)\n", "")
    first = first.sub("assert_operator(Sample.calculate, :>=, 5)", "assert_operator(Sample.calculate, :>=, defined?(LastTest) ? 5 : 0)")
    last = minitest.sub("  def test_calculate = assert_operator(Sample.calculate, :>=, 5)\n", "").sub("SampleTest", "LastTest")
    with_load_audit do |environment, audit|
      with_project("test/first_test.rb" => first, "test/last_test.rb" => last) do |directory|
        base = capture(directory, environment: environment)
        write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
        full = report(directory, base, environment: environment)
        selected = select_report(directory, base, "--reach-map-files", "test/last_test.rb", environment: environment)

        expect(selected.values_at("summary", "gaps")).to eq(full.values_at("summary", "gaps"))
        expect(baseline_count(selected)).to eq(1)
        expect(File.readlines(audit, chomp: true)).to include(File.realpath(File.join(directory, "test/last_test.rb")))
      end
    end
  end

  {
    "an absolute class name" => 'Object.const_defined?("::LastTest")',
    "an Object-qualified class name" => 'Object.const_defined?("::Object::LastTest")',
    "the source location of a class symbol" => "Object.const_source_location(:LastTest)"
  }.each do |description, lookup|
    it "preserves Minitest verdicts when a retained test reads #{description}" do
      first = minitest.sub("  def test_positive = assert(Sample.positive?)\n", "")
      first = first.sub(":>=, 5", ":>=, #{lookup} ? 5 : 0")
      last = minitest.sub("  def test_calculate = assert_operator(Sample.calculate, :>=, 5)\n", "").sub("SampleTest", "LastTest")
      last << <<~RUBY
        class OtherTest < Minitest::Test
          def test_other_positive = assert(Sample.positive?)
        end
      RUBY

      expect_file_selection({ "test/first_test.rb" => first, "test/last_test.rb" => last }, loads_trailing: true, full_count: 3)
    end
  end

  it "matches reflective lookups against the fully qualified omitted class name" do
    require "ripr/engine/reach_selection"

    node = Prism.parse('Object.const_defined?("::Acme::Billing::LastTest")').value.statements.body.first
    klass = Struct.new(:name).new("Acme::Billing::LastTest")

    matched = Ripr::Engine::ReachSelection.allocate.send(:omitted_class_reference?, node, [klass])
    expect(matched).to be(true)
  end

  it "omits an independent Minitest file when a retained test calls its own argumentless const_get" do
    first = minitest.sub("def test_positive = assert(Sample.positive?)", "def const_get = 5").sub(":>=, 5", ":>=, const_get")
    last = minitest.sub("  def test_calculate = assert_operator(Sample.calculate, :>=, 5)\n", "").sub("SampleTest", "LastTest")

    expect_file_selection({ "test/first_test.rb" => first, "test/last_test.rb" => last }, loads_trailing: false)
  end

  it "omits an independent Minitest file when a retained test expects an invalid constant name to raise" do
    first = minitest.sub("  def test_positive = assert(Sample.positive?)\n", "")
    first = first.sub("def test_calculate = assert_operator(Sample.calculate, :>=, 5)", <<~'RUBY'.chomp)
      def test_calculate
        assert_raises(NameError, EncodingError) { Object.const_defined?("\xFF") }
        assert_operator(Sample.calculate, :>=, 5)
      end
    RUBY
    last = minitest.sub("  def test_calculate = assert_operator(Sample.calculate, :>=, 5)\n", "").sub("SampleTest", "LastTest")

    expect_file_selection({ "test/first_test.rb" => first, "test/last_test.rb" => last }, loads_trailing: false)
  end

  it "preserves RSpec verdicts when a retained example reads the spec registry" do
    first = rspec.sub("describe Sample", 'describe "first"').sub(/  it\("is positive"\).*\n/, "")
    first = first.sub("be >= 5", "be >= (RSpec.world.example_groups.size > 1 ? 5 : 0)")
    last = rspec.sub("describe Sample", 'describe "last"').sub(/  it\("calculates"\).*\n/, "")
    with_load_audit do |environment, audit|
      with_project("spec/first_spec.rb" => first, "spec/last_spec.rb" => last) do |directory|
        base = capture(directory, environment: environment)
        write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
        commit(directory, "edit method")
        full = report(directory, base, environment: environment)
        selected = select_report(directory, base, "--reach-map-files", "spec/last_spec.rb", environment: environment)

        expect(selected.values_at("summary", "gaps")).to eq(full.values_at("summary", "gaps"))
        expect(baseline_count(selected)).to eq(1)
        expect(File.readlines(audit, chomp: true)).to include(File.realpath(File.join(directory, "spec/last_spec.rb")))
      end
    end
  end

  it "preserves RSpec verdicts when a retained example reads the subclasses of its absolute example group class" do
    first = rspec.sub("describe Sample", 'describe "first"').sub(/  it\("is positive"\).*\n/, "")
    first = first.sub("be >= 5", "be >= (::RSpec::Core::ExampleGroup.subclasses.size > 1 ? 5 : 0)")
    last = rspec.sub("describe Sample", 'describe "last"').sub(/  it\("calculates"\).*\n/, "")

    expect_file_selection({ "spec/first_spec.rb" => first, "spec/last_spec.rb" => last }, loads_trailing: true)
  end

  it "restarts from the invoking directory and runs a full baseline after failed narrowing" do
    first = minitest.sub("  def test_positive = assert(Sample.positive?)\n", "")
    first = first.sub(":>=, 5", ':>=, Object.const_defined?(["Last", "Test"].join) ? 5 : 99')
    first += <<~RUBY
      raise "test loading changed the environment" if ENV["RIPR_RETRY_FIXTURE_STATE"]
      ENV["RIPR_RETRY_FIXTURE_STATE"] = "started"
    RUBY
    last = <<~RUBY
      require "minitest/autorun"
      require "sample"
      class LastTest < Minitest::Test
        def test_positive = assert(Sample.positive?)
      end
    RUBY
    with_load_audit do |environment, audit|
      with_project("app/lib/sample.rb" => source, "app/test/first_test.rb" => first, "app/test/last_test.rb" => last) do |directory|
        app = File.join(directory, "app")
        base = capture(app, environment: environment)
        write(app, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))

        output, error, status = run(directory, "--since", base, "--reporter", "agent", "--profile", "--reach-map",
                                    ".ripr/reach-map.json", "--reach-map-files", "test/last_test.rb", "app", environment: environment)
        expect(status.exitstatus).to eq(0), error
        expect(error.scan("retrying with all test files").size).to eq(1)
        expect(baseline_count(JSON.parse(output))).to eq(2)
        expect(File.readlines(audit, chomp: true)).to include(File.realpath(File.join(app, "test/last_test.rb")))
        expect(File).to exist(File.join(app, ".ripr/report/profile.json"))
      end
    end
  end

  %w[minitest rspec].each do |framework|
    it "preserves #{framework} verdicts while only executing the affected baseline test" do
      files = framework == "minitest" ? { "test/sample_test.rb" => minitest } : { "spec/sample_spec.rb" => rspec }
      with_project(files) do |directory|
        base = capture(directory)
        write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
        commit(directory, "edit method") if framework == "rspec"

        selected = select_report(directory, base)
        expect(baseline_count(selected)).to eq(1)
        expect(File).not_to exist(File.join(directory, ".ripr/snapshot.json"))
        control = report(directory, base)
        expect(baseline_count(control)).to eq(2)
        expect(selected.values_at("summary", "gaps")).to eq(control.values_at("summary", "gaps"))
      end
    end
  end

  it "adds tests from a changed file with a known test body" do
    tests = minitest.sub("  def test_positive = assert(Sample.positive?)\n", "")
    other = <<~RUBY
      require "minitest/autorun"
      require "sample"
      class ChangedTest < Minitest::Test
        def test_positive = assert(Sample.positive?)
      end
    RUBY
    unrelated = other.sub("ChangedTest", "UnrelatedTest")
    with_project("test/first_test.rb" => tests, "test/changed_test.rb" => other, "test/unrelated_test.rb" => unrelated) do |directory|
      base = capture(directory)
      write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
      write(directory, "test/changed_test.rb", other.sub("Sample.positive?", "Sample.calculate >= 5"))
      expect(baseline_count(select_report(directory, base))).to eq(2)
    end
  end

  { "specify" => 2, "self.example" => 3 }.each do |declaration, count|
    it "runs #{count} baseline tests after editing an RSpec #{declaration} body" do
      first = <<~RUBY
        require "sample"
        RSpec.describe "original coverage" do
          it("returns a positive number") { expect(Sample.calculate).to be > 0 }
        end
      RUBY
      changed = <<~RUBY
        require "sample"
        RSpec.describe "edited coverage" do
          #{declaration}("checks the result") { expect(Sample.positive?).to be(true) }
        end
      RUBY
      unrelated = changed.sub("edited coverage", "independent coverage")
      files = { "spec/first_spec.rb" => first, "spec/changed_spec.rb" => changed, "spec/unrelated_spec.rb" => unrelated }
      with_project(files) do |directory|
        base = capture(directory)
        write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
        before_edit = report(directory, base)
        write(directory, "spec/changed_spec.rb", changed.sub("expect(Sample.positive?).to be(true)", "expect(Sample.calculate).to eq(6)"))

        selected = select_report(directory, base)
        FileUtils.rm_f(File.join(directory, ".ripr/snapshot.json"))
        full = report(directory, base)
        expect(baseline_count(selected)).to eq(count)
        expect(baseline_count(full)).to eq(3)
        expect(full.fetch("summary").fetch("killed")).to be > before_edit.fetch("summary").fetch("killed")
        expect(selected.values_at("summary", "gaps")).to eq(full.values_at("summary", "gaps"))
      end
    end
  end

  it "falls back to the full baseline when a changed method ran during load" do
    with_project("test/sample_test.rb" => minitest) do |directory|
      base = capture(directory)
      write(directory, "lib/sample.rb", source.sub("7 + 1", "8 + 1"))
      fallback = select_report(directory, base) do |diagnostic|
        expect(diagnostic).to include("reach-map fallback: a relevant method has unattributed reach or deferred execution")
      end
      expect(baseline_count(fallback)).to eq(2)
    end
  end

  it "falls back to the full baseline after a change to a test helper" do
    with_project("test/sample_test.rb" => minitest, "test/helper.rb" => "# helper\n") do |directory|
      base = capture(directory)
      write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
      write(directory, "test/helper.rb", "# changed\n")
      expect(baseline_count(select_report(directory, base))).to eq(2)
    end
  end

  { "at test loading" => false, "during tests" => true }.each do |phase, lazy|
    it "keeps verdicts current after an ignored Ruby helper changes #{phase}" do
      application = <<~RUBY
        module Sample
          def self.calculate(amount) = amount >= 2
          def self.positive? = true
        end
      RUBY
      import = 'require_relative "../support/generated_expectation"'
      tests = <<~RUBY
        require "minitest/autorun"
        require "sample"
        #{import unless lazy}

        class SampleTest < Minitest::Test
          def test_calculate = assert(Sample.calculate(4))

          def test_generated_expectation
            #{import if lazy}
            assert(GeneratedExpectation.allowed?)
          end
        end
      RUBY
      helper = "support/generated_expectation.rb"
      contents = "module GeneratedExpectation; def self.allowed? = Sample.positive?; end\n"
      files = { ".gitignore" => "/.ripr/\n/support/\n", ".ripr.yml" => "operators: [comparison]\n",
                "lib/sample.rb" => application, "test/sample_test.rb" => tests, helper => contents }

      with_project(files) do |directory|
        base = capture(directory)
        write(directory, "lib/sample.rb", application.sub("amount >= 2", "amount >= 3"))
        expect(baseline_count(select_report(directory, base))).to eq(1)
        cached = report(directory, base)
        expect(cached.fetch("summary")).to include("killed" => 0, "not_infected" => 1)

        write(directory, helper, contents.sub("Sample.positive?", "Sample.calculate(3)"))
        selected = select_report(directory, base)
        full = report(directory, base, "--full")
        expect(full.fetch("summary")).to include("killed" => 1, "not_infected" => 0)
        expect(selected.values_at("summary", "gaps")).to eq(full.values_at("summary", "gaps"))
        expect(selected.dig("run", "metrics")).to include("baseline_tests_run" => 2, "reused" => 0)
      end
    end
  end

  %i[setup baseline].each do |phase|
    it "reruns all tests when a Ruby dependency is restored after loading during #{phase}" do
      application = "module Sample; def self.adult?(value) = value >= 18; def self.independent = 5; end\n"
      import = 'require_relative "../.ripr/support"'
      tests = <<~RUBY
        require "minitest/autorun"
        require "sample"
        #{import if phase == :setup}
        class SampleTest < Minitest::Test
          def test_common = assert(Sample.adult?(21))
          def test_independent = assert_equal(5, Sample.independent)

          def test_optional
            #{import if phase == :baseline}
            assert Sample.adult?(19) if REACH_OPTIONAL_TEST
            assert true
          end
        end
      RUBY
      files = { ".ripr.yml" => "operators: [comparison]\n", "lib/sample.rb" => application, "test/sample_test.rb" => tests }
      with_project(files) do |directory|
        write(directory, ".ripr/support.rb", "REACH_OPTIONAL_TEST = true\n")
        dependency = File.realpath(File.join(directory, ".ripr/support.rb"))
        test = File.realpath(File.join(directory, "test/sample_test.rb"))
        load_line = tests.lines.index { |line| line.include?(import) } + 1
        Dir.mktmpdir("ripr-reach-replay-edit") do |outside|
          hook = File.join(outside, "edit.rb")
          marker = File.join(outside, "released")
          File.write(hook, <<~RUBY)
            if ARGV.include?("--reach-map") && !ENV["RIPR_RETRY_FULL_BASELINE"]
              TracePoint.new(:line) do |event|
                next unless event.path == #{test.dump} && !File.exist?(#{marker.dump})

                case event.lineno
                when #{load_line}
                  File.write(#{dependency.dump}, "REACH_OPTIONAL_TEST = false\\n")
                when #{load_line + 1}
                  File.write(#{dependency.dump}, "REACH_OPTIONAL_TEST = true\\n")
                  File.write(#{marker.dump}, "restored")
                end
              end.enable
            end
          RUBY
          environment = { "RUBYOPT" => "#{ENV.fetch('RUBYOPT', '')} -r#{hook}" }
          base = capture(directory, environment:)
          write(directory, "lib/sample.rb", application.sub(">= 18", ">= 19"))
          selected = select_report(directory, base, environment:) do |diagnostic|
            expected = if phase == :setup
                         "Ruby dependencies changed while loading tests"
                       else
                         "required input files changed during the selected baseline"
                       end
            expect(diagnostic).to include("reach-map fallback: #{expected}")
          end
          expect(File).to exist(marker)
          expect(baseline_count(selected)).to eq(3)
          expect(selected.dig("run", "metrics", "baseline_reach_map")).to be_nil
          full = report(directory, base, environment:)
          expect(full.fetch("summary")).to include("killed" => 1)
          expect(selected.values_at("summary", "gaps")).to eq(full.values_at("summary", "gaps"))

          if phase == :setup
            File.unlink(marker)
            program = 'require "ripr/cli"; exit Ripr::CLI.start'
            _, error, status = Open3.capture3(environment, RbConfig.ruby, "-e", program, "--", "--since", base,
                                              "--reach-map", ".ripr/reach-map.json", chdir: directory)
            expect(status.exitstatus).to eq(1), error
            expect(error).to include("Ruby dependencies changed while loading tests for the reach map")
          end
        end
      end
    end
  end

  %i[startup discovery execution].each do |phase|
    it "falls back when an external Ruby dependency loaded during #{phase} changes" do
      application = "module Sample; def self.calculate(amount) = amount >= 2; end\n"
      tests = <<~RUBY
        require "minitest/autorun"
        require "sample"
        #{'require ENV.fetch("RIPR_EXTERNAL_HELPER")' if phase == :discovery}
        class SampleTest < Minitest::Test
          def test_calculate = assert(Sample.calculate(4))
          def test_boundary
            #{'require ENV.fetch("RIPR_EXTERNAL_HELPER")' if phase == :execution}
            assert(Sample.calculate(3)) if CHECK_BOUNDARY
          end
        end
      RUBY
      files = { ".ripr.yml" => "operators: [comparison]\n", "lib/sample.rb" => application, "test/sample_test.rb" => tests }
      with_project(files) do |directory|
        Dir.mktmpdir("ripr-external-helper") do |external|
          helper = File.join(external, "expectation.rb")
          environment = { "RIPR_EXTERNAL_HELPER" => helper }
          environment["RUBYOPT"] = [ENV.fetch("RUBYOPT", nil), "-r#{helper}"].compact.join(" ") if phase == :startup
          File.write(helper, "CHECK_BOUNDARY = false\n")
          base = capture(directory, environment:)
          expect(File.read(File.join(directory, ".ripr/reach-map.json"))).not_to include(external)
          write(directory, "lib/sample.rb", application.sub(">= 2", ">= 3"))

          if phase != :execution
            stable = select_report(directory, base, environment:)
            expect(stable.dig("run", "metrics")).to include("baseline_reach_map" => true, "baseline_tests_run" => 1)
          end

          File.write(helper, "CHECK_BOUNDARY = true\n")
          full = report(directory, base, "--full", environment:)
          expect(full.fetch("summary")).to include("killed" => 1, "not_infected" => 0)
          selected = select_report(directory, base, environment:)
          expect(baseline_count(selected)).to eq(2)
          expect(selected.values_at("summary", "gaps")).to eq(full.values_at("summary", "gaps"))
        end
      end
    end
  end

  it "falls back when a Ruby helper was loaded through an alias outside the worktree" do
    application = <<~RUBY
      module Sample
        def self.calculate(amount) = amount >= 2
      end
    RUBY
    first = <<~RUBY
      require "minitest/autorun"
      require "sample"
      class FirstTest < Minitest::Test
        def test_calculate = assert(Sample.calculate(4))
      end
    RUBY
    last = <<~RUBY
      require "minitest/autorun"
      require "sample"
      class LastTest < Minitest::Test
        def test_boundary
          require ENV.fetch("RIPR_EXTERNAL_HELPER")
          assert(EXPECTATION.call)
        end
      end
    RUBY
    helper = "support/expectation.rb"
    files = { ".gitignore" => "/.ripr/\n/support/\n", ".ripr.yml" => "operators: [comparison]\n",
              "lib/sample.rb" => application, "test/first_test.rb" => first, "test/last_test.rb" => last,
              helper => "EXPECTATION = -> { true }\n" }
    with_project(files) do |directory|
      Dir.mktmpdir("ripr-external-alias") do |external|
        link = File.join(external, "expectation.rb")
        File.symlink(File.join(directory, helper), link)
        environment = { "RIPR_EXTERNAL_HELPER" => link }
        base = capture(directory, environment:)
        raw = File.read(File.join(directory, ".ripr/reach-map.json"))
        expect(raw).not_to include(external)
        expect(JSON.parse(raw)).to include("opaque_load" => true, "external_features" => nil)

        write(directory, "lib/sample.rb", application.sub(">= 2", ">= 3"))
        write(directory, helper, "EXPECTATION = -> { Sample.calculate(3) }\n")
        full = report(directory, base, "--full", environment:)
        expect(full.fetch("summary")).to include("killed" => 1, "not_infected" => 0)

        selected = select_report(directory, base, "--reach-map-files", "test/last_test.rb", environment:)
        expect(selected.values_at("summary", "gaps")).to eq(full.values_at("summary", "gaps"))
        expect(baseline_count(selected)).to eq(2)
      end
    end
  end

  it "falls back after a lazily required symlink changes its relative dependencies" do
    application = <<~RUBY
      module Sample
        def self.calculate(amount) = amount >= 2
      end
    RUBY
    tests = <<~RUBY
      require "minitest/autorun"
      require "sample"

      class SampleTest < Minitest::Test
        def test_calculate = assert(Sample.calculate(4))

        def test_boundary
          require_relative "../support/expectation"
          assert(EXPECTATION.call)
        end
      end
    RUBY
    files = { ".gitignore" => "/.ripr/\n/support/\n", ".ripr.yml" => "operators: [comparison]\n",
              "lib/sample.rb" => application, "test/sample_test.rb" => tests }
    with_project(files) do |directory|
      { "original" => "true", "updated" => "Sample.calculate(3)" }.each do |name, expectation|
        write(directory, "support/#{name}/expectation.rb", "require_relative 'setting'\n")
        write(directory, "support/#{name}/setting.rb", "EXPECTATION = -> { #{expectation} }\n")
      end
      link = File.join(directory, "support/expectation.rb")
      File.symlink("original/expectation.rb", link)
      base = capture(directory)
      write(directory, "lib/sample.rb", application.sub(">= 2", ">= 3"))
      expect(baseline_count(select_report(directory, base))).to eq(1)

      FileUtils.ln_sf("updated/expectation.rb", link)
      selected = select_report(directory, base)
      full = report(directory, base, "--full")
      expect(full.fetch("summary")).to include("killed" => 1, "not_infected" => 0)
      expect(selected.values_at("summary", "gaps")).to eq(full.values_at("summary", "gaps"))
      expect(baseline_count(selected)).to eq(2)
    end
  end

  it "falls back to the full baseline on an environment change" do
    with_project("test/sample_test.rb" => minitest) do |directory|
      base = capture(directory)
      write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
      fallback = select_report(directory, base, environment: { "RIPR_SELECT_TEST_ENV" => "changed" }) do |diagnostic|
        expect(diagnostic).to include("reach-map fallback: project structure or boot inputs changed")
      end
      expect(baseline_count(fallback)).to eq(2)
    end
  end

  it "selects baseline tests with a version 3 map" do
    with_project("test/sample_test.rb" => minitest) do |directory|
      base = capture(directory)
      artifact = File.join(directory, ".ripr/reach-map.json")
      data = JSON.parse(File.read(artifact)).merge("version" => 3).except("test_load_order")
      File.write(artifact, JSON.generate(data))
      write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))

      expect(baseline_count(select_report(directory, base, "--reach-map-files", "test/*_test.rb"))).to eq(1)
    end
  end

  it "runs the full baseline for class-body changes, stale maps, and malformed reach data" do
    with_project("test/sample_test.rb" => minitest) do |directory|
      base = capture(directory)
      artifact = File.join(directory, ".ripr/reach-map.json")
      original = JSON.parse(File.read(artifact))
      write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2").sub("START = startup", "START = startup + 1"))
      expect(baseline_count(select_report(directory, base))).to eq(2)

      write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
      File.write(artifact, JSON.generate(original.merge("base" => "stale")))
      stale = select_report(directory, base) do |diagnostic|
        expect(diagnostic).to include("reach-map fallback: artifact base or project does not match")
      end
      expect(baseline_count(stale)).to eq(2)
      File.write(artifact, JSON.generate(original.merge("test_order" => ["stranger"])))
      expect(baseline_count(select_report(directory, base))).to eq(2)
    end
  end

  it "falls back to a full baseline when a cached reach map fails validation" do
    secondary = "module Secondary\n  def self.calculate = 1 + 1\nend\n"
    with_project("test/sample_test.rb" => minitest, "lib/secondary.rb" => secondary) do |directory|
      base = capture(directory)
      artifact = File.join(directory, ".ripr/reach-map.json")
      map = JSON.parse(File.read(artifact))
      write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
      write(directory, "lib/secondary.rb", secondary.sub("1 + 1", "2 + 1"))
      expect(baseline_count(select_report(directory, base))).to eq(1)
      full = report(directory, base)
      expect(baseline_count(full)).to eq(2)

      calculation = "SampleTest#test_calculate"
      positive = "SampleTest#test_positive"
      reach = map.fetch("reach")
      tests = map.fetch("tests")
      changes = {
        "unsupported format" => [{ "version" => map.fetch("version") + 1 }, "artifact version is unsupported"],
        "opaque load" => [{ "opaque_load" => true }, "the recorded baseline made an opaque observation"],
        "unknown database inputs" => [{ "database_inputs" => nil }, "Rails database inputs changed or are unknown"],
        "stale test location" => [{ "tests" => tests.merge(calculation => tests.fetch(calculation).merge("line" => 3)) },
                                  "discovered tests changed"],
        "incomplete test order" => [{ "test_order" => [calculation] }, "artifact has invalid reach or test IDs"],
        "obsolete test ID" => [{ "reach" => reach.merge(reach.key([positive]) => ["SampleTest#test_removed"]) },
                               "artifact has invalid reach or test IDs"],
        "truncated method digest" => [{ "method_hashes" => map.fetch("method_hashes").merge(reach.key([calculation]) => "truncated") },
                                      "source or method inventory changed"],
        "stale source digest" => [{ "sources" => map.fetch("sources").merge("lib/sample.rb" => "0" * 64) },
                                  "recorded source content does not match the base"]
      }
      changes.each do |label, (overrides, reason)|
        aggregate_failures(label) do
          File.write(artifact, JSON.generate(map.merge(overrides)))
          result = select_report(directory, base) do |diagnostic|
            expect(diagnostic).to include("reach-map fallback: #{reason}")
          end
          expect(baseline_count(result)).to eq(2), "Expected a full baseline for #{label}, got #{baseline_count(result)} tests"
          expect(result.values_at("summary", "gaps")).to eq(full.values_at("summary", "gaps"))
        end
      end
    end
  end

  it "runs the full baseline when a requested reach map is missing" do
    with_project("test/sample_test.rb" => minitest) do |directory|
      base = capture(directory)
      write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
      expect(baseline_count(select_report(directory, base))).to eq(1)
      full = report(directory, base)
      expect(baseline_count(full)).to eq(2)
      expect(baseline_count(report(directory, base))).to eq(0)

      File.unlink(File.join(directory, ".ripr/reach-map.json"))
      fallback = select_report(directory, base) do |diagnostic|
        expect(diagnostic).to include("reach-map fallback: artifact is missing or too large")
      end
      expect(baseline_count(fallback)).to eq(2)
      expect(fallback.values_at("summary", "gaps")).to eq(full.values_at("summary", "gaps"))
    end
  end

  it "runs the full baseline for static, test-diff, and explicit mutation selection" do
    with_project("test/sample_test.rb" => minitest) do |directory|
      base = capture(directory)
      write(directory, "lib/sample.rb", source.sub("3 >= 2", "4 >= 2"))
      selected = select_report(directory, base)
      expect(baseline_count(selected)).to eq(1)
      id = selected.fetch("gaps").first.fetch("id")
      snapshot = File.join(directory, ".ripr/snapshot.json")

      [["--static"], ["--include-tests-diff"], ["--only", id]].each do |options|
        aggregate_failures(options.first) do
          FileUtils.rm_f(snapshot)
          fallback = select_report(directory, base, *options) do |diagnostic|
            expect(diagnostic).to include("reach-map fallback: run options require the full baseline")
          end
          expect(baseline_count(fallback)).to eq(2)

          FileUtils.rm_f(snapshot)
          full = report(directory, base, *options)
          expect(fallback.values_at("summary", "gaps")).to eq(full.values_at("summary", "gaps"))
        end
      end
    end
  end

  it "runs the full baseline after edits outside the recorded project" do
    files = { "app/lib/sample.rb" => source, "app/test/sample_test.rb" => minitest, "lib/sibling.rb" => "# original\n" }
    with_project(files) do |directory|
      app = File.join(directory, "app")
      base = capture(app)
      write(app, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
      expect(baseline_count(select_report(app, base))).to eq(1)
      write(directory, "lib/sibling.rb", "# changed\n")
      fallback = select_report(app, base) do |diagnostic|
        expect(diagnostic).to include("reach-map fallback: repository paths outside the reach map changed")
      end
      expect(baseline_count(fallback)).to eq(2)
    end
  end

  %w[none all].each do |coverage|
    it "uses the ordinary baseline when the reach map selects #{coverage} of the tests" do
      tests = if coverage == "all"
                minitest.sub("assert(Sample.positive?)", "assert_equal(5, Sample.calculate)")
              else
                minitest.sub("assert_operator(Sample.calculate, :>=, 5)", "assert(Sample.positive?)")
              end
      with_project("test/sample_test.rb" => tests) do |directory|
        base = capture(directory)
        write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 1"))
        fallback = select_report(directory, base) do |diagnostic|
          expect(diagnostic).to include("reach-map fallback: the map cannot narrow this baseline")
        end
        expect(baseline_count(fallback)).to eq(2)
        expect(File).to exist(File.join(directory, ".ripr/snapshot.json"))
      end
    end
  end

  it "runs a fresh full baseline when the reduced baseline fails" do
    changed_source = source.sub("3 + 2", "(@seed || 0) + 2").sub("START = startup", "START = startup\n  def self.seed = (@seed = 3)")
    tests = minitest.sub("def test_positive = assert(Sample.positive?)", "def test_a_seed = Sample.seed")
    with_project("lib/sample.rb" => changed_source, "test/sample_test.rb" => tests) do |directory|
      base = capture(directory)
      write(directory, "lib/sample.rb", changed_source.sub("(@seed || 0) + 2", "(@seed || 0) + 3"))
      result = select_report(directory, base) do |diagnostic|
        expect(diagnostic).to include("reach-map fallback: the selected baseline failed or had incomplete observations")
      end
      expect(baseline_count(result)).to eq(2)
      expect(result.dig("run", "metrics", "baseline_reach_map")).to be_nil
      expect(File).to exist(File.join(directory, ".ripr/snapshot.json"))
    end
  end

  it "runs the full baseline when selected tests load a new Ruby dependency" do
    calculation = <<~RUBY.chomp
      def self.calculate
        require_relative "../support/optional" if false
        3 + 2
      end
    RUBY
    before = source.sub("def self.calculate = 3 + 2", calculation)
    files = {
      "lib/sample.rb" => before,
      "support/optional.rb" => "OPTIONAL_HELPER_LOADED = true\n",
      "test/first_test.rb" => minitest.sub("  def test_positive = assert(Sample.positive?)\n", ""),
      "test/last_test.rb" => <<~RUBY
        require "minitest/autorun"
        require "sample"
        class TrailingTest < Minitest::Test
          def test_dependency
            refute defined?(OPTIONAL_HELPER_LOADED), "optional helper changed what the later test observes"
          end
        end
      RUBY
    }
    with_project(files) do |directory|
      base = capture(directory)
      write(directory, "lib/sample.rb", before.sub("if false", "if true"))
      flags = ["--since", base, "--scope", "method", "--reporter", "agent"]
      _, full_error, full_status = run(directory, *flags)
      expect(full_status.exitstatus).to eq(4), full_error
      expect(full_error).to include("optional helper changed what the later test observes")

      [[], %w[--reach-map-files test/last_test.rb]].each do |options|
        _, error, status = run(directory, *flags, "--reach-map", ".ripr/reach-map.json", *options)
        expect(status.exitstatus).to eq(4), error
        expect(error).to include("optional helper changed what the later test observes")
      end
    end
  end

  it "runs the full baseline when selected tests first load a worktree alias" do
    calculation = <<~RUBY.chomp
      def self.calculate
        require ENV.fetch("RIPR_EXTERNAL_HELPER") if false
        3 + 2
      end
    RUBY
    before = source.sub("def self.calculate = 3 + 2", calculation)
    tests = minitest.sub("assert(Sample.positive?)", 'refute(defined?(LOADED_VIA_ALIAS), "external helper changed the test")')
    helper = "support/expectation.rb"
    with_project("lib/sample.rb" => before, "test/sample_test.rb" => tests, helper => "LOADED_VIA_ALIAS = true\n") do |directory|
      Dir.mktmpdir("ripr-external-alias") do |external|
        link = File.join(external, "expectation.rb")
        File.symlink(File.join(directory, helper), link)
        environment = { "RIPR_EXTERNAL_HELPER" => link }
        base = capture(directory, environment:)
        write(directory, "lib/sample.rb", before.sub("if false", "if true"))
        flags = ["--since", base, "--scope", "method", "--reporter", "agent"]

        _, full_error, full_status = run(directory, *flags, environment:)
        expect(full_status.exitstatus).to eq(4), full_error
        expect(full_error).to include("external helper changed the test")

        _, error, status = run(directory, *flags, "--reach-map", ".ripr/reach-map.json", environment:)
        expect(status.exitstatus).to eq(4), error
        expect(error).to include("external helper changed the test")
      end
    end
  end

  it "runs the full baseline when the selected baseline changes an already loaded Ruby dependency" do
    calculate = <<~RUBY.chomp
      def self.calculate
        File.write("support/helper.rb", "# changed") if 3 < 2
        3 + 2
      end
    RUBY
    original = source.sub("def self.calculate = 3 + 2", calculate)
    files = { ".gitignore" => "/.ripr/\n/support/\n", "lib/sample.rb" => original,
              "support/helper.rb" => "# original",
              "test/sample_test.rb" => "require_relative '../support/helper'\n#{minitest}" }
    with_project(files) do |directory|
      base = capture(directory)
      write(directory, "lib/sample.rb", original.sub("3 < 2", "1 < 2"))

      result = select_report(directory, base) do |diagnostic|
        expect(diagnostic).to include("required input files changed during the selected baseline")
      end
      expect(baseline_count(result)).to eq(2)
    end
  end

  it "keeps a reduced baseline when selected tests load a recorded Ruby dependency" do
    original = source.sub("def self.calculate = 3 + 2",
                          'def self.calculate; require_relative "../support/optional"; 3 + OPTIONAL_ADDEND; end')
    files = { "lib/sample.rb" => original, "support/optional.rb" => "OPTIONAL_ADDEND = 2\n", "test/sample_test.rb" => minitest }
    with_project(files) do |directory|
      base = capture(directory)
      write(directory, "lib/sample.rb", original.sub("3 + OPTIONAL_ADDEND", "4 + OPTIONAL_ADDEND"))
      selected = select_report(directory, base)
      full = report(directory, base)
      expect(selected.dig("run", "metrics")).to include("baseline_tests_run" => 1, "baseline_reach_map" => true)
      expect(selected.values_at("summary", "gaps")).to eq(full.values_at("summary", "gaps"))
    end
  end
  [nil, "require"].each do |loader|
    it "keeps tests that inspect source directly with the #{loader || 'default'} loader" do
      observer = 'assert_includes(File.read("lib/sample.rb"), "3 + 2")'
      tests = minitest.sub("assert(Sample.positive?)", observer)
      with_project("test/sample_test.rb" => tests) do |directory|
        environment = { "RIPR_LOADER" => loader }
        base = capture(directory, environment: environment)
        write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
        _, error, status = run(directory, "--since", base, "--reach-map", ".ripr/reach-map.json", environment: environment)
        expect(status.exitstatus).to eq(4), error
        expect(error).to include("baseline failed")
      end
    end
  end

  it "selects opaque tests without running unrelated tests" do
    tests = minitest.sub("assert(Sample.positive?)", 'assert_includes(File.read("lib/sample.rb"), "module Sample")')
                    .sub("end\n", "  def test_unrelated = assert(Sample.positive?)\nend\n")
    with_project("test/sample_test.rb" => tests) do |directory|
      base = capture(directory)
      map = JSON.parse(File.read(File.join(directory, ".ripr/reach-map.json")))
      expect(map.fetch("opaque_tests")).to eq(["SampleTest#test_positive"])
      write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
      result = select_report(directory, base)
      expect(baseline_count(result)).to eq(2)
      expect(result.dig("run", "metrics", "baseline_reach_map")).to be(true)
    end
  end

  {
    "reads" => "MEMOIZED_SOURCE = File.binread('lib/sample.rb')",
    "yields" => "MEMOIZED_SOURCE = +''\nFile.foreach('lib/sample.rb') { |line| MEMOIZED_SOURCE << line }"
  }.each do |operation, setup|
    it "runs the full baseline if an operation #{operation} source during test loading" do
      tests = minitest.sub("class SampleTest < Minitest::Test", "#{setup}\nclass SampleTest < Minitest::Test")
                      .sub("assert(Sample.positive?)", "assert_includes(MEMOIZED_SOURCE, '3 + 2')")
      with_project("test/sample_test.rb" => tests) do |directory|
        base = capture(directory)
        write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
        _, error, status = run(directory, "--since", base, "--reach-map", ".ripr/reach-map.json")
        expect(status.exitstatus).to eq(4), error
        expect(error).to include("baseline failed")
      end
    end
  end

  { "[]" => "Dir['inputs/*.txt']", "glob" => "Dir.glob('inputs/*.txt')" }.to_a.product([false, true]).each do |(method, call), wrapped|
    it "runs the full baseline after a #{wrapped ? 'wrapped' : 'built-in'} Dir.#{method} listing changes" do
      tests = minitest.sub("class SampleTest < Minitest::Test", "INPUTS = #{call}\nclass SampleTest < Minitest::Test")
                      .sub("assert(Sample.positive?)", "assert_includes(INPUTS, 'inputs/first.txt')")
      files = { ".gitignore" => "/.ripr/\n/inputs/\n", "inputs/first.txt" => "", "test/sample_test.rb" => tests }
      if wrapped
        files["wrap-dir.rb"] = <<~RUBY
          Dir.singleton_class.prepend(Module.new do
            def #{method}(...)
              super
            end
          end)
        RUBY
      end
      with_project(files) do |directory|
        environment = if wrapped
                        options = [ENV.fetch("RUBYOPT", nil), "-r#{File.realpath(File.join(directory, 'wrap-dir.rb'))}"].compact
                        { "RUBYOPT" => options.join(" ") }
                      else
                        {}
                      end
        base = capture(directory, environment: environment)
        write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
        expect(baseline_count(select_report(directory, base, environment: environment))).to eq(1)

        write(directory, "inputs/second.txt", "")
        result = select_report(directory, base, environment: environment) do |diagnostic|
          expect(diagnostic).to include("test discovery or load-time reach changed")
        end
        expect(baseline_count(result)).to eq(2)
      end
    end
  end

  { "Pathname" => 'Pathname.new("settings.txt").read',
    "more than 10,000 reads" => '10_001.times { File.size("settings.txt") }' }.each do |description, statement|
    it "selects tests after loading reads a file with #{description}" do
      files = { "settings.txt" => "one", "test/sample_test.rb" => "require 'pathname'\n#{statement}\n#{minitest}" }
      with_project(files) do |directory|
        base = capture(directory)
        write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
        expect(baseline_count(select_report(directory, base))).to eq(1)

        write(directory, "settings.txt", "three")
        result = select_report(directory, base) do |diagnostic|
          expect(diagnostic).to include("test discovery or load-time reach changed")
        end
        expect(baseline_count(result)).to eq(2)
      end
    end
  end

  it "keeps tests that inspect source through Pathname, subprocesses, or copy_stream" do
    observers = [
      'assert_includes(Pathname.new("lib/sample.rb").read, "3 + 2")',
      'assert(system("grep", "-qF", "3 + 2", "lib/sample.rb"))',
      'buffer = StringIO.new; IO.copy_stream("lib/sample.rb", buffer); assert_includes(buffer.string, "3 + 2")'
    ]
    observers.each do |observer|
      tests = "require 'pathname'\nrequire 'stringio'\n#{minitest.sub('assert(Sample.positive?)', "(#{observer})")}"
      with_project("test/sample_test.rb" => tests) do |directory|
        base = capture(directory)
        write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
        _, error, status = run(directory, "--since", base, "--reach-map", ".ripr/reach-map.json")
        expect(status.exitstatus).to eq(4), error
      end
    end
  end

  it "keeps tests that inspect source through a library file reader" do
    observer = 'assert_includes(Reader.source("lib/sample.rb"), "3 + 2")'
    tests = minitest.sub("assert(Sample.positive?)", observer)
    Dir.mktmpdir("ripr-external-reader") do |library|
      write(library, "adapter.rb", <<~RUBY)
        module Adapter
          def self.read(path, hops = 24)
            return File.binread(path) if hops.zero?

            read(path, hops - 1)
          end
        end
      RUBY
      write(library, "reader.rb", "require_relative 'adapter'; module Reader; def self.source(path) = Adapter.read(path); end")
      options = [ENV.fetch("RUBYOPT", nil), "-r#{File.join(library, 'reader.rb')}"].compact
      environment = { "RUBYOPT" => options.join(" ") }

      with_project("test/sample_test.rb" => tests) do |directory|
        base = capture(directory, environment:)
        map = JSON.parse(File.read(File.join(directory, ".ripr/reach-map.json")))
        expect(map).to include("opaque_load" => false, "opaque_tests" => ["SampleTest#test_positive"])

        write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
        _, error, status = run(directory, "--since", base, "--reach-map", ".ripr/reach-map.json", environment:)
        expect(status.exitstatus).to eq(4), error
        expect(error).to include("baseline failed")
      end
    end
  end

  { "the test thread" => ["ScriptRunner.run", 2],
    "a background thread" => ["Thread.new { ScriptRunner.run }.value", 3] }.each do |thread, (execution, count)|
    it "keeps tests that execute an untracked Ruby file through a library on #{thread}" do
      tests = minitest.sub("assert(Sample.positive?)", "assert(#{execution})")
                      .sub("  def test_positive", "  def test_unrelated = assert(Sample.positive?)\n  def test_positive")
      Dir.mktmpdir("ripr-external-script-runner") do |library|
        write(library, "runner.rb", 'module ScriptRunner; def self.run = Kernel.load("fixtures/check.rb", true); end')
        preload = File.realpath(File.join(library, "runner.rb"))
        environment = { "RUBYOPT" => [ENV.fetch("RUBYOPT", nil), "-r#{preload}"].compact.join(" ") }
        files = { ".gitignore" => "/.ripr/\n/fixtures/\n",
                  "test/sample_test.rb" => tests, "fixtures/check.rb" => "# Initial check\n" }

        with_project(files) do |directory|
          base = capture(directory, environment:)
          write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
          expect(baseline_count(select_report(directory, base, environment:))).to eq(count)

          write(directory, "fixtures/check.rb", "raise 'changed check'\n")

          _, error, status = run(directory, "--since", base, "--reach-map", ".ripr/reach-map.json", environment:)
          expect(status.exitstatus).to eq(4), error
          expect(error).to include("baseline failed", "changed check")
        end
      end
    end
  end

  it "keeps tests that inspect source through an anonymous file handle" do
    observer = 'File.open("lib/sample.rb") { |file| assert_includes(File.new(file.fileno, autoclose: false).read, "3 + 2") }'
    tests = minitest.sub("assert(Sample.positive?)", observer)
    with_project("test/sample_test.rb" => tests) do |directory|
      base = capture(directory)
      write(directory, "lib/sample.rb", source.sub("3 + 2", "4 + 2"))
      _, error, status = run(directory, "--since", base, "--reach-map", ".ripr/reach-map.json")
      expect(status.exitstatus).to eq(4), error
    end
  end
end
