# frozen_string_literal: true

require "optparse"
require_relative "../ripr"
require_relative "config"
require_relative "engine/runner"
require_relative "reporters"
require_relative "accept_ledger"
require_relative "snapshot"

module Ripr
  class CLI
    MAX_CHANGED_FILES = 10
    private_constant :MAX_CHANGED_FILES
    # The exit code that shells report for a program that SIGPIPE stopped.
    BROKEN_PIPE = 141

    def self.start(arguments = ARGV, stdout: $stdout, stderr: $stderr, retry_full_suite: false, &restart)
      new(arguments.dup, stdout, stderr, retry_full_suite: retry_full_suite, &restart).call
    end

    def initialize(arguments, stdout, stderr, retry_full_suite: false, &restart)
      @arguments = arguments
      @original_arguments = arguments.dup
      @original_directory = Dir.pwd
      @stdout = stdout
      @stderr = stderr
      @overrides = {}
      @restart = restart
      @file_loading = retry_full_suite ? :full : (:prune if restart)
    end

    def call
      commands = %w[run list init accept init-skill mcp reach-map select-tests shard-plan merge]
      command = commands.include?(@arguments.first) ? @arguments.shift : "run"
      @list_kind = @arguments.shift if command == "list" && %w[mutants operators].include?(@arguments.first)
      parser.parse!(@arguments)
      return 0 if @help
      raise ArgumentError, "--skipped requires ripr list mutants" if @list_skipped && (command != "list" || @list_kind == "operators")
      return mcp if command == "mcp"

      @shard_total = @arguments.shift if command == "shard-plan"

      directory = @arguments.length == 1 && File.directory?(@arguments.first) &&
                  (File.directory?(File.join(@arguments.first, "test")) || File.directory?(File.join(@arguments.first, "spec")))
      if directory
        root = @arguments.shift
        return Dir.chdir(root) { execute(command) }
      end
      execute(command)
    rescue Engine::Runner::RetryFull => e
      raise unless @restart

      @restart.call(e.message)
    rescue OptionParser::ParseError, ArgumentError, Errno::ENOENT => e
      @stderr.puts "ripr: #{e.message}"
      1
    rescue BaselineFailure => e
      @stderr.puts "ripr: #{e.message}"
      4
    rescue StandardError, ScriptError => e
      # The reader of the output, such as head, has ended.
      return BROKEN_PIPE if e.is_a?(Errno::EPIPE) && e.message.include?("<STDOUT>")

      @stderr.puts "ripr: #{e.class}: #{e.message}"
      @stderr.puts e.backtrace if ENV["RIPR_DEBUG"]
      3
    end

    private

    def parser
      OptionParser.new do |options|
        options.banner = "Usage: ripr [run|list|init|accept|init-skill|mcp|reach-map|select-tests|shard-plan TOTAL|merge] " \
                         "[options] [PATHS...]"
        options.on("--since REF") { |v| @overrides[:since] = v }
        options.on("--shard INDEX/TOTAL", "Run one slice from a shared baseline plan") { |v| @overrides[:shard] = v }
        options.on("--shard-plan PATH", "Path to the shared shard plan") { |v| @overrides[:shard_plan] = v }
        options.on("--reach-map FILE", "Select baseline tests for --since using a trusted reach map") { |v| @overrides[:reach_map] = v }
        options.on("--reach-map-files GLOB", "Allow matching independent test files to be skipped (repeatable)") do |pattern|
          (@overrides[:reach_map_files] ||= []) << pattern
        end
        options.on("--scope SCOPE") { |v| @overrides[:scope] = v }
        options.on("--framework FRAMEWORK") { |v| @overrides[:framework] = v }
        options.on("--tests GLOB") { |v| (@overrides[:tests] ||= []) << v }
        options.on("-j", "--jobs N|auto") { |v| @overrides[:jobs] = Integer(v, exception: false) || v }
        options.on("--operators LIST") { |v| @overrides[:operators] = %w[default full].include?(v) ? v : v.split(",") }
        options.on("--reporter NAME") { |v| (@overrides[:reporters] ||= []) << v }
        options.on("--report-dir DIR") { |v| @overrides[:report_dir] = v }
        options.on("--only IDS") { |v| @overrides[:only] = v.split(",") }
        options.on("--critical GLOB", "Require every mutation in matching files to be detected (repeatable)") do |pattern|
          (@overrides[:critical] ||= []) << pattern
        end
        options.on("--threshold N", Float) { |v| @overrides[:thresholds] = { "break" => v } }
        options.on("--timeout-factor F", Float) { |v| (@overrides[:timeout] ||= {})["factor"] = v }
        options.on("--timeout-base MS", Float, "Set the base timeout in milliseconds (at least 600000 for a baseline)") do |v|
          (@overrides[:timeout] ||= {})["base_ms"] = v
        end
        options.on("--mutants-per-line N", Integer, "Test at most N mutations per source line") { |v| @overrides[:mutants_per_line] = v }
        options.on("--time-budget SECONDS", Float, "Stop mutation tests after this time") { |v| @overrides[:time_budget] = v }
        options.on("--watch", "Run again after each change until Ctrl-C") { @watch = true }
        options.on("--seed N", Integer) { |v| @overrides[:seed] = v }
        options.on("--baseline-runs N", Integer, "Repeat the baseline to detect unstable tests") { |v| @overrides[:baseline_runs] = v }
        options.on("--skip-failing-tests", "Continue without tests that fail in the baseline") { @overrides[:skip_failing_tests] = true }
        options.on("--no-samples") { @overrides[:samples] = false }
        options.on("--boot FILE") { |v| @overrides[:boot] = v }
        options.on("--typecheck CHECKER") { |v| @overrides[:typecheck] = v }
        options.on("--profile", "Write profiling data to profile.json in the report directory") { @overrides[:profile] = true }
        %w[full dry-run fail-on-survived verify-not-infected verify-killed rails include-tests-diff static kill-matrix].each do |name|
          options.on("--#{name}") { @overrides[name.tr("-", "_").to_sym] = true }
        end
        options.on("--[no-]call-graph-reuse", "Reuse results after edits of methods that the tests did not run") do |v|
          @overrides[:call_graph_reuse] = v
        end
        options.on("--reason TEXT") { |v| @reason = v }
        options.on("--skipped", "List excluded mutation sites with reasons") { @list_skipped = true }
        options.on("--dir DIR") { |v| @skill_dir = v }
        options.on("--force") { @force = true }
        options.on("--version") do
          @stdout.puts VERSION
          @help = true
        end
        options.on("-h", "--help") do
          @stdout.puts options
          @help = true
        end
      end
    end

    def mcp
      unless @arguments.empty? && @overrides.empty? && !@reason && !@skill_dir && !@force
        raise ArgumentError, "mcp runs from the current project directory without arguments"
      end

      require_relative "mcp_server"
      MCPServer.new(stdin: $stdin, stdout: @stdout, stderr: @stderr).run
    end

    def execute(command)
      unless Dir.pwd.ascii_only? || Encoding.default_external != Encoding::US_ASCII
        raise ArgumentError, "the path of this directory has non-ASCII characters, but the locale allows only ASCII; " \
                             "set LC_ALL to a UTF-8 locale, such as C.UTF-8 or en_US.UTF-8"
      end

      # A program that starts ripr in another directory can leave the old value. The tests must get the value that a shell sets.
      ENV["PWD"] = Dir.pwd unless ENV["PWD"] && File.identical?(ENV["PWD"], Dir.pwd)
      config = Config.load(command == "list" ? @overrides.merge(dry_run: true) : @overrides)
      Snapshot.ignored_variables = config[:ignore_env]
      return watch(command, config) if @watch

      if command == "merge"
        raise ArgumentError, "merge does not take --shard or --dry-run" if config[:shard] || config[:dry_run]

        require_relative "engine/shard_report"
        summary = Engine::ShardReport.write(config, config[:shard_plan] || Engine::ShardPlan::PATH, @arguments, stdout: @stdout)
        return quality_exit(config, summary)
      end
      if (config[:shard] && command != "run") || (config[:shard_plan] && !config[:shard] && command != "shard-plan")
        raise ArgumentError, "use --shard with run and --shard-plan with shard-plan, --shard, or merge"
      end
      return init if command == "init"
      return init_skill if command == "init-skill"
      return accept(config) if command == "accept"
      return record_reach_map(config) if command == "reach-map"
      return record_shard_plan(config) if command == "shard-plan"
      return select_tests(config) if command == "select-tests"

      if command == "list" && @list_kind == "operators"
        @stdout.puts config[:operators]
        return 0
      end
      raise ArgumentError, "#{command} is not available yet" unless %w[run list].include?(command)

      @stderr.puts "ripr: --full ignores --since and selects every mutation" if config[:full] && config[:since]
      runner = Engine::Runner.new(config, @arguments, file_loading: @file_loading)
      return list_skipped(runner) if @list_skipped

      runner.plan
      results = warn_changed_files(config, runs_tests: !config[:dry_run]) do
        runner.call { |done, total| print_progress(done, total) }
      end
      runner.warnings.each { |message| @stderr.puts "ripr: #{message}" }
      if results.empty?
        change = " on the lines changed since #{config[:since]}" if config[:since] && !config[:full]
        @stderr.puts "ripr: no mutations to test#{change}"
      end
      report_started = runner.profile&.now
      summary = Reporters.write(results, runner, config, stdout: @stdout,
                                                         string_samples: runner.baseline&.dig("probe", "string_samples") || {})
      runner.profile&.phase("report", report_started)
      runner.profile&.write(config[:report_dir], results.length, runner.metrics, runner.baseline)
      return runner.interrupt_code if runner.interrupt_code

      if config[:dry_run]
        @stderr.puts "ripr: planned mutations: #{results.length}" if config[:reporters].include?("text")
        return 0
      end
      return 0 if config[:shard]

      quality_exit(config, summary)
    end

    # A log gets one line for each tenth of the mutations, so that a long run does not look like one that hangs.
    def print_progress(done, total)
      if @stderr.tty?
        @stderr.print "\rripr: mutation workers #{done}/#{total}#{"\n" if done == total}"
      elsif total >= 10 && done * 10 / total > (done - 1) * 10 / total
        @stderr.puts "ripr: mutation workers #{done}/#{total}"
      end
    end

    # Tests that run in parallel or stop early can leave fixtures changed, and a failing baseline can be the result.
    def warn_changed_files(config, runs_tests:)
      git = Git.new
      before = git.modified_files if runs_tests
      untracked = git.untracked_paths if runs_tests
      yield
    ensure
      warn_new_files(git, untracked, config) if untracked
      after = git.modified_files if before
      changed = after ? (before.keys | after.keys).reject { |path| before[path] == after[path] } : []
      unless changed.empty?
        @stderr.puts "ripr: #{changed.size} tracked files changed during the run: #{file_names(changed)}"
        @stderr.puts "Check them before you commit. Tests that share files can leave such changes; try --jobs 1"
      end
    end

    def warn_new_files(git, before, config)
      own = [".ripr", config[:report_dir]].map { |path| "#{File.expand_path(path)}/" }
      created = (git.untracked_paths.to_a - before).reject { |path| "#{File.expand_path(path)}/".start_with?(*own) }
      return if created.empty?

      @stderr.puts "ripr: #{created.size} new untracked files or directories remain after the run: #{file_names(created)}"
      @stderr.puts "A mutation or a test created them, and they can make later tests fail. Delete the ones that you do not need"
    end

    def file_names(paths)
      names = paths.first(MAX_CHANGED_FILES).join(", ")
      paths.size > MAX_CHANGED_FILES ? "#{names}, and #{paths.size - MAX_CHANGED_FILES} more" : names
    end

    def watch(command, config)
      raise ArgumentError, "--watch requires run without --shard or --dry-run" if command != "run" || config[:shard] || config[:dry_run]

      require_relative "watch"
      arguments = @original_arguments.reject { |argument| argument.length > 2 && "--watch".start_with?(argument) }
      Watch.new(arguments, config, directory: @original_directory, stderr: @stderr).run
    end

    def quality_exit(config, summary)
      return 2 if summary.fetch("critical_undetected", 0).positive?
      return 2 if config[:fail_on_survived] && summary.fetch("survived").positive?
      return 2 if config[:thresholds]["break"] && Core::Classifier.score(summary) < config[:thresholds].fetch("break")

      0
    end

    def record_reach_map(config)
      runner = Engine::Runner.new(config, @arguments)
      path = runner.record_reach_map
      runner.warnings.each { |message| @stderr.puts "ripr: #{message}" }
      @stdout.puts "Wrote #{path}"
      0
    end

    def select_tests(config)
      runner = Engine::Runner.new(config, @arguments)
      files = runner.affected_test_files
      runner.warnings.each { |message| @stderr.puts "ripr: #{message}" }
      @stdout.puts files
      0
    end

    def record_shard_plan(config)
      runner = Engine::Runner.new(config, @arguments)
      path = runner.record_shard_plan(@shard_total)
      runner.warnings.each { |message| @stderr.puts "ripr: #{message}" }
      @stdout.puts "Wrote #{path}"
      0
    end

    def list_skipped(runner)
      skipped = []
      runner.plan(skipped: skipped)
      skipped.uniq.sort.each do |path, line, column, reason|
        @stdout.puts "#{path}:#{line}:#{column} #{reason.gsub(/[\r\n]+/, ' ')}"
      end
      0
    end

    def init
      raise ArgumentError, ".ripr.yml already exists" if File.exist?(".ripr.yml")

      File.write(".ripr.yml", { "include" => ["lib/**/*.rb"], "exclude" => Config::DEFAULTS.fetch(:exclude),
                                "framework" => "auto", "scope" => "node", "jobs" => "auto", "operators" => "default",
                                "samples" => true }.to_yaml)
      @stdout.puts "Created .ripr.yml"
      0
    end

    def init_skill
      source = File.expand_path("../../skills/mutation-test-loop/SKILL.md", __dir__)
      target = File.join(@skill_dir || ".claude/skills", "mutation-test-loop", "SKILL.md")
      if File.exist?(target) && !@force && File.read(target) != File.read(source)
        raise ArgumentError, "#{target} has changes; use --force to overwrite"
      end

      FileUtils.mkdir_p(File.dirname(target))
      FileUtils.cp(source, target)
      @stdout.puts "Installed #{target}"
      0
    end

    def accept(config)
      unless @arguments.length == 1 && @reason && !@reason.strip.empty?
        raise ArgumentError,
              "accept requires one mutant ID and --reason TEXT"
      end

      records = Snapshot.new.read.fetch("mutants", {})
      record = records.values.find { |entry| [entry["id"], entry["full_id"]].include?(@arguments.first) }
      raise ArgumentError, "unknown mutant ID; run ripr first" unless record

      runner = Engine::Runner.new(config)
      runner.plan
      mutant = runner.mutants.find { |entry| entry.full_id == record["full_id"] }
      raise ArgumentError, "mutant source changed; rerun ripr before accepting" unless mutant && mutant.method_hash == record["method_hash"]

      AcceptLedger.new.accept(mutant.to_record, reason: @reason)
      @stdout.puts "Accepted #{mutant.id}"
      0
    end
  end
end
