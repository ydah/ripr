# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"
require "tmpdir"
require "fileutils"
require "yaml"
require "prism"
require "ripr/engine/result_cache"
require "ripr/config"
require "bundler"

RSpec.describe "incremental ripr commands" do
  let(:executable) { File.expand_path("../exe/ripr", __dir__) }
  let(:fixture) { File.expand_path("../test/fixtures/projects/minitest_basic", __dir__) }

  def with_project
    Dir.mktmpdir("ripr-cache") do |directory|
      FileUtils.cp_r(File.join(fixture, "."), directory)
      cache = File.join(directory, ".ripr")
      FileUtils.remove_entry(cache) if File.directory?(cache)
      git(directory, "init", "-q")
      git(directory, "config", "maintenance.auto", "false")
      git(directory, "config", "user.name", "Ripr Test")
      git(directory, "config", "user.email", "test@example.test")
      git(directory, "add", "lib", "test")
      git(directory, "commit", "-qm", "fixture")
      yield directory
    end
  end

  def git(directory, *arguments)
    output, error, status = Open3.capture3("git", "-C", directory, *arguments)
    raise error unless status.success?

    output
  end

  def command(directory, *arguments, env: {}, expected: 0)
    output, error, status = Open3.capture3(env, RbConfig.ruby, executable, "--reporter", "agent", "--operators", "comparison", *arguments,
                                           chdir: directory)
    expect(status.exitstatus).to eq(expected), error
    [output.empty? ? nil : JSON.parse(output), error]
  end

  def snapshot(directory)
    JSON.parse(JSON.generate(Ripr::Snapshot.new(File.join(directory, ".ripr/snapshot.json")).read))
  end

  it "keeps the results of other files, tests, and settings when a run selects something else" do
    with_project do |directory|
      File.write(File.join(directory, "lib/other.rb"), "module Other\n  def self.large?(size) = size > 3\nend\n")
      reused = lambda do |*arguments|
        report, = command(directory, "--jobs", "1", *arguments)
        report.fetch("run").fetch("metrics").values_at("reused", "baseline_tests_run")
      end
      scopes = [["lib/sample.rb"], ["lib/other.rb"], [], ["--tests", "test/*_test.rb"], ["--seed", "3"]]
      scopes.each { |arguments| expect(reused.call(*arguments).first).to eq(0) }
      records = scopes.map { |arguments| reused.call(*arguments) }
      expect(records.map(&:last)).to all(eq(0))
      expect(records.map(&:first)).to all(be_positive)

      mutant = snapshot(directory).fetch("mutants").values.first
      complete = reused.call
      expect(reused.call("--only", mutant.fetch("id"))).to eq([0, 0])
      expect(reused.call).to eq(complete)

      File.delete(File.join(directory, ".ripr/snapshot.json"))
      expect(reused.call.first).to eq(0)
    end
  end

  it "names the inputs that make the earlier results invalid, but not their values" do
    with_project do |directory|
      message = "no earlier results were reused, because these inputs changed: "
      warned = lambda do |*arguments, env: {}|
        report, error = command(directory, *arguments, env:)
        [report.dig("run", "metrics", "reused").positive?, error[/#{message}([^;\n]*)/, 1]]
      end
      expect(warned.call).to eq([false, nil])
      expect(warned.call(env: { "PROJECT_TOKEN" => "secret-value" })).to eq([false, "$PROJECT_TOKEN"])
      expect(File.read(File.join(directory, ".ripr/snapshot.json"))).not_to include("secret-value")
      File.write(File.join(directory, "test/helper.rb"), "VALUE = 1\n")
      expect(warned.call).to eq([false, "$PROJECT_TOKEN, test/helper.rb"])
      expect(warned.call("--timeout-base", "9000")).to eq([false, "--timeout-base/--timeout-factor"])
      expect(warned.call("--timeout-base", "9000")).to eq([true, nil])

      source = File.join(directory, "lib/sample.rb")
      File.write(source, File.read(source).sub("price * 0.9", "price * 0.8"))
      expect(warned.call("--timeout-base", "9000").last).to be_nil
    end
  end

  it "keeps the results when a variable changes that the project ignores" do
    with_project do |directory|
      File.write(File.join(directory, ".ripr.yml"), "ignore_env: [MY_TOOL_*]\n")
      command(directory)
      report, error = command(directory, env: { "MY_TOOL_LABEL" => "1" })
      expect(report.dig("run", "metrics")).to include("reused" => be_positive, "baseline_reused" => true)
      expect(error).not_to include("no earlier results were reused")

      report, error = command(directory, env: { "OTHER_LABEL" => "1" })
      expect(report.dig("run", "metrics", "reused")).to eq(0)
      expect(error).to include("inputs changed: $OTHER_LABEL; list variables that do not affect the tests in ignore_env")
    end
  end

  it "keeps the results when the tests write an ignored log, but not when a tracked file changes" do
    with_project do |directory|
      FileUtils.mkdir_p(File.join(directory, "test/log"))
      File.write(File.join(directory, ".gitignore"), "test/log/test.log\n")
      File.write(File.join(directory, "test/log/tracked.log"), "1\n")
      test = File.join(directory, "test/sample_test.rb")
      setup = "def setup = File.write('test/log/test.log', rand.to_s, mode: 'a')"
      File.write(test, File.read(test).sub("< Minitest::Test\n", "\\0  #{setup}\n"))
      git(directory, "add", ".")
      reused = -> { command(directory).first.dig("run", "metrics", "reused") }
      expect(reused.call).to eq(0)
      expect(File.size(File.join(directory, "test/log/test.log"))).to be_positive
      expect(reused.call).to be_positive

      File.write(File.join(directory, "test/log/tracked.log"), "2\n")
      expect(reused.call).to eq(0)
    end
  end

  [true, false].each do |repository|
    it "discards the results when a data file of the code changes #{repository ? 'in' : 'outside'} a repository" do
      with_project do |directory|
        FileUtils.mkdir_p(%w[config db].map { |name| File.join(directory, name) })
        File.write(File.join(directory, "config/limit.txt"), "18\n")
        File.write(File.join(directory, "lib/note.txt"), "1\n")
        source = File.join(directory, "lib/sample.rb")
        File.write(source, File.read(source).sub("age >= 18", 'age >= File.read("config/limit.txt").to_i'))
        FileUtils.remove_entry(File.join(directory, ".git")) unless repository
        File.write(File.join(directory, ".gitignore"), ".env\n")
        reused = -> { command(directory).first.dig("run", "metrics", "reused") }
        reused.call
        expect(reused.call).to be_positive

        File.write(File.join(directory, "README.md"), "changed\n")
        File.write(File.join(directory, "db/test.sqlite3"), "changed\n")
        expect(reused.call).to be_positive

        File.write(File.join(directory, "config/limit.txt"), "20\n")
        expect(reused.call).to eq(0)
        File.write(File.join(directory, "lib/note.txt"), "2\n")
        expect(reused.call).to eq(0)
        File.write(File.join(directory, ".env"), "LIMIT=2\n")
        expect(reused.call).to eq(0)
      end
    end
  end

  it "keeps the results when RSpec updates its status file" do
    with_project do |directory|
      FileUtils.mkdir_p(File.join(directory, "spec"))
      File.write(File.join(directory, "spec/sample_spec.rb"), <<~RUBY)
        require_relative "../lib/sample"
        RSpec.configure { |config| config.example_status_persistence_file_path = "spec/examples.txt" }
        RSpec.describe(Sample) { it("rejects a child") { expect(Sample.adult?(17)).to be(false) } }
      RUBY
      reused = -> { command(directory, "--framework", "rspec").first.dig("run", "metrics", "reused") }
      reused.call
      File.write(File.join(directory, "spec/examples.txt"), "example_id | status | run_time |\n")
      expect(reused.call).to be_positive
    end
  end

  it "starts a new worktree with the results of the main one and runs the tests there on the original code" do
    Dir.mktmpdir("ripr-worktree") do |parent|
      with_project do |project|
        directory = File.join(File.realpath(parent), "main (1)")
        FileUtils.cp_r(project, directory)
        test = File.join(directory, "test/sample_test.rb")
        File.write(test, File.read(test).sub("class ", "require_relative \"support/config\"\nclass ")
                                    .sub("< Minitest::Test", "\\0\n  def setup = File.read(\"local.txt\")"))
        FileUtils.mkdir_p(File.join(directory, "test/support"))
        File.write(File.join(directory, "test/support/config.rb"), "CONFIG = 1\n")
        File.write(File.join(directory, ".gitignore"), ".ripr/\nlocal.txt\n")
        git(directory, "add", ".")
        git(directory, "commit", "-qm", "worktrees")
        File.write(File.join(directory, "local.txt"), "")
        run = lambda do |path|
          report, = command(path, "--jobs", "1", env: { "PWD" => path, "PROJECT_HOME" => "#{path}/lib" })
          [report.fetch("run").fetch("metrics").values_at("reused", "baseline_tests_run"), report.fetch("summary")]
        end
        (none, tests), summary = run.call(directory)
        expect([none, tests]).to match([0, be_positive])

        first, second = %w[first second].map do |name|
          File.join(File.realpath(parent), name).tap { |path| git(directory, "worktree", "add", "-q", "--detach", path) }
        end
        FileUtils.cp(File.join(directory, "local.txt"), first)
        expect(run.call(first)).to match([[be_positive, tests], summary])
        expect(run.call(first)).to match([[be_positive, 0], summary])

        _, error = command(second, "--jobs", "1", expected: 4)
        expect(error).to include("local.txt")
      end
    end
  end

  it "reuses results when a test loads a temporary Ruby file, and names a deleted file of the project" do
    with_project do |directory|
      write_test = lambda do |path|
        File.write(File.join(directory, "test/loader_test.rb"), <<~RUBY)
          require "minitest/autorun"
          require "tmpdir"
          SHARED = Dir.mktmpdir
          Minitest.after_run { FileUtils.remove_entry(SHARED) if File.directory?(SHARED) }
          class LoaderTest < Minitest::Test
            def test_load
              Dir.mktmpdir do |directory|
                path = #{path}
                File.write(path, "MADE = 1 unless defined?(MADE)\n")
                load path
                assert_equal 1, MADE
                File.delete(path) unless path.start_with?(SHARED)
              end
            end
          end
        RUBY
      end
      ['File.join(directory, "made.rb")', 'File.join(SHARED, "made.rb")'].each do |path|
        write_test.call(path)
        _, error = command(directory, "--jobs", "1")
        expect(error).not_to include("cannot be reused")
        report, = command(directory, "--jobs", "1")
        expect(report.dig("run", "metrics")).to include("reused" => be_positive, "baseline_tests_run" => 0)
      end

      write_test.call('File.expand_path("made.rb")')
      _, error = command(directory, "--jobs", "1")
      expect(error).to include("results of this run cannot be reused: tests changed or deleted Ruby files that they loaded: made.rb\n")
    end
  end

  it "does not keep the results of more scopes than the limit" do
    Dir.mktmpdir("ripr-scopes") do |directory|
      path = File.join(directory, "snapshot.json")
      data = { "version" => Ripr::Snapshot::VERSION, "mutants" => {} }
      names = (0..Ripr::Snapshot::MAX_SCOPES).map { |index| "scope#{index}" }
      names.each_with_index do |scope, index|
        Ripr::Snapshot.new(path, scope:).write(data.merge("name" => scope))
        File.utime(index, index, File.join(directory, "scopes/#{scope}.json"))
      end
      expect(Dir.children(File.join(directory, "scopes")).sort).to eq(names.drop(1).map { |name| "#{name}.json" })
      expect(names.last(2).map { |scope| Ripr::Snapshot.new(path, scope:).read.fetch("name") }).to eq(names.last(2))
      expect(Ripr::Snapshot.new(path).read.fetch("name")).to eq(names.last)
    end
  end

  it "prints the number of planned mutations and the progress of a long run outside the results" do
    with_project do |directory|
      flags = %w[--jobs 1 --reporter text --operators comparison]
      output, error, = Open3.capture3(RbConfig.ruby, executable, "list", "mutants", *flags, chdir: directory)
      expect(output.lines).to all(start_with("planned lib/"))
      expect(error).to eq("ripr: planned mutations: #{output.lines.size}\n")

      methods = (1..12).map { |index| "  def self.m#{index}(x) = x > #{index}" }
      File.write(File.join(directory, "lib/many.rb"), "module Many\n#{methods.join("\n")}\nend\n")
      File.write(File.join(directory, "test/many_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/many"
        class ManyTest < Minitest::Test
          def test_all = (1..12).each { |index| assert Many.public_send("m\#{index}", index + 1) && !Many.public_send("m\#{index}", index) }
        end
      RUBY
      _, error, = Open3.capture3(RbConfig.ruby, executable, "lib/many.rb", *flags, chdir: directory)
      progress = error.lines.grep(%r{mutation workers \d+/\d+$})
      expect(progress.size).to eq(11)
      expect(progress.first).to include(" 0/")
      expect(progress.last).to match(%r{ (\d+)/\1$})
    end
  end

  it "runs mutations again when a requested reach map is missing" do
    with_project do |directory|
      source = File.join(directory, "lib/sample.rb")
      File.write(source, File.read(source).sub("age >= 18", "age >= 17"))
      options = %w[--since HEAD --jobs 1]

      command(directory, *options)
      command(directory, *options)
      expect(snapshot(directory).fetch("metrics")).to include("reused" => 1)

      _, error = command(directory, *options, "--reach-map", ".ripr/missing-reach-map.json")
      expect(error).to include("reach-map fallback: artifact is missing or too large")
      expect(snapshot(directory).fetch("metrics")).to include("baseline_tests_run" => 2, "reused" => 0)
    end
  end

  it "reuses custom boot results only when the boot inputs are unchanged" do
    with_project do |directory|
      threshold = File.join(directory, "config", "threshold.txt")
      FileUtils.mkdir_p(File.dirname(threshold))
      File.write(threshold, "18\n")
      setup = File.join(directory, "setup.rb")
      File.write(setup, "THRESHOLD = Integer(File.read(#{threshold.dump}))\n")
      source = File.join(directory, "lib", "sample.rb")
      File.write(source, File.read(source).sub("age >= 18", "age >= THRESHOLD"))
      options = %w[--boot setup.rb --jobs 1]

      command(directory, *options)
      expect(snapshot(directory).fetch("metrics")).to include("baseline_tests_run" => 2, "reused" => 0)
      command(directory, *options)
      expect(snapshot(directory).fetch("metrics")).to include("baseline_tests_run" => 0, "reused" => 1)
      command(directory, *options, "--full")
      expect(snapshot(directory).fetch("metrics")).to include("baseline_tests_run" => 2, "reused" => 0)

      File.write(threshold, "19\n")
      command(directory, *options)
      expect(snapshot(directory).fetch("metrics")).to include("baseline_tests_run" => 2, "reused" => 0)
      File.open(setup, "a") { |file| file.puts("Time.now") }
      2.times do
        command(directory, *options)
        expect(snapshot(directory).fetch("metrics")).to include("baseline_tests_run" => 2, "reused" => 0)
      end
    end
  end

  %w[threshold.txt load-path-cache].each do |name|
    it "invalidates the boot cache when an application streams a changed #{name} without Bootsnap" do
      with_project do |directory|
        threshold = File.join(directory, name)
        File.write(threshold, "18\n")
        prelude = File.join(directory, "open_threshold.rb")
        File.write(prelude, <<~RUBY)
          Gem.loaded_specs.delete("bootsnap")
          BOOT_THRESHOLD = File.open(#{threshold.dump}, "rb")
        RUBY
        File.write(File.join(directory, "setup.rb"), "THRESHOLD = Integer(BOOT_THRESHOLD.readpartial(16))\nBOOT_THRESHOLD.close\n")
        source = File.join(directory, "lib/sample.rb")
        File.write(source, File.read(source).sub("age >= 18", "age >= THRESHOLD"))
        options = %w[--boot setup.rb --jobs 1]
        env = { "RUBYOPT" => [ENV.fetch("RUBYOPT", nil), "-r#{prelude}"].compact.join(" ") }

        command(directory, *options, env:)
        command(directory, *options, env:)
        expect(snapshot(directory).fetch("metrics")).to include("baseline_tests_run" => 0, "reused" => 1)

        File.write(threshold, "21\n")
        _, error = command(directory, *options, env:, expected: 4)
        expect(error).to include("baseline failed")
      end
    end
  end

  it "reuses results with a warm Bootsnap cache until an application boot input changes" do
    with_project do |directory|
      cache = File.join(directory, "cache")
      index = File.join(cache, "bootsnap/load-path-cache")
      env = { "RIPR_LOADER" => nil, "BOOTSNAP_CACHE_DIR" => cache, "DISABLE_BOOTSNAP" => nil, "BOOTSNAP_READONLY" => nil,
              "DISABLE_BOOTSNAP_LOAD_PATH_CACHE" => nil, "DISABLE_BOOTSNAP_COMPILE_CACHE" => nil }
      threshold = File.join(directory, "threshold.txt")
      File.write(threshold, "18\n")
      File.write(File.join(directory, "boot_helper.rb"), "THRESHOLD = Integer(File.read(#{threshold.dump}))\n")
      File.write(File.join(directory, "setup.rb"), <<~RUBY)
        require "bootsnap/setup"
        require_relative "boot_helper"
      RUBY
      source = File.join(directory, "lib/sample.rb")
      File.write(source, File.read(source).sub("age >= 18", "age >= THRESHOLD"))
      test = File.join(directory, "test/sample_test.rb")
      File.write(test, File.read(test).sub("adult?(20)", "adult?(18)"))
      options = %w[--boot setup.rb --jobs 1]

      command(directory, *options, env: env)
      expect(snapshot(directory).fetch("metrics")).to include("baseline_tests_run" => 2, "reused" => 0)
      expect(File.file?(index)).to be(true)
      expect(Dir.glob(File.join(cache, "bootsnap/compile-cache-iseq/*/*"))).not_to be_empty

      # Bootsnap's compile fallback on older Rubies reads source files on a cache miss.
      command(directory, *options, env: env)
      command(directory, *options, env: env)
      expect(snapshot(directory).fetch("metrics")).to include("baseline_tests_run" => 0, "reused" => 1)

      File.delete(index)
      command(directory, *options, env: env)
      expect(snapshot(directory).fetch("metrics")).to include("baseline_tests_run" => 0, "reused" => 1)
      expect(File.file?(index)).to be(true)

      File.write(threshold, "19\n")
      _, error = command(directory, *options, env: env, expected: 4)
      expect(error).to include("baseline failed")
    end
  end

  %w[rand srand].each do |operation|
    it "reruns the baseline when boot calls Kernel.#{operation}" do
      with_project do |directory|
        File.write(File.join(directory, "setup.rb"), "Kernel.#{operation}(1)\n")
        options = %w[--boot setup.rb --jobs 1]
        command(directory, *options)

        report, = command(directory, *options)
        expect(report.dig("run", "metrics")).to include("baseline_tests_run" => 2, "reused" => 0)
      end
    end
  end

  it "checks the baseline again when a symlinked boot helper observes a changed path" do
    with_project do |directory|
      Dir.mktmpdir("ripr-boot-link") do |external|
        marker = File.join(external, "marker")
        helper = File.join(directory, "helper.rb")
        File.write(helper, "THRESHOLD = File.exist?(#{marker.dump}) ? 30 : 18\n")
        link = File.join(external, "linked-helper.rb")
        File.symlink(helper, link)
        File.write(File.join(directory, "setup.rb"), "require #{link.dump}\n")
        source = File.join(directory, "lib/sample.rb")
        File.write(source, File.read(source).sub("age >= 18", "age >= THRESHOLD"))
        options = %w[--boot setup.rb --jobs 1]

        command(directory, *options)
        command(directory, *options)
        expect(snapshot(directory).fetch("metrics")).to include("baseline_tests_run" => 0, "reused" => 1)

        File.write(marker, "present")
        _, error = command(directory, *options, expected: 4)
        expect(error).to include("baseline failed")
      end
    end
  end

  { "external boot" => 0, "external boot helper" => 1, "delegated external boot helpers" => 3 }.each do |description, hops|
    it "checks the baseline again when #{description} observes a changed path" do
      with_project do |directory|
        Dir.mktmpdir("ripr-external-boot") do |external|
          marker = File.join(external, "marker")
          setup = File.join(external, "setup.rb")
          File.write(setup, "THRESHOLD = File.exist?(#{marker.dump}) ? 30 : 18\n")
          if hops.positive?
            (hops - 1).times do |index|
              helper = File.join(external, "helper_#{index}.rb")
              File.write(helper, "require #{setup.dump}\n")
              setup = helper
            end
            entry = File.join(directory, "setup.rb")
            File.write(entry, "require #{setup.dump}\n")
            setup = entry
          end

          source = File.join(directory, "lib", "sample.rb")
          File.write(source, File.read(source).sub("age >= 18", "age >= THRESHOLD"))
          options = ["--boot", setup, "--jobs", "1"]
          command(directory, *options)
          File.write(marker, "present\n")
          _, error = command(directory, *options, expected: 4)
          expect(error).to include("baseline failed")
        end
      end
    end
  end

  it "reuses cached results when the automatic memory limit changes" do
    with_project do |directory|
      worker_memory = File.expand_path("../lib/ripr/engine/worker_memory.rb", __dir__)
      stub = File.join(directory, "worker_limit.rb")
      memory_limit = File.join(directory, ".ripr/worker-limit")
      FileUtils.mkdir_p(File.dirname(memory_limit))
      File.write(stub, <<~RUBY)
        require "etc"
        require #{worker_memory.dump}
        Etc.define_singleton_method(:nprocessors) { 4 }
        Ripr::Engine::WorkerMemory.define_singleton_method(:limit) { Integer(File.read(#{memory_limit.dump})) }
      RUBY

      %w[1 2].each do |limit|
        File.write(memory_limit, limit)
        _, error, status = Open3.capture3(RbConfig.ruby, "-r", stub, executable,
                                          "--jobs", "auto", "--operators", "comparison", chdir: directory)
        expect(status.exitstatus).to eq(0), error
      end

      expect(snapshot(directory).fetch("metrics")).to include("baseline_tests_run" => 0, "reused" => 1)
    end
  end

  it "reuses results of another number of workers, except when only one worker runs" do
    with_project do |directory|
      reused = %w[2 3 1 1].map do |jobs|
        _, error, status = Open3.capture3(RbConfig.ruby, executable, "--jobs", jobs, "--operators", "comparison", chdir: directory)
        expect(status.exitstatus).to eq(0), error
        snapshot(directory).fetch("metrics").fetch("reused")
      end

      expect(reused).to eq([0, 1, 0, 1])
    end
  end

  %w[load_iseq require].each do |mode|
    it "rejects source preloaded without instrumentation using #{mode}" do
      with_project do |directory|
        source = File.join(directory, "lib/sample.rb")
        output, error, status = Open3.capture3({ "RIPR_LOADER" => mode }, RbConfig.ruby, "-r", source, executable,
                                               "--full", "--reporter", "agent", chdir: directory)
        expect(status.exitstatus).to eq(1), error
        expect(error).to include("lib/sample.rb", "loaded before ripr")
        expect(output).to be_empty
        expect(File.exist?(File.join(directory, ".ripr/snapshot.json"))).to be(false)
      end
    end
  end

  it "allows preloaded files that have no selected mutation sites" do
    with_project do |directory|
      helper = File.join(directory, "lib/constants.rb")
      File.write(helper, "module PreloadedConstants; VALUE = 7; end\n")
      output, error, status = Open3.capture3(RbConfig.ruby, "-r", helper, executable, "--operators", "comparison",
                                             "--full", "--reporter", "agent", chdir: directory)
      expect(status.exitstatus).to eq(0), error
      expect(JSON.parse(output).fetch("gaps").first.fetch("kind")).to eq("not_infected")
    end
  end

  it "recognizes a preloaded target through a realpath alias" do
    with_project do |directory|
      source = File.join(directory, "lib/sample.rb")
      alias_path = File.join(directory, "preload.rb")
      File.symlink(source, alias_path)
      output, error, status = Open3.capture3(RbConfig.ruby, "-r", alias_path, executable, "--full", "--reporter", "agent",
                                             chdir: directory)
      expect(status.exitstatus).to eq(1), error
      expect(error).to include("lib/sample.rb", "loaded before ripr")
      expect(output).to be_empty
    end
  end

  { "plain execution" => [], "custom boot" => %w[--boot setup.rb] }.to_a.product(%w[external linked]).each do |(mode, options), origin|
    it "rechecks preloaded #{origin} Ruby helpers during #{mode}" do
      with_project do |directory|
        source = File.join(directory, "lib/sample.rb")
        File.write(source, File.read(source).sub("age >= 18", "age >= ADULT_AGE"))
        File.write(File.join(directory, "setup.rb"), "nil\n")

        Dir.mktmpdir("ripr-preloaded-helper") do |external|
          preload = File.join(external, "age.rb")
          helper = origin == "linked" ? File.join(directory, "support/age.rb") : preload
          FileUtils.mkdir_p(File.dirname(helper))
          File.write(helper, "ADULT_AGE = 18\n")
          File.symlink(helper, preload) if origin == "linked"
          env = { "RUBYOPT" => [ENV.fetch("RUBYOPT", nil), "-r#{preload}"].compact.join(" ") }

          cold, = command(directory, *options, env:)
          expect(cold.fetch("summary")).to include("killed" => 0, "not_infected" => 1)
          warm, = command(directory, *options, env:)
          expect(warm.dig("run", "metrics")).to include("baseline_tests_run" => 0, "reused" => 1)

          File.write(helper, "ADULT_AGE = 20\n")
          updated, = command(directory, *options, env:)
          full, = command(directory, *options, "--full", env:)
          expect(full.fetch("summary")).to include("killed" => 1, "not_infected" => 0)
          expect(updated.fetch("summary")).to eq(full.fetch("summary"))
          expect(updated.dig("run", "metrics")).to include("baseline_tests_run" => 2, "reused" => 0)
        end
      end
    end
  end

  it "rechecks a preloaded editable path gem when its Ruby file changes" do
    with_project do |directory|
      Dir.mktmpdir("ripr-editable-dependency") do |external|
        dependency = File.join(external, "age")
        source = File.join(directory, "lib/sample.rb")
        File.write(source, File.read(source).sub("age >= 18", "age >= ADULT_AGE"))
        helper = File.join(dependency, "lib", "editable_age.rb")
        FileUtils.mkdir_p(File.dirname(helper))
        File.write(helper, "ADULT_AGE = 18\n")
        File.write(File.join(dependency, "editable_age.gemspec"), <<~RUBY)
          Gem::Specification.new do |spec|
            spec.name = "editable_age"
            spec.version = "1.0.0"
            spec.summary = "Age fixture"
            spec.authors = ["Ripr"]
            spec.files = ["lib/editable_age.rb"]
          end
        RUBY
        gemfile = File.join(external, "Gemfile")
        ripr = File.expand_path("..", __dir__)
        File.write(gemfile, <<~RUBY)
          source "https://rubygems.org"
          gem "ripr", path: #{ripr.dump}
          gem "editable_age", path: #{dependency.dump}
          gem "minitest", ">= 5", "< 7"
        RUBY
        path = Bundler.settings[:path]
        env = { "BUNDLE_GEMFILE" => gemfile, "RUBYOPT" => "-rbundler/setup -reditable_age",
                "BUNDLE_PATH" => (File.expand_path(path, Bundler.root) if path) }

        Bundler.with_unbundled_env do
          _, error, status = Open3.capture3(env.except("RUBYOPT"), RbConfig.ruby, "-S", "bundle", "lock", "--local", chdir: external)
          expect(status).to be_success, error
          command(directory, "--jobs", "1", env:)
          warm, = command(directory, "--jobs", "1", env:)
          expect(warm.dig("run", "metrics")).to include("baseline_tests_run" => 0, "reused" => 1)

          File.write(helper, "ADULT_AGE = 20\n")
          updated, = command(directory, "--jobs", "1", env:)
          expect(updated.fetch("summary")).to include("killed" => 1, "not_infected" => 0)
          expect(updated.dig("run", "metrics")).to include("baseline_tests_run" => 2, "reused" => 0)
        end
      end
    end
  end

  it "selects changed nodes or their entire method and treats --full as a full run" do
    with_project do |directory|
      source_path = File.join(directory, "lib/sample.rb")
      source = File.read(source_path).sub("age >= 18", "limit = 18\n    age >= limit")
      File.write(source_path, source)
      git(directory, "add", "lib/sample.rb")
      git(directory, "commit", "-qm", "two-line method")
      File.write(source_path, source.sub("limit = 18", "limit = 19"))
      report, = command(directory, "--since", "HEAD", "--scope", "node")
      expect(report.fetch("gaps")).to be_empty
      expect(report.fetch("summary").fetch("not_reached")).to eq(0)
      report, error = command(directory, "--since", "HEAD", "--scope", "method")
      expect(report.fetch("gaps").map { |gap| gap.fetch("subject") }).to eq(["Sample.adult?"])
      expect(error).not_to include("--full")
      report, error = command(directory, "--full", "--since", "HEAD", "--scope", "node")
      expect(report.fetch("gaps").map { |gap| gap.fetch("subject") }).to include("Sample.adult?")
      expect(error).to include("ripr: --full ignores --since and selects every mutation\n")
    end
  end

  it "lists only the mutations that --since or --only selects" do
    with_project do |directory|
      File.write(File.join(directory, "lib/extra.rb"), "module Extra; def self.adult?(age); age >= 18; end; end\n")
      listed = lambda do |*arguments|
        _, error, status = Open3.capture3(RbConfig.ruby, executable, "list", "mutants", "--operators", "comparison", *arguments,
                                          "--reporter", "json", "--report-dir", "out", chdir: directory)
        expect(status).to be_success, error
        files = JSON.parse(File.read(File.join(directory, "out/mutation.json"))).fetch("files")
        files.transform_values { |file| file.fetch("mutants").map { |mutant| mutant.fetch("id") } }.reject { |_, ids| ids.empty? }
      end

      all = listed.call
      expect(all.keys).to include("lib/extra.rb", "lib/sample.rb")
      expect(listed.call("--since", "HEAD")).to eq(all.slice("lib/extra.rb"))

      id = all.fetch("lib/sample.rb").first
      expect(listed.call("--only", id)).to eq("lib/sample.rb" => [id])
    end
  end

  it "selects new source files and validates --only ids" do
    with_project do |directory|
      File.write(File.join(directory, "lib/extra file.rb"), "module Extra; def self.adult?(age); age >= 18; end; end\n")
      report, = command(directory, "--since", "HEAD")
      expect(report.fetch("gaps").map { |gap| gap.fetch("subject") }).to eq(["Extra.adult?"])
      _, error = command(directory, "--only", "missing-id", expected: 1)
      expect(error).to include("unknown mutant")
    end
  end

  it "selects mutations reached by changed test files when requested" do
    with_project do |directory|
      source = File.join(directory, "lib/sample.rb")
      File.open(source, "a") { |file| file.puts "module Sample; def self.other?(value); value >= 2; end; end" }
      FileUtils.mkdir_p(File.join(directory, "checks"))
      other_test = File.join(directory, "checks/other_test.rb")
      File.write(other_test, <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"
        class OtherTest < Minitest::Test
          def test_other
            assert Sample.other?(2)
          end
        end
      RUBY
      git(directory, "add", "lib", "test", "checks")
      git(directory, "commit", "-qm", "independent tests")
      options = ["--since", "HEAD", "--tests", "test/**/*_test.rb", "--tests", "./checks/**/*_test.rb"]

      test = File.join(directory, "test/sample_test.rb")
      File.write(test, File.read(test).sub("adult?(20)", "adult?(21)"))
      report, = command(directory, *options)
      expect(report.fetch("gaps")).to be_empty
      command(directory, *options, "--include-tests-diff")
      expect(snapshot(directory).fetch("mutants").values.map { |mutant| mutant.fetch("subject") }).to eq(["Sample.adult?"])

      File.write(test, File.read(test).sub("assert Sample.adult?(21)", "assert true").sub("refute Sample.adult?(10)", "refute false"))
      command(directory, *options, "--include-tests-diff")
      expect(snapshot(directory).fetch("mutants").values.map { |mutant| mutant.values_at("subject", "status") })
        .to eq([["Sample.adult?", "not_reached"]])

      File.unlink(other_test)
      command(directory, *options, "--include-tests-diff")
      expect(snapshot(directory).fetch("mutants").values.map { |mutant| mutant.fetch("subject") })
        .to contain_exactly("Sample.adult?", "Sample.other?")
    end
  end

  it "reuses an independent RSpec result across method-body edits" do
    with_project do |directory|
      FileUtils.mkdir_p(File.join(directory, "spec"))
      File.write(File.join(directory, "spec/sample_spec.rb"), <<~RUBY)
        require_relative "../lib/sample"
        RSpec.describe Sample do
          it "exercises the adult boundary" do
            Sample.adult?(18)
            expect(Sample.adult?(20)).to be(true)
          end
          it("checks a different boundary") { expect(Sample.other?(5)).to be(true) }
        end
      RUBY
      source = File.join(directory, "lib/sample.rb")
      File.open(source, "a") { |file| file.puts "module Sample; def self.other?(value); value >= 5; end; end" }

      command(directory, "--call-graph-reuse")
      before = snapshot(directory).fetch("mutants").values.find { |mutant| mutant["subject"] == "Sample.adult?" }
      expect(before).to include("status" => "not_revealed", "propagation" => a_kind_of(Hash))
      File.write(source, File.read(source).sub("value >= 5", "value >= 4"))
      command(directory, "--call-graph-reuse")
      reused = snapshot(directory).fetch("mutants").values.select { |mutant| mutant["reused"] }
      expect(reused).to contain_exactly(include("subject" => "Sample.adult?", **before.slice("status", "propagation")))
    end
  end

  it "diagnoses a survivor again when a method that only the original code runs changes" do
    with_project do |directory|
      File.write(File.join(directory, "lib/sample.rb"), <<~RUBY)
        module Sample
          def self.bonus; 1; end
          def self.price(value)
            return bonus if value >= 5
            1 + 1
          end
        end
      RUBY
      FileUtils.rm_rf(File.join(directory, "test"))
      FileUtils.mkdir_p(File.join(directory, "test"))
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"
        class SampleTest < Minitest::Test
          def test_price = assert_operator(Sample.price(5), :>, 0)
        end
      RUBY
      diagnosis = lambda do
        command(directory)
        snapshot(directory).fetch("mutants").values.find { |mutant| mutant["mutated"] == "value > 5" }&.slice("status", "reused")
      end
      expect(diagnosis.call).to eq("status" => "not_revealed")
      source = File.join(directory, "lib/sample.rb")
      File.write(source, File.read(source).sub("bonus; 1", "bonus; 2"))
      expect(diagnosis.call).to eq("status" => "not_propagated")
    end
  end

  it "ignores call-graph reuse when an inherited environment change enables an assertion" do
    with_project do |directory|
      FileUtils.mkdir_p(File.join(directory, "spec"))
      File.write(File.join(directory, "spec/sample_spec.rb"), <<~RUBY)
        require_relative "../lib/sample"
        RSpec.describe Sample do
          it "checks the adult boundary when requested" do
            boundary = Sample.adult?(18)
            expect(boundary).to be(true) if ENV.fetch("RIPR_ASSERT_BOUNDARY") == "yes"
            expect(Sample.adult?(20)).to be(true)
          end
        end
      RUBY
      source = File.join(directory, "lib/sample.rb")
      disabled = { "RIPR_ASSERT_BOUNDARY" => "no" }
      enabled = { "RIPR_ASSERT_BOUNDARY" => "yes" }
      options = %w[--call-graph-reuse]

      command(directory, *options, env: disabled)
      File.write(source, File.read(source).sub("x + 1", "x + 2"))
      reused, = command(directory, *options, env: disabled)
      expect(reused.dig("run", "metrics")).to include("baseline_tests_run" => 1, "reused" => 1)

      File.write(source, File.read(source).sub("x + 2", "x + 3"))
      updated, = command(directory, *options, env: enabled)
      full, = command(directory, *options, "--full", env: enabled)
      expect(full.fetch("summary")).to include("killed" => 1)
      expect(updated.fetch("summary")).to eq(full.fetch("summary"))
      expect(updated.dig("run", "metrics")).to include("baseline_tests_run" => 1, "reused" => 0)
    end
  end

  it "observes only selected sites and refreshes evidence when the scope expands" do
    with_project do |directory|
      source = File.join(directory, "lib/sample.rb")
      File.write(source, <<~RUBY)
        module Sample
          def self.first?(value); value >= 18; end
          def self.second?(value); value >= 18; end
        end
      RUBY
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"
        class SampleTest < Minitest::Test
          def test_both
            assert Sample.first?(20)
            assert Sample.second?(18)
          end
        end
      RUBY
      git(directory, "add", "lib", "test")
      git(directory, "commit", "-qm", "two comparisons")
      File.write(source, File.read(source).sub("first?(value); value >= 18", "first?(value); value >= 19"))

      command(directory, "--since", "HEAD")
      narrow = snapshot(directory)
      expect(narrow.fetch("mutants").values.map { |m| m.fetch("subject") }).to eq(["Sample.first?"])
      first = narrow.fetch("mutants").values.first
      expect(first.fetch("status")).to eq("not_infected")
      expect(narrow.fetch("baseline").fetch("probe").fetch("reach").keys).to eq([first.fetch("site")])

      command(directory, "--since", "HEAD")
      expect(snapshot(directory).fetch("metrics")).to include("baseline_tests_run" => 0, "reused" => 1)

      command(directory)
      expanded = snapshot(directory)
      expect(expanded.fetch("metrics").fetch("baseline_tests_run")).to eq(1)
      expect(expanded.fetch("mutants").values.to_h { |m| m.values_at("subject", "status") })
        .to eq("Sample.first?" => "not_infected", "Sample.second?" => "killed")
    end
  end

  it "reuses an unchanged baseline and results but verifies an explicit --only request" do
    with_project do |directory|
      report, = command(directory)
      boundary = report.fetch("gaps").find { |gap| gap.fetch("subject") == "Sample.adult?" }
      expect(snapshot(directory).fetch("metrics")).to include("baseline_tests_run" => 2, "reused" => 0)
      command(directory)
      expect(snapshot(directory).fetch("metrics")).to include("baseline_reused" => true, "baseline_tests_run" => 0, "reused" => 1)
      report, = command(directory, "--only", boundary.fetch("id"))
      expect(report.fetch("gaps").first.fetch("kind")).to eq("not_infected")
      expect(snapshot(directory).fetch("metrics").fetch("reused")).to eq(0)
      expect(snapshot(directory).fetch("mutants").fetch(boundary.fetch("full_id"))).to have_key("verified")
    end
  end

  it "rebuilds cached observations and verdicts after an inherited environment change" do
    with_project do |directory|
      test = File.join(directory, "test/sample_test.rb")
      File.write(test, File.read(test).sub("adult?(20)", 'adult?(Integer(ENV.fetch("RIPR_TEST_AGE")))'))
      warm_env = { "RIPR_TEST_AGE" => "20" }
      changed_env = { "RIPR_TEST_AGE" => "18" }

      cold, = command(directory, env: warm_env)
      expect(cold.fetch("summary")).to include("killed" => 0, "not_infected" => 1)
      warm, = command(directory, env: warm_env)
      expect(warm.dig("run", "metrics")).to include("baseline_tests_run" => 0, "reused" => 1)

      updated, = command(directory, env: changed_env)
      full, = command(directory, "--full", env: changed_env)
      expect(full.fetch("summary")).to include("killed" => 1, "not_infected" => 0)
      expect(updated.fetch("summary")).to eq(full.fetch("summary"))
      expect(updated.dig("run", "metrics")).to include("baseline_tests_run" => 2, "reused" => 0)
    end
  end

  it "reuses results when the program that starts ripr leaves another directory in PWD" do
    with_project do |directory|
      command(directory, env: { "PWD" => directory })
      [Dir.tmpdir, nil].each do |value|
        warm, = command(directory, env: { "PWD" => value })
        expect(warm.dig("run", "metrics")).to include("baseline_tests_run" => 0, "reused" => 1)
      end
    end
  end

  it "reuses results when only variables of the session or CI run change" do
    with_project do |directory|
      session = lambda do |id|
        %w[OLDPWD SHLVL VSCODE_GIT_IPC_HANDLE GNOME_TERMINAL_SCREEN XDG_SESSION_ID STARSHIP_SESSION_KEY ATUIN_SESSION NVIM
           TMUX_PANE GHOSTTY_SURFACE_ID TERM_SESSION_ID CLAUDE_CODE_SESSION_ID AI_AGENT GITHUB_RUN_ID GITHUB_SHA GITHUB_ENV
           ACTIONS_RUNTIME_TOKEN RUNNER_TRACKING_ID HCA_CLOUD_PROVIDER SGX_AESM_ADDR INVOCATION_ID HOSTNAME CIRCLE_BUILD_NUM
           CI_JOB_ID CI_COMMIT_SHA CI_REPOSITORY_URL GITLAB_USER_ID BUILDKITE_JOB_ID TRAVIS_BUILD_ID BUILD_NUMBER GIT_COMMIT
           RIPR_ACTION_SINCE]
          .to_h { |name| [name, id] }
      end
      command(directory, env: session.call("1"))
      warm, = command(directory, env: session.call("2"))
      expect(warm.dig("run", "metrics")).to include("baseline_tests_run" => 0, "reused" => 1)

      %w[GITHUB_ACTIONS CI_ENVIRONMENT_NAME TERM_PROGRAM NVIM_MODE].each do |name|
        changed, = command(directory, env: session.call("2").merge(name => "changed"))
        expect(changed.dig("run", "metrics")).to include("reused" => 0)
      end
    end
  end

  it "runs only new tests in the baseline and invalidates a formerly unreached mutation" do
    with_project do |directory|
      File.write(File.join(directory, "lib/sample.rb"), <<~RUBY)
        module Sample
          def self.adult?(age); age >= 18; end
          def self.unused(age); age >= 18; end
        end
      RUBY
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"
        class SampleTest < Minitest::Test
          def test_adult
            assert Sample.adult?(20)
          end
        end
      RUBY
      command(directory)
      File.write(File.join(directory, "test/boundary_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"
        class BoundaryTest < Minitest::Test
          def test_unused_boundary
            assert Sample.unused(18)
          end
        end
      RUBY
      command(directory)
      data = snapshot(directory)
      expect(data.fetch("metrics")).to include("baseline_reused" => true, "baseline_tests_run" => 1, "reused" => 1)
      unused = data.fetch("mutants").values.find { |mutant| mutant.fetch("subject") == "Sample.unused" }
      expect(unused.fetch("status")).to eq("killed")
      expect(data.fetch("baseline").fetch("tests").keys).to include("SampleTest#test_adult", "BoundaryTest#test_unused_boundary")
      File.unlink(File.join(directory, "test/boundary_test.rb"))
      command(directory)
      data = snapshot(directory)
      unused = data.fetch("mutants").values.find { |mutant| mutant.fetch("subject") == "Sample.unused" }
      expect(unused.fetch("status")).to eq("not_reached")
      expect(data.fetch("baseline").fetch("tests").keys).to eq(["SampleTest#test_adult"])
      observed_left = data.fetch("baseline").fetch("probe").fetch("samples").values.flatten(1).map(&:first)
      expect(observed_left).not_to include(18)
    end
  end

  it "tests again only mutations that an edited test reaches, unless the edit changes shared setup" do
    with_project do |directory|
      File.write(File.join(directory, "lib/sample.rb"), <<~RUBY)
        module Sample
          def self.adult?(age); age >= 18; end
          def self.senior?(age); age >= 65; end
        end
      RUBY
      File.unlink(File.join(directory, "test/sample_test.rb"))
      File.write(File.join(directory, "test/helper.rb"), "require 'minitest/autorun'\nrequire_relative '../lib/sample'\n")
      %w[adult senior].each do |name|
        File.write(File.join(directory, "test/#{name}_test.rb"), <<~RUBY)
          require_relative "helper"
          class #{name.capitalize}Test < Minitest::Test
            def setup = @age = 80
            def test_#{name}
              assert Sample.#{name}?(@age)
            end
          end
        RUBY
      end
      statuses = lambda do |*options|
        command(directory, *options)
        data = snapshot(directory)
        [data.fetch("mutants").values.to_h { |mutant| mutant.values_at("subject", "status") }, data.fetch("metrics").fetch("reused")]
      end
      expect(statuses.call).to eq([{ "Sample.adult?" => "not_infected", "Sample.senior?" => "not_infected" }, 0])

      senior = File.join(directory, "test/senior_test.rb")
      File.write(senior, File.read(senior).sub("?(@age)", "?(65)"))
      updated, reused = statuses.call
      expect(reused).to eq(1)
      expect(updated).to eq({ "Sample.adult?" => "not_infected", "Sample.senior?" => "killed" })
      expect(statuses.call("--full").first).to eq(updated)

      File.write(senior, "class AdultTest < Minitest::Test\n  def setup = @age = 18\nend\n", mode: "a")
      updated, reused = statuses.call
      expect(reused).to eq(0)
      expect(updated).to eq({ "Sample.adult?" => "killed", "Sample.senior?" => "killed" })
    end
  end

  it "tests again only the mutations of a test file whose setup changes or that is new" do
    with_project do |directory|
      File.write(File.join(directory, "lib/sample.rb"), <<~RUBY)
        module Sample
          def self.adult?(age); age >= 18; end
          def self.senior?(age); age >= 65; end
        end
      RUBY
      write = lambda do |file, name, age|
        File.write(File.join(directory, "test/#{file}_test.rb"), <<~RUBY)
          require "minitest/autorun"
          require_relative "../lib/sample"
          class #{file.capitalize}Test < Minitest::Test
            def setup = @age = #{age}
            def test_#{name} = assert(Sample.#{name}?(@age))
          end
        RUBY
      end
      write.call("sample", "adult", 80)
      write.call("senior", "senior", 80)
      run = lambda do |*options|
        command(directory, *options)
        data = snapshot(directory)
        [*data.fetch("mutants").values.map do |mutant|
          mutant.fetch("status")
        end, *data.fetch("metrics").values_at("reused", "baseline_tests_run")]
      end
      expect(run.call).to eq(["not_infected", "not_infected", 0, 2])

      write.call("senior", "senior", 65)
      expect(run.call).to eq(["not_infected", "killed", 1, 1])
      write.call("boundary", "adult", 18)
      expect(run.call).to eq(["killed", "killed", 1, 1])
      expect(run.call("--full")).to eq(["killed", "killed", 0, 3])
    end
  end

  { "adding" => [nil, 18, 20], "editing" => [20, 18, 20], "removing" => [20, nil, 18] }.each do |change, (before, after, default)|
    it "refreshes other tests' baseline observations when #{change} shared test setup" do
      with_project do |directory|
        File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
          require "minitest/autorun"
          require_relative "../lib/sample"
          class SampleTest < Minitest::Test
            def test_adult
              age = defined?(SHARED_TEST_AGE) ? SHARED_TEST_AGE : #{default}
              assert Sample.adult?(age)
            end
          end
        RUBY
        setup = File.join(directory, "test/setup_test.rb")
        write_setup = lambda do |age|
          File.write(setup, <<~RUBY)
            require "minitest/autorun"
            SHARED_TEST_AGE = #{age}
            class SetupTest < Minitest::Test
              def test_age = assert(SHARED_TEST_AGE.positive?)
            end
          RUBY
        end
        write_setup.call(before) if before
        cold, = command(directory)
        expect(cold.fetch("summary")).to include("killed" => 0, "not_infected" => 1)

        after ? write_setup.call(after) : File.unlink(setup)
        updated, = command(directory)
        full, = command(directory, "--full")
        expect(full.fetch("summary")).to include("killed" => 1, "not_infected" => 0)
        expect(updated.fetch("summary")).to eq(full.fetch("summary"))
        expect(updated.dig("run", "metrics")).to include("baseline_tests_run" => after ? 2 : 1, "reused" => 0)
      end
    end
  end

  it "refreshes retained tests when a registration hook changes their shared setup" do
    with_project do |directory|
      File.write(File.join(directory, "test/registration.rb"), <<~RUBY)
        module SetupObserver
          def inherited(test)
            super
            Object.const_set(:SHARED_TEST_AGE, 18) if test.name == "OptionalTest"
          end
        end
        Minitest::Test.singleton_class.prepend(SetupObserver)
      RUBY
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"
        require_relative "registration"
        class SampleTest < Minitest::Test
          def test_adult
            age = defined?(SHARED_TEST_AGE) ? SHARED_TEST_AGE : 20
            assert Sample.adult?(age)
          end
        end
      RUBY
      cold, = command(directory)
      expect(cold.fetch("summary")).to include("killed" => 0, "not_infected" => 1)

      File.write(File.join(directory, "test/z_optional_test.rb"), <<~RUBY)
        class OptionalTest < Minitest::Test
          def test_registration = assert(true)
        end
      RUBY
      updated, = command(directory)
      full, = command(directory, "--full")
      expect(full.fetch("summary")).to include("killed" => 1, "not_infected" => 0)
      expect(updated.fetch("summary")).to eq(full.fetch("summary"))
    end
  end

  it "refreshes retained tests when they call a helper declared in another test file" do
    with_project do |directory|
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"
        class SampleTest < Minitest::Test
          def test_adult = assert(Sample.adult?(AgeTest.new(:test_age).age))
        end
      RUBY
      helper = File.join(directory, "test/age_test.rb")
      File.write(helper, <<~RUBY)
        require "minitest/autorun"
        class AgeTest < Minitest::Test
          def age = 20
          def test_age = assert(age.positive?)
        end
      RUBY
      cold, = command(directory)
      expect(cold.fetch("summary")).to include("killed" => 0, "not_infected" => 1)

      File.write(helper, File.read(helper).sub("def age = 20", "def age = 18"))
      updated, = command(directory)
      full, = command(directory, "--full")
      expect(full.fetch("summary")).to include("killed" => 1, "not_infected" => 0)
      expect(updated.fetch("summary")).to eq(full.fetch("summary"))
    end
  end

  it "invalidates unchanged caller results when a different target method changes" do
    with_project do |directory|
      File.write(File.join(directory, "lib/sample.rb"), <<~RUBY)
        module Sample
          def self.limit; 18; end
          def self.adult?(age); age >= limit; end
        end
      RUBY
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"
        class SampleTest < Minitest::Test
          def test_boundary; assert Sample.adult?(18); end
        end
      RUBY
      command(directory)
      before = snapshot(directory)
      expect(before.fetch("mutants").values.first.fetch("status")).to eq("killed")
      source_path = File.join(directory, "lib/sample.rb")
      File.write(source_path, File.read(source_path).sub("self.limit; 18", "self.limit; 17"))
      report, = command(directory)
      expect(report.fetch("gaps").first.fetch("kind")).to eq("not_infected")
      after = snapshot(directory)
      expect(after.fetch("mutants").values.first.fetch("method_hash")).to eq(before.fetch("mutants").values.first.fetch("method_hash"))
      expect(after.fetch("metrics")).to include("baseline_reused" => false, "baseline_tests_run" => 1, "reused" => 0)
    end
  end

  it "retains not_infected when verification succeeds and preserves cache after a failed baseline" do
    with_project do |directory|
      report, = command(directory, "--verify-not-infected")
      expect(report.fetch("gaps").first.fetch("kind")).to eq("not_infected")
      cache_path = File.join(directory, ".ripr/snapshot.json")
      previous = File.read(cache_path)
      File.write(File.join(directory, "test/failing_test.rb"), <<~RUBY)
        require "minitest/autorun"
        class FailingTest < Minitest::Test
          def test_failure; flunk "broken baseline"; end
        end
      RUBY
      _, error = command(directory, expected: 4)
      expect(error).to include("broken baseline")
      expect(File.read(cache_path)).to eq(previous)
    end
  end

  it "applies valid acceptances during planning and warns when their method changes" do
    with_project do |directory|
      command(directory)
      boundary = snapshot(directory).fetch("mutants").values.first
      ledger = [boundary.slice("full_id", "method_hash").merge("reason" => "Equivalent for the specified domain")]
      File.write(File.join(directory, "ripr.accepted.yml"), ledger.to_yaml)
      report, = command(directory)
      expect(report.fetch("summary").fetch("accepted")).to eq(1)
      source_path = File.join(directory, "lib/sample.rb")
      File.write(source_path, File.read(source_path).sub("age >= 18", "age >= 19"))
      report, error = command(directory)
      expect(report.fetch("summary").fetch("accepted")).to eq(0)
      expect(error).to include("stale acceptance")
    end
  end

  it "warns about acceptances whose mutation no longer exists" do
    with_project do |directory|
      command(directory)
      accepted = snapshot(directory).fetch("mutants").values.first
      entry = accepted.slice("id", "full_id", "operator", "method_hash").merge("reason" => "Equivalent for the specified domain")
      gone = entry.merge("id" => "gone", "full_id" => entry.fetch("full_id").sub("adult?", "removed?"))
      unselected = gone.merge("id" => "unselected", "full_id" => gone.fetch("full_id").sub("removed?", "other?"), "operator" => "case_in")
      File.write(File.join(directory, "ripr.accepted.yml"), [entry, gone, unselected].to_yaml)
      _, error = command(directory)
      expect(error.lines.grep(/unused acceptance/)).to match([a_string_including("unused acceptance gone: no mutation in lib/sample.rb")])
    end
  end

  it "merges RSpec baseline results when a new example file reaches the boundary" do
    with_project do |directory|
      FileUtils.remove_entry(File.join(directory, "test"))
      rspec_fixture = fixture.sub("minitest_basic", "rspec_basic")
      FileUtils.cp_r(File.join(rspec_fixture, "spec"), File.join(directory, "spec"))
      command(directory)
      command(directory)
      expect(snapshot(directory).fetch("metrics")).to include("baseline_reused" => true, "baseline_tests_run" => 0, "reused" => 1)
      File.write(File.join(directory, "spec/boundary_spec.rb"), <<~RUBY)
        require_relative "../lib/sample"
        RSpec.describe "adult boundary" do
          it "accepts eighteen" do
            expect(Sample.adult?(18)).to be(true)
          end
        end
      RUBY
      command(directory)
      data = snapshot(directory)
      expect(data.fetch("metrics")).to include("baseline_reused" => true, "baseline_tests_run" => 1, "reused" => 0)
      expect(data.fetch("mutants").values.first.fetch("status")).to eq("killed")
      expect(data.fetch("baseline").fetch("tests").length).to eq(3)
    end
  end

  { "at test loading" => false, "during tests" => true }.each do |phase, lazy|
    it "rebuilds the baseline and verdict after a project helper required #{phase} changes" do
      with_project do |directory|
        FileUtils.mkdir_p(File.join(directory, "support"))
        helper = File.join(directory, "support/age.rb")
        File.write(helper, "ADULT_AGE = 20\n")
        test = File.join(directory, "test/sample_test.rb")
        require_helper = "require_relative '../support/age'"
        source = File.read(test).sub("adult?(20)", "adult?(ADULT_AGE)")
        source = if lazy
                   source.sub("def test_adult\n", "def test_adult\n    #{require_helper}\n")
                 else
                   "#{require_helper}\n#{source}"
                 end
        File.write(test, source)

        cold, = command(directory)
        expect(cold.fetch("summary")).to include("killed" => 0, "not_infected" => 1)
        warm, = command(directory)
        expect(warm.dig("run", "metrics")).to include("baseline_tests_run" => 0, "reused" => 1)

        extra_test = File.join(directory, "test/other_test.rb")
        File.write(extra_test, "class OtherTest < Minitest::Test\n  def test_other = assert(true)\nend\n")
        partial, = command(directory)
        expect(partial.dig("run", "metrics")).to include("baseline_reused" => true, "baseline_tests_run" => 1)

        File.write(helper, "ADULT_AGE = 18\n")
        updated, = command(directory)
        expect(updated.fetch("summary")).to include("killed" => 1, "not_infected" => 0)
        expect(updated.dig("run", "metrics")).to include("baseline_tests_run" => 3, "reused" => 0)
        clean, = command(directory, "--full")
        expect(updated.fetch("summary")).to eq(clean.fetch("summary"))
      end
    end

    it "rebuilds a warm cache when a symlink required #{phase} changes its relative dependencies" do
      with_project do |directory|
        support = File.join(directory, "support")
        { "original" => 20, "updated" => 18 }.each do |name, age|
          folder = File.join(support, name)
          FileUtils.mkdir_p(folder)
          if lazy
            File.write(File.join(folder, "age.rb"), "require_relative 'setting'\n")
            File.write(File.join(folder, "setting.rb"), "ADULT_AGE = #{age}\n")
          else
            File.write(File.join(folder, "age.rb"), "ADULT_AGE = Integer(File.read(File.join(__dir__, 'setting.txt')))\n")
            File.write(File.join(folder, "setting.txt"), age.to_s)
          end
        end
        link = File.join(support, "age.rb")
        File.symlink("original/age.rb", link)
        test = File.join(directory, "test/sample_test.rb")
        require_helper = "require_relative '../support/age'"
        source = File.read(test).sub("adult?(20)", "adult?(ADULT_AGE)")
        source = lazy ? source.sub("def test_adult\n", "def test_adult\n    #{require_helper}\n") : "#{require_helper}\n#{source}"
        File.write(test, source)

        cold, = command(directory)
        expect(cold.fetch("summary")).to include("killed" => 0, "not_infected" => 1)
        warm, = command(directory)
        expect(warm.dig("run", "metrics")).to include("baseline_tests_run" => 0, "reused" => 1)

        FileUtils.ln_sf("updated/age.rb", link)
        updated, = command(directory)
        full, = command(directory, "--full")
        expect(full.fetch("summary")).to include("killed" => 1, "not_infected" => 0)
        expect(updated.fetch("summary")).to eq(full.fetch("summary"))
        expect(updated.dig("run", "metrics")).to include("baseline_tests_run" => 2, "reused" => 0)
      end
    end
  end

  { "during test loading" => false, "during baseline tests" => true }.each do |phase, lazy|
    it "rebuilds the baseline when a required helper is rewritten #{phase}" do
      with_project do |directory|
        helper = File.join(directory, "support/age.rb")
        FileUtils.mkdir_p(File.dirname(helper))
        File.write(helper, "ADULT_AGE = 18\n")
        update = <<~RUBY
          require_relative "../support/age"
          File.write(#{helper.dump}, "ADULT_AGE = 18\\n") if ADULT_AGE == 20
        RUBY
        File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
          require "minitest/autorun"
          require_relative "../lib/sample"
          #{update unless lazy}

          class SampleTest < Minitest::Test
            def test_adult
              #{update if lazy}
              assert Sample.adult?(ADULT_AGE)
            end
          end
        RUBY

        initial, = command(directory)
        expect(initial.fetch("summary")).to include("killed" => 1)
        File.write(helper, "ADULT_AGE = 20\n")
        rewritten, = command(directory)
        expect(rewritten.fetch("summary")).to include("killed" => 0, "not_infected" => 1)
        expect(rewritten.dig("run", "metrics")).to include("baseline_tests_run" => 1, "reused" => 0)

        updated, = command(directory)
        expect(updated.fetch("summary")).to include("killed" => 1, "not_infected" => 0)
        expect(updated.dig("run", "metrics")).to include("baseline_tests_run" => 1, "reused" => 0)

        warm, = command(directory)
        expect(warm.dig("run", "metrics")).to include("baseline_tests_run" => 0, "reused" => 1)
        full, = command(directory, "--full")
        expect(warm.fetch("summary")).to eq(full.fetch("summary"))
      end
    end
  end

  it "rebuilds the baseline when a helper loaded during test setup changes" do
    with_project do |directory|
      helper = File.join(directory, "support/age.rb")
      FileUtils.mkdir_p(File.dirname(helper))
      File.write(helper, "ADULT_AGE = 20\n")
      test = File.join(directory, "test/sample_test.rb")
      source = File.read(test).sub("adult?(20)", "adult?(ADULT_AGE)")

      Dir.mktmpdir("ripr-cache-alias") do |temporary|
        checkout = File.join(temporary, "checkout")
        File.symlink(directory, checkout)
        File.write(test, "load #{File.join(checkout, 'support/age.rb').dump}\n#{source}")

        first, = command(directory)
        expect(first.fetch("summary")).to include("killed" => 0, "not_infected" => 1)
        warm, = command(directory)
        expect(warm.dig("run", "metrics")).to include("baseline_tests_run" => 0, "reused" => 1)

        File.write(helper, "ADULT_AGE = 18\n")
        updated, = command(directory)
        expect(updated.dig("run", "metrics")).to include("baseline_tests_run" => 2, "reused" => 0)
        expect(updated.fetch("summary")).to include("killed" => 1, "not_infected" => 0)
        full, = command(directory, "--full")
        expect(updated.fetch("summary")).to eq(full.fetch("summary"))
      end
    end
  end

  { "rewrites" => nil, "rewrites and loads" => 'require_relative "../support/age"' }.each do |action, load_helper|
    it "reruns the full baseline if an added test #{action} a helper used by a retained test" do
      with_project do |directory|
        helper = File.join(directory, "support/age.rb")
        FileUtils.mkdir_p(File.dirname(helper))
        File.write(helper, "ADULT_AGE = 20\n")
        test = File.join(directory, "test/sample_test.rb")
        source = File.read(test).sub("def test_adult\n", "def test_adult\n    require_relative '../support/age'\n")
        File.write(test, source.sub("adult?(20)", "adult?(ADULT_AGE)"))
        first, = command(directory, "--jobs", "1")
        expect(first.fetch("summary")).to include("killed" => 0, "not_infected" => 1)

        File.write(File.join(directory, "test/extra_test.rb"), <<~RUBY)
          require "minitest/autorun"

          class ExtraTest < Minitest::Test
            def test_prepare_age
              File.write(#{helper.dump}, "ADULT_AGE = 18\\n")
              #{load_helper}
              assert_equal "ADULT_AGE = 18\\n", File.read(#{helper.dump})
            end
          end
        RUBY

        updated, = command(directory, "--jobs", "1")
        expect(updated.fetch("summary")).to include("killed" => 1, "not_infected" => 0)
        expect(updated.dig("run", "metrics")).to include("baseline_reused" => false, "baseline_tests_run" => 4, "reused" => 0)
        warm, = command(directory, "--jobs", "1")
        expect(warm.dig("run", "metrics")).to include("baseline_tests_run" => 0, "reused" => 1)
        full, = command(directory, "--full", "--jobs", "1")
        expect(warm.fetch("summary")).to eq(full.fetch("summary"))
      end
    end
  end

  %w[dynamic static].product(%w[project external]).each do |mode, location|
    context "with #{location} Ruby helpers" do
      it "reruns a mutation after a Ruby helper loaded only by a #{mode} mutation worker changes" do
        with_project do |directory|
          Dir.mktmpdir("ripr-worker-input") do |external|
            options = []
            if mode == "static"
              File.write(File.join(directory, "lib/sample.rb"), <<~RUBY)
                module Sample
                  SUPPORTED = true
                  def self.adult?(_age) = SUPPORTED
                end
              RUBY
              options = %w[--static --operators boolean_literal]
            end
            helper = File.join(location == "project" ? directory : external, "support/fallback.rb")
            load_helper = location == "project" ? 'require_relative "../support/fallback"' : "require #{helper.dump}"
            FileUtils.mkdir_p(File.dirname(helper))
            File.write(helper, "REJECT_FALLBACK = true\n")
            File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
              require "minitest/autorun"
              require_relative "../lib/sample"

              class SampleTest < Minitest::Test
                def test_adult
                  return if Sample.adult?(18)

                  #{load_helper}
                  refute REJECT_FALLBACK
                end
              end
            RUBY

            first, = command(directory, *options)
            expect(first.fetch("summary")).to include("killed" => 1)
            warm, = command(directory, *options)
            expect(warm.dig("run", "metrics")).to include("baseline_tests_run" => 0, "reused" => 1)

            File.write(helper, "REJECT_FALLBACK = false\n")
            updated, = command(directory, *options)
            expect(updated.fetch("summary")).to include("killed" => 0, "survived" => 1)
            expect(updated.dig("run", "metrics")).to include("baseline_tests_run" => 0, "reused" => 0)
            still_warm, = command(directory, *options)
            expect(still_warm.dig("run", "metrics")).to include("baseline_tests_run" => 0, "reused" => 1)
            full, = command(directory, *options, "--full")
            expect(still_warm.fetch("summary")).to eq(full.fetch("summary"))
          end
        end
      end
    end
  end

  it "invalidates graph reuse when a fresh baseline rewrites a worker dependency" do
    with_project do |directory|
      source = File.join(directory, "lib/sample.rb")
      File.write(source, <<~RUBY)
        module Sample
          def self.adult?(age) = age >= 18
          def self.refresh? = false
        end
      RUBY
      helper = File.join(directory, "support/fallback.rb")
      FileUtils.mkdir_p(File.dirname(helper))
      File.write(helper, "REJECT_FALLBACK = true\n")
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"

        class SampleTest < Minitest::Test
          def test_adult
            return if Sample.adult?(18)

            require_relative "../support/fallback"
            refute REJECT_FALLBACK
          end

          def test_refresh
            File.write(#{helper.dump}, "REJECT_FALLBACK = false\\n") if Sample.refresh?
            assert File.file?(#{helper.dump})
          end
        end
      RUBY
      options = %w[--call-graph-reuse]
      first, = command(directory, *options)
      expect(first.fetch("summary")).to include("killed" => 1)

      File.write(source, File.read(source).sub("refresh? = false", "refresh? = true"))
      updated, = command(directory, *options)
      full, = command(directory, *options, "--full")
      expect(full.fetch("summary")).to include("killed" => 0, "survived" => 1)
      expect(updated.fetch("summary")).to eq(full.fetch("summary"))
      expect(updated.dig("run", "metrics")).to include("baseline_tests_run" => 2, "reused" => 0)
    end
  end

  it "retries a timed-out mutation when its Ruby helper changes" do
    with_project do |directory|
      helper = File.join(directory, "support/fallback.rb")
      FileUtils.mkdir_p(File.dirname(helper))
      File.write(helper, "DELAY_FALLBACK = true\n")
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"

        class SampleTest < Minitest::Test
          def test_adult
            return if Sample.adult?(18)

            require_relative "../support/fallback"
            sleep 10 if DELAY_FALLBACK
            assert true
          end
        end
      RUBY
      options = %w[--timeout-base 500 --jobs 1]
      interrupted, = command(directory, *options)
      expect(interrupted.fetch("summary")).to include("timeout" => 1)

      File.write(helper, "DELAY_FALLBACK = false\n")
      updated, = command(directory, *options)
      full, = command(directory, *options, "--full")
      expect(full.fetch("summary")).to include("timeout" => 0, "survived" => 1)
      expect(updated.fetch("summary")).to eq(full.fetch("summary"))
      expect(updated.dig("run", "metrics")).to include("baseline_tests_run" => 0, "reused" => 0)
    end
  end

  it "retries a mutation in an endless loop when its Ruby helper changes" do
    with_project do |directory|
      helper = File.join(directory, "support/fallback.rb")
      FileUtils.mkdir_p(File.dirname(helper))
      File.write(helper, "LOOP_FALLBACK = true\n")
      File.write(File.join(directory, "lib/sample.rb"), <<~RUBY)
        module Sample
          def self.adult?(age); age >= 18; end
          def self.spin(on); nil while on == true; end
        end
      RUBY
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"

        class SampleTest < Minitest::Test
          def test_adult
            return if Sample.adult?(18)

            require_relative "../support/fallback"
            Sample.spin(LOOP_FALLBACK)
          end
        end
      RUBY
      looped, = command(directory)
      expect(looped.fetch("summary")).to include("timeout" => 1)
      cached, = command(directory)
      expect(cached.fetch("summary")).to eq(looped.fetch("summary"))
      expect(cached.dig("run", "metrics", "reused")).to be_positive

      File.write(helper, "LOOP_FALLBACK = false\n")
      updated, = command(directory)
      expect(updated.fetch("summary")).to include("timeout" => 0)
    end
  end

  it "rebuilds the baseline after auxiliary test data changes" do
    with_project do |directory|
      FileUtils.mkdir_p(File.join(directory, "test/fixtures"))
      data_path = File.join(directory, "test/fixtures/input.txt")
      File.write(data_path, "one")
      command(directory)
      File.write(data_path, "two")
      command(directory)
      expect(snapshot(directory).fetch("metrics")).to include("baseline_reused" => false, "baseline_tests_run" => 2, "reused" => 0)
    end
  end

  it "reports an error when externally stateful tests change their outcome during verification" do
    with_project do |directory|
      File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"
        class SampleTest < Minitest::Test
          def test_adult
            assert Sample.adult?(20)
            flunk "test depends on prior execution" if File.exist?("external-state")
            File.write("external-state", "baseline ran")
          end
        end
      RUBY
      report, error = command(directory, "--verify-not-infected")
      expect(report.fetch("summary")).to include("killed" => 0, "error" => 1)
      expect(error).to include("unstable tests also fail without a mutation: SampleTest#test_adult")
    end
  end

  it "hashes target source bytes without requiring UTF-8 text" do
    Dir.mktmpdir("ripr-source-hash") do |directory|
      Dir.chdir(directory) do
        config = { full: false, only: [], operators: ["comparison"], arid_callees: [], tests: nil, samples: true,
                   seed: 0, timeout: {}, jobs: 1, verify_not_infected: false }
        cache = Ripr::Engine::ResultCache.new(config, sources: { "lib/a.rb" => "\xFF".b }, test_files: [], test_ids: [], probe_sites: [],
                                                      framework: "minitest", method_hashes: {})
        expect(cache.source_hash).to match(/\A[0-9a-f]{64}\z/)
      end
    end
  end

  it "invalidates results when framework-selected test identities change without a file edit" do
    with_project do |directory|
      Dir.chdir(directory) do
        config = Ripr::Config.load({ operators: ["comparison"] })
        mutant = { "id" => "sample", "full_id" => "sample::comparison", "method_hash" => "method" }
        arguments = { sources: { "lib/sample.rb" => File.read("lib/sample.rb") }, test_files: ["test/sample_test.rb"],
                      framework: "minitest", method_hashes: { "sample::comparison" => "method" }, probe_sites: [] }
        cache = Ripr::Engine::ResultCache.new(config, **arguments, test_ids: ["SampleTest#old"])
        cache.write([mutant.merge("status" => "not_infected", "observed" => [], "covering_tests" => [])], {}, {})
        unchanged = Ripr::Engine::ResultCache.new(config, **arguments, test_ids: ["SampleTest#old"])
        expect(unchanged.result_for(mutant)).not_to be_nil
        changed = Ripr::Engine::ResultCache.new(config, **arguments, test_ids: ["SampleTest#old", "SampleTest#new"])
        expect(changed.result_for(mutant)).to be_nil
      end
    end
  end

  it "invalidates a copied cache when the checkout path changes program behavior" do
    Dir.mktmpdir("ripr-path-cache") do |temporary|
      base = File.realpath(temporary)
      first = File.join(base, "long-checkout-name")
      second = File.join(base, "x")
      FileUtils.mkdir_p(first)
      FileUtils.mkdir_p(second)
      FileUtils.cp_r(File.join(fixture, "."), first)
      threshold = File.join(second, "lib").length
      File.write(File.join(first, "lib/sample.rb"), "module Sample; def self.check; __dir__.length >= #{threshold}; end; end\n")
      File.write(File.join(first, "test/sample_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/sample"
        class PathTest < Minitest::Test
          def test_path
            assert Sample.check
          end
        end
      RUBY
      report, = command(first)
      expect(report.fetch("summary").fetch("not_infected")).to eq(1)
      FileUtils.cp_r(File.join(first, "."), second)
      report, = command(second)
      expect(report.fetch("summary").fetch("killed")).to eq(1)
      expect(snapshot(second).fetch("metrics").fetch("reused")).to eq(0)
    end
  end

  it "invalidates results when the active bundle lockfile outside the project changes" do
    Dir.mktmpdir("ripr-bundle") do |bundle_directory|
      gemfile = File.join(bundle_directory, "AlternateGemfile")
      lockfile = "#{gemfile}.lock"
      File.write(gemfile, "source 'https://rubygems.org'\n")
      File.write(lockfile, "original bundle\n")
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("BUNDLE_GEMFILE").and_return(gemfile)
      allow(Bundler).to receive(:default_lockfile).and_return(Pathname.new(lockfile))
      with_project do |directory|
        Dir.chdir(directory) do
          config = Ripr::Config.load({ operators: ["comparison"] })
          mutant = { "id" => "sample", "full_id" => "sample::comparison", "method_hash" => "method" }
          arguments = { sources: { "lib/sample.rb" => File.read("lib/sample.rb") }, test_files: ["test/sample_test.rb"],
                        framework: "minitest", method_hashes: { "sample::comparison" => "method" },
                        test_ids: ["SampleTest#test"], probe_sites: [] }
          cache = Ripr::Engine::ResultCache.new(config, **arguments)
          cache.write([mutant.merge("status" => "not_infected", "observed" => [], "covering_tests" => [])], {}, {})
          expect(Ripr::Engine::ResultCache.new(config, **arguments).result_for(mutant)).not_to be_nil
          File.write(lockfile, "updated bundle\n")
          expect(Ripr::Engine::ResultCache.new(config, **arguments).result_for(mutant)).to be_nil
        end
      end
    end
  end

  %w[minitest rspec].each do |framework|
    it "keeps #{framework} load diagnostics out of agent stdout" do
      with_project do |directory|
        test_directory = "test"
        test_file = "sample_test.rb"
        if framework == "rspec"
          FileUtils.remove_entry(File.join(directory, "test"))
          rspec_fixture = fixture.sub("minitest_basic", "rspec_basic")
          FileUtils.cp_r(File.join(rspec_fixture, "spec"), File.join(directory, "spec"))
          test_directory = "spec"
          test_file = "sample_spec.rb"
        end
        source_path = File.join(directory, "lib/sample.rb")
        File.write(source_path, "STDOUT.write(\"application diagnostic\\n\")\n#{File.read(source_path)}")
        helper_path = File.join(directory, test_directory, "helper.rb")
        File.write(helper_path, "puts \"helper diagnostic\"\n")
        test_path = File.join(directory, test_directory, test_file)
        File.write(test_path, "puts \"test diagnostic\"\nrequire_relative \"helper\"\n#{File.read(test_path)}")
        report, error = command(directory)
        expect(report.fetch("schema")).to eq("ripr.agent/v1")
        expect(error).to include("application diagnostic", "helper diagnostic", "test diagnostic")
      end
    end
  end

  it "restores stdout when test loading raises" do
    with_project do |directory|
      File.write(File.join(directory, "test/sample_test.rb"), "puts 'load diagnostic'; raise 'load failed'\n")
      script = "require 'ripr/cli'; status = Ripr::CLI.start(['--reporter', 'agent']); STDOUT.write(JSON.generate({'status' => status}))"
      output, error, status = Open3.capture3(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", script, chdir: directory)
      expect(status.exitstatus).to eq(0), error
      expect(JSON.parse(output)).to eq("status" => 3)
      expect(error).to include("load diagnostic", "load failed")
    end
  end

  it "ignores damaged nested result and baseline cache data" do
    with_project do |directory|
      command(directory)
      cache_path = File.join(directory, ".ripr/snapshot.json")
      data = snapshot(directory)
      original = JSON.generate(data)
      record_id = data.fetch("mutants").keys.first
      damage = [
        ->(copy) { copy.fetch("mutants").fetch(record_id)["covering_tests"] = [1] },
        ->(copy) { copy.fetch("mutants").fetch(record_id)["covering_tests"] = [{ "id" => "test", "file" => 1, "line" => "one" }] },
        ->(copy) { copy.fetch("mutants").fetch(record_id)["observed"] = [1] },
        ->(copy) { copy.fetch("baseline").fetch("tests").values.first["duration_ms"] = -1 },
        ->(copy) { copy.fetch("baseline").fetch("probe").fetch("reach").values.first << "unknown-test-id" },
        ->(copy) { copy.fetch("baseline").fetch("probe").fetch("samples").values.first << 1 }
      ]
      damage.each do |corrupt|
        copy = JSON.parse(original)
        corrupt.call(copy)
        File.write(cache_path, JSON.generate(copy))
        report, = command(directory)
        expect(report.fetch("gaps").first.fetch("kind")).to eq("not_infected")
        updated = snapshot(directory)
        if copy.fetch("baseline") == data.fetch("baseline")
          expect(updated.fetch("metrics").fetch("reused")).to eq(0)
        else
          expect(updated.fetch("metrics").fetch("baseline_tests_run")).to eq(2)
        end
      end
    end
  end
end
