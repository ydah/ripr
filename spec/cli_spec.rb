# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"
require "tmpdir"
require "fileutils"

RSpec.describe "ripr command" do
  let(:executable) { File.expand_path("../exe/ripr", __dir__) }
  let(:fixture) { File.expand_path("../test/fixtures/projects/minitest_basic", __dir__) }

  def command(*args, directory: fixture, env: {})
    Open3.capture3(env, RbConfig.ruby, executable, *args, chdir: directory)
  end

  it "reports analysis and instrumentation warnings and counts excluded static variants across files" do
    Dir.mktmpdir("ripr-planning-warnings") do |directory|
      FileUtils.mkdir_p(File.join(directory, "lib"))
      File.write(File.join(directory, "lib/threshold.rb"), <<~RUBY)
        ENABLED = true
        class << Object.new
          def active?(score) = score >= 18
        end
      RUBY
      File.write(File.join(directory, "lib/label.rb"), <<~'RUBY')
        VERBOSE = false
        def label(score)
          text = <<~TEXT
            #{score >= 18}
          TEXT
          text
        end
      RUBY

      output, error, status = command("list", "mutants", "--operators", "comparison,boolean_literal", "--reporter", "agent",
                                      directory:)

      expect(status).to be_success, error
      expect(JSON.parse(output).fetch("summary")).to include("static" => 2)
      warnings = error.lines.grep(/\Aripr: /)
      expect(warnings).to contain_exactly("ripr: lib/label.rb: excluded 1 unsupported instrumentation sites\n",
                                          "ripr: lib/threshold.rb:2: skipped unsupported singleton receiver\n")
    end
  end

  it "selects existing source paths literally and still expands glob arguments" do
    Dir.mktmpdir("ripr-literal-paths") do |directory|
      { "lib/a[1]/first.rb" => "def first(age) = age >= 18\n", "lib/b/g[1].rb" => "def second(age) = age >= 21\n" }.each do |path, source|
        FileUtils.mkdir_p(File.join(directory, File.dirname(path)))
        File.write(File.join(directory, path), source)
      end
      files = lambda do |*paths|
        _, error, status = command("list", "mutants", "--operators", "comparison", "--reporter", "json", "--report-dir", "out", *paths,
                                   directory:)
        expect(status).to be_success, error
        JSON.parse(File.read(File.join(directory, "out/mutation.json"))).fetch("files").keys
      end

      expect(files.call("lib/a[1]")).to eq(["lib/a[1]/first.rb"])
      expect(files.call("lib/b/g[1].rb")).to eq(["lib/b/g[1].rb"])
      expect(files.call("lib/*/*.rb")).to contain_exactly("lib/a[1]/first.rb", "lib/b/g[1].rb")
    end
  end

  it "restores runtime state, loaders, output, and the caller's environment after a boot failure" do
    Dir.mktmpdir("ripr-boot-cleanup") do |directory|
      FileUtils.mkdir_p(File.join(directory, "lib"))
      File.write(File.join(directory, "lib/sample.rb"), "def adult?(age); age >= 18; end\n")
      File.write(File.join(directory, "boot.rb"), <<~RUBY)
        raise "ripr flag missing" unless ENV["RIPR"] == "1"
        puts "boot diagnostic"
        STDOUT.puts "descriptor diagnostic"
        Ripr::R.current_test = "loading"
        Ripr::R.activate("loading", 1)
        raise "boot failed"
      RUBY
      program = <<~RUBY
        require "json"
        require "stringio"
        require "ripr"
        require "ripr/config"
        require "ripr/engine/runner"

        results = [nil, "caller"].map do |previous|
          previous ? ENV["RIPR"] = previous : ENV.delete("RIPR")
          stream = StringIO.new
          $stdout = stream
          failure = begin
            config = Ripr::Config.load({ operators: ["comparison"], boot: "boot.rb", jobs: 1 })
            Ripr::Engine::Runner.new(config).call
          rescue => error
            error.message
          end
          { "failure" => failure, "environment" => ENV["RIPR"],
            "loaders" => Ripr::Loader.active_loaders.size, "probe" => Ripr::R.probe,
            "current_test" => Ripr::R.current_test,
            "variant" => Ripr::R.bin("loading", 1, 2) { |_, _, variant| variant },
            "stdout_restored" => $stdout.equal?(stream), "captured" => stream.string }
        end
        STDOUT.write(JSON.generate(results))
      RUBY
      output, error, status = Open3.capture3(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__),
                                             "-e", program, chdir: directory)

      expect(status.exitstatus).to eq(0), error
      expected = { "failure" => "boot failed", "loaders" => 0, "probe" => nil, "current_test" => nil,
                   "variant" => 0, "stdout_restored" => true, "captured" => "" }
      expect(JSON.parse(output)).to eq([expected.merge("environment" => nil), expected.merge("environment" => "caller")])
      expect(error.lines).to eq(["boot diagnostic\n", "descriptor diagnostic\n"] * 2)
    end
  end

  it "loads project helpers from lib, test, and spec when tests use ordinary requires" do
    Dir.mktmpdir("ripr-test-load-path") do |directory|
      FileUtils.mkdir_p(%w[lib test spec].map { |path| File.join(directory, path) })
      File.write(File.join(directory, "lib/sample.rb"), "module Sample; def self.adult?(age); age >= 18; end; end\n")
      File.write(File.join(directory, "test/test_helper.rb"), "require 'minitest/autorun'\nrequire 'sample'\n")
      File.write(File.join(directory, "spec/fixture_helper.rb"), "FIXTURE_AGE = 18\n")
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "test_helper"
        require "fixture_helper"
        class LoadPathTest < Minitest::Test
          def test_boundary
            assert Sample.adult?(FIXTURE_AGE)
          end
        end
      RUBY

      output, error, status = command("--full", "--jobs", "1", "--operators", "comparison", "--reporter", "agent", directory: directory)
      expect(status.exitstatus).to eq(0), error
      expect(JSON.parse(output).fetch("summary")).to include("killed" => 1, "survived" => 0, "error" => 0)
    end
  end

  it "explains when no test files or runnable tests are available" do
    Dir.mktmpdir("ripr-missing-tests") do |directory|
      FileUtils.mkdir_p(%w[lib test].map { |path| File.join(directory, path) })
      File.write(File.join(directory, "lib/sample.rb"), "def adult?(age); age >= 18; end\n")
      arguments = %w[--full --operators comparison --framework minitest]

      output, error, status = command(*arguments, directory: directory)
      expect(status.exitstatus).to eq(1)
      expect(output).to be_empty
      expect(error).to include("no test files found; name them with --tests GLOB")

      File.write(File.join(directory, "test/empty_test.rb"), "require 'minitest/autorun'\n")
      output, error, status = command(*arguments, directory: directory)
      expect(status.exitstatus).to eq(4)
      expect(output).to be_empty
      expect(error).to include("no tests were discovered in test/empty_test.rb; name the test files with --tests GLOB")
    end
  end

  {
    "minitest" => ["test/sample_test.rb", "class SampleTest < Minitest::Test; def test_adult = assert(check(18)); end"],
    "rspec" => ["spec/sample_spec.rb", "RSpec.describe('check') { it('accepts 18') { expect(check(18)).to be(true) } }"]
  }.each do |framework, (path, test)|
    it "counts a mutation that makes a #{framework} test exit with a failure as detected" do
      Dir.mktmpdir("ripr-exit") do |directory|
        FileUtils.mkdir_p([File.join(directory, "lib"), File.join(directory, File.dirname(path))])
        File.write(File.join(directory, "lib/sample.rb"), "def check(age) = age >= 18 || exit(false)\n")
        File.write(File.join(directory, path), "require 'sample'\n#{test}\n")

        output, error, status = command("--full", "--framework", framework, "--operators", "comparison", "--reporter", "agent-v2",
                                        directory: directory)
        expect(status).to be_success, error
        expect(JSON.parse(output).fetch("summary")).to include("killed" => 1, "error" => 0)
      end
    end
  end

  it "warns about tracked files that the tests leave changed, also when the baseline fails" do
    Dir.mktmpdir("ripr-changed-files") do |directory|
      %w[lib test].each { |path| FileUtils.mkdir_p(File.join(directory, path)) }
      File.write(File.join(directory, "lib/sample.rb"), "def adult?(age); age >= 18; end\n")
      %w[draft.txt kept.txt result.txt].each { |name| File.write(File.join(directory, name), "original\n") }
      write_test = lambda do |expected|
        File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
          require "minitest/autorun"
          require "sample"
          class SampleTest < Minitest::Test
            def test_adult
              File.write("result.txt", "changed", mode: "a")
              File.write("untracked.txt", "new")
              assert_equal #{expected}, adult?(18)
            end
          end
        RUBY
      end
      write_test.call(true)
      git = ["git", "-C", directory, "-c", "user.name=t", "-c", "user.email=t@example.com"]
      system(*git, "init", "-q", exception: true)
      system(*git, "add", ".", exception: true)
      system(*git, "commit", "-qm", "init", exception: true)
      File.write(File.join(directory, "draft.txt"), "edited before the run\n")

      [[true, 0], [false, 4]].each do |expected, code|
        write_test.call(expected)
        _, error, status = command("--full", "--operators", "comparison", directory: directory)
        expect(status.exitstatus).to eq(code), error
        expect(error).to include("ripr: 1 tracked files changed during the run: result.txt")
      end
    end
  end

  it "warns about new files, including ignored ones, that a mutation leaves behind" do
    Dir.mktmpdir("ripr-new-files") do |directory|
      %w[lib test].each { |path| FileUtils.mkdir_p(File.join(directory, path)) }
      File.write(File.join(directory, "lib/sample.rb"), <<~RUBY)
        def save(path, enabled)
          return :skipped unless enabled

          File.write(path, "x")
          File.write("ignored.log", "x")
        end
      RUBY
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require "sample"
        class SampleTest < Minitest::Test
          def test_skip = assert_equal(:skipped, save("leftover.txt", false))
        end
      RUBY
      File.write(File.join(directory, ".gitignore"), "*.log\n")
      File.write(File.join(directory, "present.txt"), "before the run")
      system("git", "-C", directory, "init", "-q", exception: true)

      2.times do |index|
        _, error, status = command("--full", directory: directory)
        expect(status).to be_success, error
        warning = "ripr: 2 new untracked files or directories remain after the run: ignored.log, leftover.txt\n"
        index.zero? ? expect(error).to(include(warning)) : expect(error).not_to(include("untracked files"))
      end
    end
  end

  it "stops without an error when the reader of the output has ended" do
    Dir.mktmpdir("ripr-broken-pipe") do |directory|
      FileUtils.mkdir_p(File.join(directory, "lib"))
      [1, 2_000].each do |count|
        File.write(File.join(directory, "lib/sample.rb"), "def values(x)\n#{"  x > 1\n" * count}end\n")
        reader, writer = IO.pipe
        reader.close
        error_path = File.join(directory, "error.txt")
        pid = Process.spawn(RbConfig.ruby, File.expand_path("../exe/ripr", __dir__), "list", "mutants",
                            chdir: directory, out: writer, err: error_path)
        writer.close
        _, status = Process.wait2(pid)
        expect(File.read(error_path).lines.grep_v(/planned mutations/)).to be_empty
        expect(status.exitstatus).to eq(141)
      end
    end
  end

  it "warns when YJIT is enabled for the whole run" do
    skip "this Ruby has no YJIT" unless defined?(RubyVM::YJIT)

    Dir.mktmpdir("ripr-yjit") do |directory|
      %w[lib test].each { |path| FileUtils.mkdir_p(File.join(directory, path)) }
      File.write(File.join(directory, "lib/sample.rb"), "def adult?(age); age >= 18; end\n")
      File.write(File.join(directory, "test/sample_test.rb"),
                 "require 'sample'\nclass SampleTest < Minitest::Test; def test_adult = assert(adult?(18)); end\n")

      errors = %w[--yjit --disable-yjit].map do |option|
        env = { "RUBYOPT" => [ENV.fetch("RUBYOPT", nil), option].compact.join(" ") }
        _, error, status = command("--full", "--operators", "comparison", directory: directory, env: env)
        expect(status).to be_success, error
        error
      end
      expect(errors.map { |error| error.include?("ripr: YJIT is enabled") }).to eq([true, false])
    end
  end

  it "keeps the report and the exit code when the tests register exit hooks" do
    Dir.mktmpdir("ripr-exit-hooks") do |directory|
      %w[lib test].each { |path| FileUtils.mkdir_p(File.join(directory, path)) }
      File.write(File.join(directory, "lib/sample.rb"), "def adult?(age); age >= 18; end\n")
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        at_exit { puts "coverage report"; exit 2 }
        require "minitest/autorun"
        require "sample"
        class SampleTest < Minitest::Test; def test_adult = assert(adult?(18)); end
      RUBY

      output, error, status = command("--full", "--operators", "comparison", "--reporter", "agent-v2", directory: directory)
      expect(JSON.parse(output).fetch("summary")).to include("killed" => 1)
      expect(error).to include("coverage report")
      expect(status.exitstatus).to eq(0)
    end
  end

  it "names the directory of a test helper that is not on the load path" do
    Dir.mktmpdir("ripr-load-path") do |directory|
      %w[lib test/core].each { |path| FileUtils.mkdir_p(File.join(directory, path)) }
      File.write(File.join(directory, "lib/sample.rb"), "def adult?(age); age >= 18; end\n")
      File.write(File.join(directory, "test/core/helper.rb"), "require 'sample'\n")
      File.write(File.join(directory, "test/core/sample_test.rb"),
                 "require 'helper'\nclass SampleTest < Minitest::Test; def test_adult = assert(adult?(18)); end\n")

      _, error, status = command("--full", "--operators", "comparison", directory: directory)
      expect(status.exitstatus).to eq(3)
      expect(error).to include("cannot load such file -- helper", "Found test/core/helper.rb", "RUBYLIB=test/core")
      _, error, status = command("--full", "--operators", "comparison", directory: directory, env: { "RUBYLIB" => "test/core" })
      expect(status).to be_success, error
    end
  end

  it "reports each cause once when spec files fail to load" do
    Dir.mktmpdir("ripr-load-errors") do |directory|
      %w[lib spec].each { |path| FileUtils.mkdir_p(File.join(directory, path)) }
      File.write(File.join(directory, "lib/sample.rb"), "def adult?(age); age >= 18; end\n")
      File.write(File.join(directory, "spec/spec_helper.rb"), "require 'missing_library'\n")
      %w[a b c].each { |name| File.write(File.join(directory, "spec/#{name}_spec.rb"), "require_relative 'spec_helper'\n") }
      File.write(File.join(directory, "spec/d_spec.rb"), "raise 'another cause'\n")

      _, error, status = command("--framework", "rspec", "--operators", "comparison", directory: directory)
      expect(status.exitstatus).to eq(4)
      expect(error.scan("cannot load such file -- missing_library").size).to eq(1)
      expect(error).to include("The same error occurred while loading 2 more files", "another cause", "# ./spec/spec_helper.rb:1")
      expect(error).not_to match(%r{lib/ripr|Did you mean|they may share files})
    end
  end

  {
    "minitest" => ["test/sample_test.rb", "class SampleTest < Minitest::Test; def test_adult = assert(adult?(18)); end"],
    "rspec" => ["spec/sample_spec.rb", "RSpec.describe('adult?') { it('accepts 18') { expect(adult?(18)).to be(true) } }"]
  }.each do |framework, (path, test)|
    it "does not start #{framework} at exit when the boot file asks for it" do
      Dir.mktmpdir("ripr-boot-autorun") do |directory|
        FileUtils.mkdir_p([File.join(directory, "lib"), File.join(directory, File.dirname(path))])
        File.write(File.join(directory, "lib/sample.rb"), "def adult?(age) = age >= 18\n")
        File.write(File.join(directory, "boot.rb"), "require '#{framework}/autorun'\nrequire_relative 'lib/sample'\n")
        File.write(File.join(directory, ".ripr.yml"), "boot: boot.rb\n")
        File.write(File.join(directory, path), test)

        output, error, status = command("--full", "--framework", framework, "--reporter", "agent-v2", directory: directory)
        expect(status.exitstatus).to eq(0), error
        expect(JSON.parse(output).fetch("summary")).to include("killed" => be_positive)
      end
    end
  end

  {
    "test/test_sample.rb" => "class SampleTest < Minitest::Test; def test_adult = assert(adult?(18)); end",
    "test/spec_sample.rb" => "describe('adult?') { it('accepts 18') { assert(adult?(18)) } }",
    "spec/sample_spec.rb" => "describe('adult?') { it('accepts 18') { assert(adult?(18)) } }"
  }.each do |path, test|
    it "finds the Minitest file #{path} without configuration" do
      Dir.mktmpdir("ripr-default-tests") do |directory|
        FileUtils.mkdir_p([File.join(directory, "lib"), File.join(directory, File.dirname(path))])
        File.write(File.join(directory, "lib/sample.rb"), "def adult?(age) = age >= 18\n")
        File.write(File.join(directory, "test/test_helper.rb"), "raise 'loaded as a test'\n") if path.start_with?("test/")
        File.write(File.join(directory, path), "require 'minitest/autorun'\nrequire 'sample'\n#{test}\n")
        File.write(File.join(directory, "without_rspec.rb"), <<~RUBY)
          Gem::Specification.singleton_class.prepend(Module.new { def find_all_by_name(name, *) = name == "rspec-core" ? [] : super })
        RUBY

        output, error, status = Open3.capture3(RbConfig.ruby, "-r", "./without_rspec", executable, "--full", "--reporter", "agent-v2",
                                               chdir: directory)
        expect(status).to be_success, error
        expect(JSON.parse(output)).to include("run" => include("framework" => "minitest"), "summary" => include("killed" => be_positive))
      end
    end
  end

  it "rejects source paths that match nothing" do
    Dir.mktmpdir("ripr-missing-sources") do |directory|
      FileUtils.mkdir_p(%w[lib test].map { |path| File.join(directory, path) })
      File.write(File.join(directory, "test/sample_test.rb"), "require 'minitest/autorun'\n")

      _, error, status = command("--dry-run", directory: directory)
      expect(status.exitstatus).to eq(1)
      expect(error).to include("no source files match include: lib/**/*.rb")

      File.write(File.join(directory, "lib/sample.rb"), "def adult?(age) = age >= 18\n")
      _, error, status = command("--dry-run", "lib/smaple.rb", directory: directory)
      expect(status.exitstatus).to eq(1)
      expect(error).to include("no source files match lib/smaple.rb")

      _, error, status = command("--dry-run", "lib/sample.rb", "lib/deleted.rb", directory: directory)
      expect(status).to be_success, error
      expect(error).to include("ripr: no source files match lib/deleted.rb")
    end
  end

  it "hides its own options from the tests" do
    Dir.mktmpdir("ripr-argv") do |directory|
      FileUtils.mkdir_p(%w[lib test].map { |path| File.join(directory, path) })
      File.write(File.join(directory, "lib/sample.rb"), "def adult?(age) = age >= 18\n")
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        raise "unexpected arguments: \#{ARGV}" unless ARGV.empty?
        require "minitest/autorun"
        require "sample"
        class SampleTest < Minitest::Test
          def test_adult = assert(adult?(18))
        end
      RUBY

      _, error, status = command("--full", "--framework", "minitest", directory: directory)
      expect(status).to be_success, error
    end
  end

  it "mutates sources that the gemspec loaded before ripr" do
    Dir.mktmpdir("ripr-gemspec") do |directory|
      FileUtils.mkdir_p(%w[lib test].map { |path| File.join(directory, path) })
      File.write(File.join(directory, "lib/sample.rb"), "module Sample\n  VERSION = '1.0'\n  def self.adult?(age) = age >= 18\nend\n")
      File.write(File.join(directory, "sample.gemspec"), <<~RUBY)
        require "./lib/sample"
        Gem::Specification.new { |spec| spec.name = "sample"; spec.version = Sample::VERSION; spec.summary = "s"; spec.authors = ["a"] }
      RUBY
      File.write(File.join(directory, "bundled.rb"), <<~RUBY)
        specification = Gem::Specification.load("sample.gemspec")
        specification.full_gem_path = Dir.pwd
        Gem.loaded_specs["sample"] = specification
      RUBY
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require "sample"
        class SampleTest < Minitest::Test
          def test_adult = assert(Sample.adult?(18))
        end
      RUBY

      output, error, status = Open3.capture3(RbConfig.ruby, "-r", "./bundled", executable, "--full", "--framework", "minitest",
                                             "--operators", "comparison", "--reporter", "agent-v2", chdir: directory)
      expect(status).to be_success, error
      expect(error).to include("loaded 1 source files again with instrumentation")
      expect(JSON.parse(output).fetch("summary")).to include("killed" => be_positive, "not_reached" => 0)
    end
  end

  it "says which test frameworks it runs when the bundle has none" do
    Dir.mktmpdir("ripr-no-framework") do |directory|
      FileUtils.mkdir_p(%w[lib test].map { |path| File.join(directory, path) })
      File.write(File.join(directory, "lib/sample.rb"), "def adult?(age) = age >= 18\n")
      File.write(File.join(directory, "test/sample_test.rb"), "require 'test/unit'\n")
      File.write(File.join(directory, "without_minitest.rb"), <<~RUBY)
        Kernel.prepend(Module.new { def require(name) = name == "minitest" ? raise(LoadError, "cannot load such file -- minitest") : super })
      RUBY

      _, error, status = Open3.capture3(RbConfig.ruby, "-r", "./without_minitest", executable, "--full", "--framework", "minitest",
                                        chdir: directory)
      expect(status.exitstatus).to eq(1)
      expect(error).to include("cannot load such file -- minitest. ripr runs Minitest and RSpec tests")
    end
  end

  it "does not suggest adding a framework when the framework needs another gem" do
    Dir.mktmpdir("ripr-framework-dependency") do |directory|
      FileUtils.mkdir_p(%w[lib test old].map { |path| File.join(directory, path) })
      File.write(File.join(directory, "lib/sample.rb"), "def adult?(age) = age >= 18\n")
      File.write(File.join(directory, "test/sample_test.rb"), "require 'minitest/autorun'\n")
      File.write(File.join(directory, "old/minitest.rb"), "require 'missing_dependency'\n")

      _, error, status = Open3.capture3(RbConfig.ruby, "-I", "old", executable, "--full", "--framework", "minitest", chdir: directory)
      expect(status).not_to be_success
      expect(error).to include("cannot load such file -- missing_dependency")
      expect(error).not_to include("add one of these gems")
    end
  end

  # Each fork copies the memory map of the parent, so copies for every mutant and test make large suites slow.
  it "shares test data between mutants" do
    Dir.mktmpdir("ripr-shared-coverage") do |directory|
      FileUtils.mkdir_p(%w[lib test].map { |path| File.join(directory, path) })
      File.write(File.join(directory, "lib/sample.rb"), "def adult?(age) = age >= 18\ndef child?(age) = age < 13\n")
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require "sample"
        class SampleTest < Minitest::Test
          def test_ages = assert(adult?(18) && child?(12))
        end
      RUBY
      File.write(File.join(directory, "observe.rb"), <<~RUBY)
        require "ripr/engine/scheduler"
        Ripr::Engine::Scheduler.prepend(Module.new do
          def run_workers(tasks, **, &)
            unless File.exist?("shared")
              entries = tasks.flat_map { |mutant| mutant["covering_tests"] }
              ids = @baseline.fetch("probe").fetch("reach").values.flatten
              File.write("shared", [entries.size, entries.uniq(&:__id__).size, ids.uniq(&:__id__).size].join(" "))
            end
            super
          end
        end)
      RUBY

      _, error, status = Open3.capture3(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-r", "./observe", executable,
                                        "--full", "--framework", "minitest", "--jobs", "1", chdir: directory)
      expect(status).to be_success, error
      mutants, entries, ids = File.read(File.join(directory, "shared")).split.map(&:to_i)
      expect(mutants).to be > 1
      expect([entries, ids]).to eq([1, 1])
    end
  end

  it "names test-unit when the test files use it" do
    Dir.mktmpdir("ripr-test-unit") do |directory|
      FileUtils.mkdir_p(%w[lib test].map { |path| File.join(directory, path) })
      File.write(File.join(directory, "lib/sample.rb"), "def adult?(age) = age >= 18\n")
      File.write(File.join(directory, "test/test_sample.rb"), "module Test; module Unit; class TestCase; end; end; end\n")

      _, error, status = command("--full", directory: directory)
      expect(status.exitstatus).to eq(4)
      expect(error).to include("test-unit is not supported; ripr runs Minitest and RSpec tests")
    end
  end

  it "names the helper to load first when a Minitest spec file does not require it" do
    Dir.mktmpdir("ripr-unloaded-helper") do |directory|
      FileUtils.mkdir_p(%w[lib spec].map { |path| File.join(directory, path) })
      File.write(File.join(directory, "lib/sample.rb"), "def adult?(age) = age >= 18\n")
      File.write(File.join(directory, "spec/spec_helper.rb"), "require \"minitest/spec\"\nrequire \"sample\"\n")
      File.write(File.join(directory, "spec/sample_spec.rb"), "describe(\"adult\") { it(\"18\") { assert adult?(18) } }\n")
      arguments = %w[--full --operators comparison --framework minitest]

      _, error, status = command(*arguments, directory: directory)
      expect(status).not_to be_success
      expect(error).to include("describe' for main", "load that file first with --boot spec/spec_helper.rb")
      outputs = Array.new(2) do
        output, error, status = command(*arguments.drop(1), "--boot", "spec/spec_helper.rb", directory: directory)
        expect(status).to be_success, error
        output
      end
      expect(outputs).to match([include("Reused 0"), include("Reused 1")])
    end
  end

  it "shows the error when RSpec cannot load any spec file" do
    Dir.mktmpdir("ripr-load-error") do |directory|
      FileUtils.mkdir_p(%w[lib spec].map { |path| File.join(directory, path) })
      File.write(File.join(directory, "lib/sample.rb"), "def adult?(age) = age >= 18\n")
      File.write(File.join(directory, "spec/sample_spec.rb"), "require \"missing_dependency\"\n")

      output, error, status = command("--full", "--framework", "rspec", directory: directory)
      expect(status.exitstatus).to eq(4)
      expect(output).to be_empty
      expect(error).to include("ripr: baseline failed:", "cannot load such file -- missing_dependency")
      expect(error).not_to include("Skip a test")
      expect(error).not_to include("no tests were discovered")
    end
  end

  it "classifies Minitest gaps and emits clean agent JSON" do
    stdout, stderr, status = command("--reporter", "agent", "--full", "--jobs", "2")
    expect(status.exitstatus).to eq(0), stderr
    report = JSON.parse(stdout)
    expect(report.fetch("schema")).to eq("ripr.agent/v1")
    boundary = report.fetch("gaps").find { |m| m["subject"] == "Sample.adult?" && m["operator"] == "comparison" }
    expect(boundary.fetch("kind")).to eq("not_infected")
    expect(boundary.fetch("observed")).to eq([[20, 18], [10, 18]])
    expect(report.fetch("summary").fetch("killed")).to be >= 2
    expect(report.fetch("summary").fetch("not_reached")).to be >= 1
  end

  it "produces equivalent classifications for RSpec" do
    rspec_fixture = fixture.sub("minitest_basic", "rspec_basic")
    stdout, stderr, status = command("--reporter", "agent", "--full", directory: rspec_fixture)
    expect(status.exitstatus).to eq(0), stderr
    boundary = JSON.parse(stdout).fetch("gaps").find { |m| m["operator"] == "comparison" }
    expect(boundary.fetch("kind")).to eq("not_infected")
  end

  it "runs RSpec without its metagem" do
    Dir.mktmpdir("ripr-rspec-core") do |directory|
      FileUtils.cp_r(File.join(fixture.sub("minitest_basic", "rspec_basic"), "."), directory)
      File.write(File.join(directory, "boot.rb"), <<~RUBY)
        Kernel.prepend(Module.new do
          private

          def require(path)
            raise LoadError, "cannot load such file -- rspec" if path == "rspec"

            super
          end
        end)
      RUBY

      output, error, status = command("--full", "--boot", "boot.rb", "--reporter", "agent", directory: directory)
      expect(status.success?).to be(true), error
      expect(JSON.parse(output).dig("run", "metrics", "baseline_tests_run")).to be_positive
    end
  end

  it "observes mutations through load_iseq when test setup starts Bootsnap with a warm compile cache" do
    Dir.mktmpdir("ripr-bootsnap") do |directory|
      FileUtils.cp_r(File.join(fixture, "."), directory)
      File.write(File.join(directory, "test/boot_helper.rb"), "nil\n")
      boot = "require 'bootsnap/setup'\n"
      setup = boot + <<~RUBY
        Bootsnap.instrumentation = ->(event, path) do
          File.write("bootsnap-hit", path) if event == :hit && path.end_with?("/boot_helper.rb")
        end
        require_relative "boot_helper"
      RUBY
      test = File.join(directory, "test/sample_test.rb")
      File.write(test, setup + File.read(test).sub("adult?(20)", "adult?(18)"))
      env = { "RIPR_LOADER" => nil, "BOOTSNAP_CACHE_DIR" => File.join(directory, "cache"), "DISABLE_BOOTSNAP" => nil,
              "DISABLE_BOOTSNAP_COMPILE_CACHE" => nil, "BOOTSNAP_READONLY" => nil }
      warm = "#{boot}require './lib/sample'\nrequire './test/boot_helper'"
      _, error, warmup = Open3.capture3(env, RbConfig.ruby, "-e", warm, chdir: directory)
      expect(warmup.success?).to be(true), error

      stdout, error, status = command("--full", "--operators", "comparison", "--reporter", "agent", directory: directory, env: env)
      expect(status.success?).to be(true), error
      expect(JSON.parse(stdout).fetch("summary")).to include("killed" => 1, "not_reached" => 0)
      expect(File.read(File.join(directory, "bootsnap-hit"))).to end_with("/test/boot_helper.rb")
    end
  end

  it "matches the design's complete golden classifications for both frameworks" do
    expected = JSON.parse(File.read(File.expand_path("../test/fixtures/golden/basic.json", __dir__)))
    %w[minitest rspec].each do |framework|
      directory = fixture.sub("minitest_basic", "#{framework}_basic")
      _, stderr, status = command("--full", directory: directory)
      expect(status.exitstatus).to eq(0), stderr
      snapshot = JSON.parse(File.read(File.join(directory, ".ripr/snapshot.json")))
      actual = snapshot.fetch("mutants").values.map { |m| m.slice("subject", "operator", "replacement", "status") }
      sort_key = ->(m) { m.values_at("subject", "operator", "replacement") }
      expect(actual.sort_by(&sort_key)).to eq(expected.sort_by(&sort_key))
    end
  end

  it "fails the threshold gate when the unrounded score is below it" do
    Dir.mktmpdir("ripr-threshold") do |directory|
      FileUtils.mkdir_p(File.join(directory, "lib"))
      FileUtils.mkdir_p(File.join(directory, "test"))
      File.write(File.join(directory, "lib/flags.rb"), <<~RUBY)
        def first_flag = true
        def second_flag = true
        def third_flag = true
      RUBY
      File.write(File.join(directory, "test/flags_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require "flags"

        class FlagsTest < Minitest::Test
          def test_flags
            assert first_flag
            assert second_flag
            third_flag
          end
        end
      RUBY

      _, error, status = command("--full", "--jobs", "1", "--operators", "boolean_literal", "--threshold", "66.7", directory:)

      expect(status.exitstatus).to eq(2), error
    end
  end

  it "tests only the mutations on the given lines and keeps the other results" do
    Dir.mktmpdir("ripr-lines") do |directory|
      FileUtils.cp_r(File.join(fixture, "."), directory)
      FileUtils.rm_rf(File.join(directory, ".ripr"))
      run = lambda do |*paths|
        output, error, status = Open3.capture3(RbConfig.ruby, executable, "--reporter", "json", *paths, chdir: directory)
        next [output, error] unless status.success?

        mutants = JSON.parse(File.read(File.join(directory, ".ripr/snapshot.json"))).fetch("mutants")
        [error, mutants.values.map { |mutant| mutant.dig("location", "line") }.uniq.sort]
      end
      expect(run.call("lib/sample.rb:5").last).to eq([5])
      expect(run.call("lib/sample.rb:9:4").last).to eq([5, 9])
      expect(run.call("lib/sample.rb:10-13").last).to eq([5, 9, 13])
      expect(run.call("lib/sample.rb:1", "lib/sample.rb:5").first).to include("no mutations at lib/sample.rb:1\n")

      # The baseline of another line in the same files is still valid.
      _, _, status = Open3.capture3(RbConfig.ruby, executable, "--profile", "lib/sample.rb:9", chdir: directory)
      expect(status).to be_success
      expect(JSON.parse(File.read(File.join(directory, ".ripr/report/profile.json"))).dig("baseline", "tests_run")).to eq(0)

      expect(run.call("lib/sample.rb:1-3")).to eq(["", "ripr: no mutations at lib/sample.rb:1-3\n"])
    end
  end

  it "suggests the correct spelling and explains a run without mutations" do
    Dir.mktmpdir("ripr-lines") do |directory|
      FileUtils.cp_r(File.join(fixture, "."), directory)
      FileUtils.rm_rf(File.join(directory, ".ripr"))
      run = ->(*arguments) { Open3.capture3(RbConfig.ruby, executable, *arguments, chdir: directory)[1] }
      expect(run.call("--operators", "comparision")).to eq("ripr: unknown operators: comparision; did you mean comparison?\n")
      expect(run.call("--reporter", "x")).to eq("ripr: unknown reporters: x\n")
      File.write(File.join(directory, "lib/empty.rb"), "module Empty; end\n")
      expect(run.call("lib/empty.rb")).to include("ripr: no mutations to test\n")
    end
  end

  it "validates options and configuration before running tests" do
    _, _, status = command("--jobs", "0")
    expect(status.exitstatus).to eq(1)
    _, _, status = command("--scope", "other")
    expect(status.exitstatus).to eq(1)
    Dir.mktmpdir("ripr-config") do |dir|
      File.write(File.join(dir, ".ripr.yml"), "unknown: 1\n")
      _, stderr, status = command(directory: dir)
      expect(status.exitstatus).to eq(1)
      expect(stderr).to include("unknown")
    end
  end

  it "accepts automatic workers on the command line" do
    _, stderr, status = command("--jobs", "auto", "--full")
    expect(status.exitstatus).to eq(0), stderr
  end

  it "warms the loaded test process before forking workers" do
    Dir.mktmpdir("ripr-warmup") do |dir|
      FileUtils.cp_r(File.join(fixture, "."), dir)
      File.write(File.join(dir, "test/warmup_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"

        Process.singleton_class.prepend(Module.new do
          def warmup
            File.write("warmed.txt", Process.pid)
            super
          end
        end)

        class WarmupTest < Minitest::Test
          def test_forked_from_warmed_parent
            assert File.file?("warmed.txt"), "parent did not warm up"
            assert_equal Process.ppid, File.read("warmed.txt").to_i
            assert Sample.adult?(20)
          end
        end
      RUBY

      _, stderr, status = command("--full", "--jobs", "1", "--tests", "test/warmup_test.rb", directory: dir)
      expect(status.exitstatus).to eq(0), stderr
    end
  end

  it "returns quality gate and baseline failure exit codes" do
    _, _, status = command("--fail-on-survived", "--full")
    expect(status.exitstatus).to eq(2)
    Dir.mktmpdir("ripr-failure") do |dir|
      FileUtils.cp_r(File.join(fixture, "."), dir)
      File.write(File.join(dir, "test/sample_test.rb"),
                 "require 'minitest/autorun'; class BrokenTest < Minitest::Test; def test_broken; flunk 'baseline assertion'; end; end")
      _, error, status = command("--full", directory: dir)
      expect(status.exitstatus).to eq(4)
      expect(error).to include("baseline failed: BrokenTest#test_broken: baseline assertion")
    end
  end

  it "verifies kills alone when the tests cannot run at the same time" do
    Dir.mktmpdir("ripr-shared-file") do |dir|
      FileUtils.mkdir_p([File.join(dir, "lib"), File.join(dir, "test")])
      File.write(File.join(dir, "lib/sample.rb"), "module Sample\n  def self.values = [1, 2, 3, 4, 5, 6]\nend\n")
      File.write(File.join(dir, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"

        class SampleTest < Minitest::Test
          def test_values
            Dir.mkdir("busy")
            begin
              sleep 0.1
              assert_equal [1, 2, 3], Sample.values.first(3)
            ensure
              Dir.rmdir("busy")
            end
          end
        end
      RUBY
      alone, together = %w[1 4].map do |jobs|
        FileUtils.rm_rf(File.join(dir, ".ripr"))
        stdout, stderr, status = command("--full", "--operators", "integer_literal", "--reporter", "agent", "--verify-killed",
                                         "--jobs", jobs, directory: dir)
        expect(status.exitstatus).to eq(0), stderr
        [JSON.parse(stdout).fetch("summary"), stderr]
      end
      expect(alone.first).to include("error" => 0, "killed" => be_positive, "survived" => be_positive)
      expect(together.first).to eq(alone.first), together.last
      expect(alone.last).not_to include("use --jobs 1")
      expect(together.last).to include("use --jobs 1")
    end
  end

  it "verifies a kill without the tests that did not run for the mutation" do
    Dir.mktmpdir("ripr-verify-ran") do |dir|
      FileUtils.mkdir_p([File.join(dir, "lib"), File.join(dir, "test")])
      File.write(File.join(dir, "lib/sample.rb"), "module Sample\n  def self.ready = true\nend\n")
      File.write(File.join(dir, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"

        class SampleTest < Minitest::Test
          def test_a_prepare
            $prepared = true
          end

          def test_b_detects
            assert Sample.ready
          end

          def test_c_depends_on_a
            Sample.ready
            sleep 0.05
            assert $prepared, "missing setup from another test"
          end
        end
      RUBY
      stdout, stderr, status = command("--full", "--operators", "boolean_literal", "--reporter", "agent", "--verify-killed", directory: dir)
      expect(status.exitstatus).to eq(0), stderr
      expect(JSON.parse(stdout).fetch("summary")).to include("killed" => 1, "error" => 0), stderr
    end
  end

  it "replays the selected tests on original code to distinguish false kills" do
    Dir.mktmpdir("ripr-verify-killed") do |dir|
      FileUtils.mkdir_p(File.join(dir, "lib"))
      FileUtils.mkdir_p(File.join(dir, "test"))
      File.write(File.join(dir, "lib/sample.rb"), <<~RUBY)
        module Sample
          def self.shared = true
          def self.independent = true
        end
      RUBY
      File.write(File.join(dir, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"

        class SampleTest < Minitest::Test
          def test_a_prepare
            $prepared = true
          end

          def test_b_shared
            shared = Sample.shared
            assert $prepared, "missing setup from another test"
            assert shared
          end

          def test_c_independent
            assert Sample.independent
          end
        end
      RUBY

      stdout, stderr, status = command("--full", "--operators", "boolean_literal", "--reporter", "agent", directory: dir)
      expect(status.exitstatus).to eq(0), stderr
      expect(JSON.parse(stdout).fetch("summary")).to include("killed" => 1, "error" => 1)
      expect(stderr).to include("unstable tests also fail without a mutation: SampleTest#test_b_shared")

      stdout, stderr, status = command("--full", "--operators", "boolean_literal", "--reporter", "agent", "--verify-killed", directory: dir)
      expect(status.exitstatus).to eq(0), stderr
      expect(JSON.parse(stdout).fetch("summary")).to include("killed" => 1, "error" => 1)
      expect(stderr).to include("original code", "missing setup from another test")
    end
  end

  it "loads a project boot file after installing mutation switches without mixing its output into reports" do
    Dir.mktmpdir("ripr-boot") do |dir|
      FileUtils.cp_r(File.join(fixture, "."), dir)
      File.write(File.join(dir, "boot.rb"), <<~RUBY)
        puts "booted fixture"
        require_relative "lib/sample"
        RIPR_BOOTED = true
      RUBY
      File.open(File.join(dir, "test/sample_test.rb"), "a") do |file|
        file.puts <<~RUBY
          class SampleTest
            def test_boot_ran
              assert RIPR_BOOTED
            end
          end
        RUBY
      end

      stdout, stderr, status = command("--full", "--boot", "boot.rb", "--reporter", "agent", directory: dir)
      expect(status.exitstatus).to eq(0), stderr
      expect(stderr).to include("booted fixture")
      report = JSON.parse(stdout)
      expect(report.fetch("summary").fetch("killed")).to be >= 2
      expect(report.dig("run", "metrics", "baseline_tests_run")).to eq(3)
    end
  end

  it "activates static mutations before requiring their file in a fresh process" do
    Dir.mktmpdir("ripr-static") do |dir|
      FileUtils.mkdir_p(File.join(dir, "lib"))
      FileUtils.mkdir_p(File.join(dir, "test"))
      File.write(File.join(dir, "lib/sample.rb"), "module Sample; COUNT = 1; end\n")
      File.write(File.join(dir, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"
        at_exit { STDOUT.puts "finishing a static mutation" } unless Sample::COUNT == 1
        class SampleTest < Minitest::Test
          def test_uses_count
            STDOUT.puts "checking a load-time constant"
            assert_equal 1, Sample::COUNT
          end
        end
      RUBY

      stdout, stderr, status = command("--static", "--operators", "integer_literal", "--timeout-base", "5000", "--reporter", "agent",
                                       directory: dir)
      expect(status.exitstatus).to eq(0), stderr
      expect(JSON.parse(stdout).fetch("summary")).to include("killed" => 2, "static" => 0)
      snapshot = JSON.parse(File.read(File.join(dir, ".ripr/snapshot.json")))
      expect(snapshot.fetch("mutants").values).to all(include("static" => true, "status" => "killed"))
    end
  end

  it "reuses static plans across fresh boots until a planned source changes" do
    analyzer = File.expand_path("../lib/ripr/core/analyzer", __dir__)
    %w[unchanged changed added].each do |scenario|
      Dir.mktmpdir("ripr-static-plan") do |dir|
        FileUtils.mkdir_p([File.join(dir, "lib"), File.join(dir, "test")])
        File.binwrite(File.join(dir, "lib/sample.rb"), "# coding: Windows-1252\nmodule Sample; COUNT = 1; LABEL = '\xE9'; end\n")
        File.write(File.join(dir, "lib/dependency.rb"), "nil\n")
        File.write(File.join(dir, "trace.rb"), "require #{analyzer.inspect}\n" + <<~'RUBY')
          Ripr::Core::Analyzer.singleton_class.prepend(Module.new do
            def call(source, path, **)
              File.write("planned.log", "#{Process.pid} #{path}\n", mode: "a")
              super
            end
          end)
        RUBY
        File.write(File.join(dir, "boot.rb"), <<~'RUBY')
          raise "boot was already run" if defined?(STATIC_PLAN_BOOTED)
          STATIC_PLAN_BOOTED = true
          unless File.exist?("booted.log")
            case ENV.fetch("STATIC_PLAN_SCENARIO")
            when "changed" then File.write("lib/dependency.rb", "false\n")
            when "added" then File.write("lib/added.rb", "nil\n")
            end
          end
          File.write("booted.log", "#{Process.pid}\n", mode: "a")
        RUBY
        File.write(File.join(dir, "test/sample_test.rb"), <<~RUBY)
          require "minitest/autorun"
          require_relative "../lib/sample"
          class SampleTest < Minitest::Test
            def test_static_value
              assert_equal [233], Sample::LABEL.bytes
              assert_equal "Windows-1252", Sample::LABEL.encoding.name
              assert_equal 1, Sample::COUNT
            end
          end
        RUBY

        env = { "RUBYOPT" => "#{ENV.fetch('RUBYOPT', nil)} -r#{File.join(dir, 'trace.rb')}", "STATIC_PLAN_SCENARIO" => scenario }
        stdout, stderr, status = command("--full", "--static", "--verify-killed", "--operators", "integer_literal", "--jobs", "2",
                                         "--timeout-base", "5000", "--boot", "boot.rb", "--reporter", "agent",
                                         directory: dir, env: env)
        expect(status).to be_success, stderr
        expect(JSON.parse(stdout).fetch("summary")).to include("killed" => 2, "error" => 0), scenario
        boots = File.readlines(File.join(dir, "booted.log"), chomp: true)
        expect(boots.uniq.size).to eq(5), scenario
        plans = File.readlines(File.join(dir, "planned.log"), chomp: true).map { |line| line.split.first }.uniq
        expect(plans.sort).to eq(scenario == "unchanged" ? [boots.first] : boots.sort), scenario
      end
    end
  end

  it "rejects an invalid acceptance ledger created after planning static mutations" do
    Dir.mktmpdir("ripr-static-ledger") do |dir|
      FileUtils.mkdir_p([File.join(dir, "lib"), File.join(dir, "test")])
      File.write(File.join(dir, "lib/sample.rb"), "module Sample; COUNT = 1; end\n")
      File.write(File.join(dir, "boot.rb"), "File.write('ripr.accepted.yml', 'invalid')\n")
      File.write(File.join(dir, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"
        class SampleTest < Minitest::Test
          def test_static_value = assert_equal(1, Sample::COUNT)
        end
      RUBY

      stdout, stderr, status = command("--full", "--static", "--operators", "integer_literal", "--boot", "boot.rb",
                                       "--reporter", "agent", directory: dir)
      expect(status).to be_success, stderr
      expect(JSON.parse(stdout).fetch("summary")).to include("killed" => 0, "error" => 2)
    end
  end

  it "lists the extra operators when the full operator profile is selected" do
    stdout, stderr, status = command("list", "operators", "--operators", "full")
    expect(status.exitstatus).to eq(0), stderr
    expect(stdout.lines.map(&:chomp)).to include("string_literal", "regexp_literal", "collection_literal", "safe_navigation")
  end

  it "kills opt-in Ruby expression and pattern mutations" do
    Dir.mktmpdir("ripr-ruby-operators") do |directory|
      FileUtils.mkdir_p(%w[lib test].map { |path| File.join(directory, path) })
      File.write(File.join(directory, "lib/sample.rb"), <<~RUBY)
        module Sample
          def self.range; 0...3; end
          def self.largest(values); values.max; end
          def self.empty?(count); count.zero?; end
          def self.required(values); values.fetch(:required); end
          def self.pick(value); value ||= :fallback; end
          def self.no_odds?(values); values.none?(&:odd?); end

          def self.first_number(input)
            case input
            in [Integer => number] then number
            else :unknown
            end
          end
        end
      RUBY
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"
        class SampleTest < Minitest::Test
          def test_ruby_operations
            refute Sample.range.include?(3)
            assert_equal 5, Sample.largest([2, 5])
            assert Sample.empty?(0)
            assert_raises(KeyError) { Sample.required({}) }
            assert_equal :chosen, Sample.pick(:chosen)
            assert Sample.no_odds?([2])
            assert_equal 3, Sample.first_number([3])
          end
        end
      RUBY

      operators = %w[range_endpoint collection_query predicate_method fetch_index logical_assignment collection_none case_in]
      stdout, stderr, status = command("--full", "--jobs", "1", "--operators", operators.join(","),
                                       "--reporter", "agent", directory: directory)
      expect(status.success?).to be(true), stderr
      expect(JSON.parse(stdout).fetch("summary")).to include("killed" => operators.length, "survived" => 0, "error" => 0)
      snapshot = JSON.parse(File.read(File.join(directory, ".ripr/snapshot.json")))
      expect(snapshot.fetch("mutants").values.map { |mutant| mutant.values_at("operator", "status") }).to match_array(
        operators.map { |operator| [operator, "killed"] }
      )
    end
  end

  it "typechecks runnable mutations and skips accepted ones" do
    Dir.mktmpdir("ripr-typed") do |dir|
      FileUtils.mkdir_p([File.join(dir, "lib"), File.join(dir, "test"), File.join(dir, "bin")])
      File.write(File.join(dir, "Gemfile"), "source 'https://rubygems.org'\n")
      source = File.join(dir, "lib/sample.rb")
      original = <<~RUBY
        module Sample
          def self.label; 'label'; end
          def self.count; 7; end
          def self.ignored; 'ignored'; end
        end
      RUBY
      File.write(source, original)
      File.write(File.join(dir, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"
        class SampleTest < Minitest::Test
          def test_label
            assert_equal "label", Sample.label
          end

          def test_count
            assert_equal 7, Sample.count
          end
        end
      RUBY
      bundle = File.join(dir, "bin/bundle")
      File.write(bundle, <<~'SH')
        #!/bin/sh
        test "$*" = "exec srb tc" || exit 1
        mutation=$(grep '; nil)' lib/sample.rb || true)
        printf '%s\n' "${mutation:-baseline}" >> "$RIPR_TEST_TYPECHECK_LOG"
        if grep -q 'def self.label.*; nil)' lib/sample.rb; then
          echo 'lib/sample.rb:2: Expected String, found NilClass'
          exit 100
        fi
      SH
      File.chmod(0o700, bundle)
      log = File.join(dir, "typechecks")
      env = { "PATH" => "#{File.join(dir, 'bin')}#{File::PATH_SEPARATOR}#{ENV.fetch('PATH')}", "RIPR_TEST_TYPECHECK_LOG" => log }
      flags = %w[--full --operators return_nil --reporter agent]
      stdout, stderr, status = command(*flags, directory: dir)
      expect(status.exitstatus).to eq(0), stderr
      accepted = JSON.parse(stdout).fetch("gaps").find { |gap| gap["subject"] == "Sample.ignored" }.fetch("id")
      _, stderr, status = command("accept", accepted, "--operators", "return_nil", "--reason", "Outside the fixture scope", directory: dir)
      expect(status.exitstatus).to eq(0), stderr

      stdout, stderr, status = command(*flags, "--typecheck", "sorbet", "--only", accepted, directory: dir, env: env)
      expect(status.exitstatus).to eq(0), stderr
      expect(JSON.parse(stdout).fetch("summary")).to include("accepted" => 1)
      expect(File).not_to exist(log)

      stdout, stderr, status = command(*flags, "--typecheck", "sorbet", directory: dir, env: env)
      expect(status.exitstatus).to eq(0), stderr
      expect(JSON.parse(stdout).fetch("summary")).to include("accepted" => 1, "invalid" => 1, "killed" => 1)
      expect(File.readlines(log, chomp: true)).to contain_exactly("baseline", a_string_including("def self.label"),
                                                                  a_string_including("def self.count"))
      records = JSON.parse(File.read(File.join(dir, ".ripr/snapshot.json"))).fetch("mutants").values
      expect(records.map { |record| record.values_at("subject", "status") }).to contain_exactly(
        ["Sample.ignored", "accepted"], ["Sample.label", "invalid"], ["Sample.count", "killed"]
      )
      expect(stderr).to include("Expected String")
      expect(File.read(source)).to eq(original)
    end
  end

  it "kills arithmetic mutations when tests catch an exception from the original operator" do
    Dir.mktmpdir("ripr-exception") do |dir|
      FileUtils.mkdir_p(File.join(dir, "lib"))
      FileUtils.mkdir_p(File.join(dir, "test"))
      File.write(File.join(dir, "lib/sample.rb"), "module Sample; def self.divide(n, d); n / d; end; end\n")
      File.write(File.join(dir, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"
        class DivideTest < Minitest::Test
          def test_zero_divisor
            assert_raises(ZeroDivisionError) { Sample.divide(4, 0) }
          end
        end
      RUBY
      _, stderr, status = command("--full", directory: dir)
      expect(status.exitstatus).to eq(0), stderr
      snapshot = JSON.parse(File.read(File.join(dir, ".ripr/snapshot.json")))
      arithmetic = snapshot.fetch("mutants").values.find { |mutant| mutant["operator"] == "arithmetic" }
      expect(arithmetic.fetch("status")).to eq("killed")
    end
  end

  it "initializes configuration and the bundled skill without overwriting changes" do
    Dir.mktmpdir("ripr-init") do |dir|
      _, stderr, status = command("init", directory: dir)
      expect(status.exitstatus).to eq(0), stderr
      expect(File.read(File.join(dir, ".ripr.yml"))).to include("framework: auto")
      _, stderr, status = command("init-skill", directory: dir)
      expect(status.exitstatus).to eq(0), stderr
      target = File.join(dir, ".claude/skills/mutation-test-loop/SKILL.md")
      bundled = File.expand_path("../skills/mutation-test-loop/SKILL.md", __dir__)
      expect(File.read(target)).to eq(File.read(bundled))
      File.write(target, "customized")
      _, _, status = command("init-skill", directory: dir)
      expect(status.exitstatus).to eq(1)
      expect(File.read(target)).to eq("customized")
      _, _, status = command("init-skill", "--force", directory: dir)
      expect(status.exitstatus).to eq(0)
      expect(File.read(target)).to eq(File.read(bundled))
    end
  end

  it "prints the version from the executable" do
    output, error, status = command("--version")
    expect(status).to be_success, error
    expect(output.strip).to eq(Ripr::VERSION)
  end

  it "lists operators and writes JSON and offline HTML reports" do
    stdout, _, status = command("list", "operators")
    expect(status.exitstatus).to eq(0)
    expect(stdout.lines.map(&:strip)).to include("comparison", "return_nil")
    stdout, _, status = command("list", "mutants")
    expect(status.exitstatus).to eq(0)
    expect(stdout).to include("age >= 18")
    Dir.mktmpdir("ripr-report") do |dir|
      _, stderr, status = command("--reporter", "html", "--reporter", "json", "--report-dir", dir, "--full")
      expect(status.exitstatus).to eq(0), stderr
      expect(JSON.parse(File.binread(File.join(dir, "mutation.json"))).fetch("schemaVersion")).to eq("2")
      expect(File.read(File.join(dir, "index.html"))).to include("ripr mutation report")
    end
  end

  it "uses workspace-relative annotation paths when run in a nested project" do
    workspace = File.expand_path("..", __dir__)
    output, stderr, status = command("--reporter", "github", "--full", env: { "GITHUB_WORKSPACE" => workspace })
    expect(status.exitstatus).to eq(0), stderr
    expect(output).to include("::warning file=test/fixtures/projects/minitest_basic/lib/sample.rb,")
  end

  it "annotates sites that ran while loading and cannot change existing load-time effects" do
    Dir.mktmpdir("ripr-load-reach") do |dir|
      FileUtils.mkdir_p(File.join(dir, "lib"))
      FileUtils.mkdir_p(File.join(dir, "test"))
      File.write(File.join(dir, "lib/sample.rb"), <<~RUBY)
        module Sample
          def self.adult?(age); age >= 18; end
          ADULT = adult?(20)
        end
      RUBY
      File.write(File.join(dir, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"
        class LoadTest < Minitest::Test
          def test_constant
            assert Sample::ADULT
          end
        end
      RUBY
      output, stderr, status = command("--reporter", "agent", "--operators", "comparison", "--full", directory: dir)
      expect(status.exitstatus).to eq(0), stderr
      gap = JSON.parse(output).fetch("gaps").first
      expect(gap.fetch("load_reached")).to be(true)
      expect(gap.fetch("hint")).to include("during loading")
    end
  end

  it "runs all tests for a site that ran during load only if it also runs outside the tests" do
    Dir.mktmpdir("ripr-load-tests") do |dir|
      FileUtils.mkdir_p(%w[lib spec].map { |path| File.join(dir, path) })
      File.write(File.join(dir, "lib/sample.rb"), <<~RUBY)
        module Sample
          def self.loaded(age) = age >= 18
          def self.prepared(age) = age >= 18
          LIMITS = [loaded(20), prepared(20)].freeze
        end
      RUBY
      File.write(File.join(dir, "spec/sample_spec.rb"), <<~RUBY)
        require_relative "../lib/sample"
        RSpec.describe Sample do
          before(:context) { @prepared = Sample.prepared(18) }
          it("reaches both") { [Sample.loaded(18), Sample.prepared(18)] }
          it("uses the prepared value") { expect(@prepared).to be(true) }
          it("is unrelated") { expect(Sample::LIMITS).to eq([true, true]) }
        end
      RUBY
      output, stderr, status = command("--reporter", "agent", "--operators", "comparison", "--full", "--profile", directory: dir)
      expect(status.exitstatus).to eq(0), stderr
      report = JSON.parse(output)
      expect(report.fetch("summary")).to include("killed" => 1, "survived" => 1)
      expect(report.fetch("gaps").first).to include("subject" => "Sample.loaded", "load_reached" => true)
      attempts = JSON.parse(File.read(File.join(dir, ".ripr/report/profile.json"))).fetch("mutations").fetch("attempts")
      expect(attempts.find { |attempt| attempt["id"] == report.fetch("gaps").first["id"] }).to include("tests_run" => 1)
    end
  end

  it "asks for a UTF-8 locale if the path of the directory needs one" do
    Dir.mktmpdir("ripr-locale") do |root|
      directory = File.join(root, "caf\u00e9")
      FileUtils.cp_r(fixture, directory)

      _, error, status = command(directory:, env: { "LC_ALL" => "C" })
      expect([status.exitstatus, error]).to match([1, include("set LC_ALL to a UTF-8 locale")])
      File.rename(directory, File.join(root, "cafe"))
      _, error, status = command(directory: File.join(root, "cafe"), env: { "LC_ALL" => "C" })
      expect(status.exitstatus).to eq(0), error
    end
  end

  it "accepts equivalent mutants and invalidates the acceptance after source changes" do
    Dir.mktmpdir("ripr-accept") do |dir|
      FileUtils.cp_r(File.join(fixture, "."), dir)
      stdout, stderr, status = command("--reporter", "agent", "--full", directory: dir)
      expect(status.exitstatus).to eq(0), stderr
      gap = JSON.parse(stdout).fetch("gaps").find { |m| m["operator"] == "comparison" }
      _, stderr, status = command("accept", gap.fetch("id"), "--reason", "Specification excludes the exact boundary", directory: dir)
      expect(status.exitstatus).to eq(0), stderr
      stdout, stderr, status = command("--reporter", "agent", directory: dir)
      expect(status.exitstatus).to eq(0), stderr
      report = JSON.parse(stdout)
      expect(report.fetch("summary").fetch("accepted")).to eq(1)
      expect(report.dig("run", "metrics", "baseline_reused")).to be(true)
      source_path = File.join(dir, "lib/sample.rb")
      File.write(source_path, File.read(source_path).sub("age >= 18", "age >= 19"))
      stdout, stderr, status = command("--reporter", "agent", "--full", directory: dir)
      expect(status.exitstatus).to eq(0), stderr
      expect(JSON.parse(stdout).fetch("summary").fetch("accepted")).to eq(0)
      expect(stderr).to include("stale")
    end
  end
end
