# frozen_string_literal: true

require_relative "../core/analyzer"
require_relative "../core/instrumenter"
require_relative "../core/unused_returns"
require_relative "../core/call_graph"
require_relative "../core/classifier"
require_relative "../runtime"
require_relative "../loader"
require_relative "../git"
require_relative "../accept_ledger"
require_relative "child"
require_relative "mutant"
require_relative "baseline_cache"
require_relative "result_cache"
require_relative "scheduler"
require_relative "static_run"
require_relative "worker_memory"
require "digest"
require "pathname"
require "tempfile"

module Ripr
  module Engine
    class Runner
      attr_reader :mutants, :warnings, :baseline, :framework, :sources, :static, :metrics, :profile, :changed_source_lines

      class RetryFull < Ripr::Error; end

      # Sources of this size take longer to analyze than a process takes to start and to return its result.
      ANALYSIS_BYTES = 25_000
      private_constant :ANALYSIS_BYTES

      Selection = Data.define(:candidates, :selected, :changed_tests) do
        def observed
          changed_tests.empty? ? selected : candidates
        end
      end
      BASELINE_SLICES_PER_JOB = 2
      MAX_BASELINE_FAILURES = 10
      MAX_SPLIT_FAILURES = 3
      # The timeout only stops tests that hang. It is separate from the base timeout, which each endless mutation has to use up.
      MIN_BASELINE_TIMEOUT_MS = 600_000
      # The first pattern that matches gives the default Minitest files.
      SOURCE_LINES = /\A(?<path>.+\.rb):(?<first>\d+)(?:-(?<last>\d+)|:\d+)?\z/
      MINITEST_FILES = ["test/**/*_test.rb", "test/**/{test,spec}_*.rb", "spec/**/*_spec.rb"].freeze
      private_constant :Selection, :BASELINE_SLICES_PER_JOB, :MAX_BASELINE_FAILURES, :MAX_SPLIT_FAILURES, :MIN_BASELINE_TIMEOUT_MS,
                       :MINITEST_FILES, :SOURCE_LINES

      def initialize(config, paths = [], file_loading: nil)
        @config = config
        @paths, @line_ranges = split_lines(paths)
        @file_loading = file_loading
        @warnings = []
        @mutants = []
        @sources = {}
        @table = {}
        @codes = {}
        @static = 0
        @changed_source_lines = {}
        @metrics = { "baseline_reused" => false, "baseline_tests_run" => 0, "reused" => 0 }
        return unless @config[:profile]

        require_relative "profile"
        @profile = Profile.new
      end

      def plan(skipped: nil)
        return @mutants if @planned

        started = @profile&.now
        @plan_root = Dir.pwd
        paths = source_paths
        reject_missing_sources(paths)
        contents = @config[:operators].include?("return_nil") ? paths.to_h { |path| [path, File.binread(path)] } : {}
        unused_returns = Core::UnusedReturns.call(contents.values)
        raising_methods = Core::RaisingMethods.call(contents)
        analyze(paths, unused_returns:, raising_methods:, skipped: !skipped.nil?).each do |path, file|
          @sources[path] = file.fetch(:source)
          @codes[File.expand_path(path)] = file.fetch(:code) if file.fetch(:code)
          @table.merge!(file.fetch(:table))
          @mutants.concat(file.fetch(:mutants))
          @warnings.concat(file.fetch(:warnings))
          @static += file.fetch(:static)
          skipped&.concat(file.fetch(:skipped))
        end
        acceptances = AcceptLedger.new.read.to_h { |entry| [entry.fetch("full_id"), entry] }
        @mutants.map! do |mutant|
          entry = acceptances[mutant.full_id]
          next mutant unless entry

          if entry["method_hash"] == mutant.method_hash
            mutant.accepted ? mutant : mutant.with(accepted: entry.fetch("reason").freeze)
          else
            @warnings << "stale acceptance #{mutant.id}: method changed; review the reason again"
            mutant
          end
        end
        @mutants.freeze
        warn_missing_acceptances(acceptances)
        collect_skipped_mutants(skipped) if skipped
        @planned = true
        @profile&.phase("plan", started)
        @mutants
      end

      def call(&)
        plan unless @planned
        selection = select_mutants
        if @config[:shard]
          require_relative "shard_plan"
          index, total = ShardPlan.slice(@config[:shard])
          return run_sharding(selection, index:, total:, &)
        end

        return selection.selected.map { |mutant| mutant.to_record.merge("status" => "planned") } if @config[:dry_run]
        return [] if selection.observed.empty?

        prepare_reach_selection(selection)
        prepare_call_graph
        prepare_test_file_loading
        run_project(selection, &)
      end

      def record_shard_plan(count)
        require_relative "shard_plan"
        plan unless @planned
        run_sharding(select_mutants, index: nil, total: ShardPlan.total(count))
      end

      def run_static(full_id, test_ids, prepared: nil, record_outcomes: full_id.nil?, track_reach: false)
        if restore_static_plan(prepared, full_id)
          AcceptLedger.new.read
          active = prepared.fetch("activations")[full_id]
        else
          plan
          if full_id
            mutant = @mutants.find { |entry| entry.full_id == full_id && entry.static }
            raise ArgumentError, "static mutation changed before execution: #{full_id}" unless mutant

            active = static_activation(mutant)
          end
        end
        reached = {} if full_id && track_reach
        active = [*active, reached] if reached
        with_project(active: active, track_cache_inputs: true) do |adapter, setup|
          result, inputs = ResultCache.capture_test_load_inputs(sources: @sources) do
            capture_load_output { adapter.run(test_ids, fail_fast: full_id.nil? || !@config[:kill_matrix], record_outcomes:) }
          end
          result["reached_tests"] = reached.keys if reached
          ResultCache.merge_load_inputs!(inputs, setup)
          inputs.empty? ? result : result.merge("worker_load_inputs" => inputs)
        end
      end

      def record_reach_map
        raise ArgumentError, "--baseline-runs greater than one requires run" if @config[:baseline_runs] > 1

        if @config[:since] || @config[:dry_run] || !@config[:only].empty? || !@line_ranges.empty?
          raise ArgumentError, "reach-map requires a complete baseline without --since, --only, --dry-run, or line numbers"
        end

        require_relative "reach_map"
        git = Git.new
        base = git.clean_head
        plan
        reach_map = ReachMap.new(@sources, @config)
        result, tests, database_inputs = with_project(observer: reach_map) do |adapter|
          prepare_rails_workers(1, observer: reach_map)
          database_inputs = reach_map.database_inputs(@rails)
          tests = adapter.tests
          result = run_baseline do
            baseline = reach_map.capture(loading: false) { run_baseline_tests(adapter, nil) }
            baseline.merge(reach_map.recorded_inputs, "observations" => reach_map.observations, "obstacle" => reach_map.obstacle)
          end
          [result, tests, database_inputs]
        end
        if result.dig("observations", "opaque_load")
          @warnings << "this map cannot select tests, because ripr cannot track an operation outside the tests" \
                       "#{": #{result['obstacle']}" if result['obstacle']}"
        end
        reach_map.write(result, tests, @test_files, @framework, base, git, database_inputs: database_inputs)
      end

      # Returns every test file when the reach map cannot prove that a smaller set is enough.
      def affected_test_files
        require_relative "reach_selection"
        raise ArgumentError, "select-tests requires --since" unless @config[:since]

        paths = source_paths
        reject_missing_sources(paths)
        # The analyzer also takes the source from Prism, which sets its encoding.
        sources = paths.to_h { |path| [path, Prism.parse(File.binread(path)).source.source] }
        framework = test_framework
        files = test_file_paths(framework)
        config = Config.new(@config.to_h.merge(reach_map: @config[:reach_map] || ReachMap::PATH))
        ReachSelection.new(config, sources, []).affected_files(files, framework)
      rescue ReachSelection::Unusable => e
        @warnings << "selecting every test file: #{e.message}"
        files
      end

      # The exit code of a process that the signal stopped, or nil.
      def interrupt_code
        128 + Signal.list.fetch(@interrupted_by) if @interrupted_by
      end

      def public_subjects
        MethodExits.public_subjects(method_targets)
      end

      private

      # Large projects are analyzed in several processes.
      def analyze(paths, **options)
        started = @profile&.now
        sizes = paths.to_h { |path| [path, File.size(path)] }
        count = (sizes.values.sum / ANALYSIS_BYTES).clamp(1, @config[:jobs])
        groups = Array.new(count) { [] }
        loads = Array.new(count, 0)
        paths.sort_by { |path| -sizes.fetch(path) }.each do |path|
          index = loads.index(loads.min)
          groups[index] << path
          loads[index] += sizes.fetch(path)
        end
        work = ->(group) { group.to_h { |path| [path, analyze_file(path, **options)] } }
        files = (count > 1 ? Child.map(groups, &work) : groups.map(&work)).reduce(:merge)
        record_instrumentation(files.values, started) if @profile
        paths.to_h { |path| [path, files.fetch(path)] }
      end

      def analyze_file(path, unused_returns:, raising_methods:, skipped:)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        skipped = [] if skipped
        analysis = Core::Analyzer.call(
          File.binread(path), path,
          operators: @config[:operators], arid_callees: @config[:arid_callees], static: @config[:static], skipped: skipped || nil,
          unused_returns:, raising_methods:
        )
        source = analysis.fetch(:source)
        analyzed = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        entries = track_methods? ? Core::CallGraph.new(path => source).entries(path) : {}
        instrumented = Core::Instrumenter.call(source, path, analysis.fetch(:sites), entries:)
        finished = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        table, unsupported = instrumented.fetch_values(:site_table, :invalid)
        mutants = analysis.fetch(:mutants).map do |mutant|
          reason = if mutant[:invalid] then "replacement is invalid Ruby"
                   elsif unsupported.include?(mutant.fetch(:id)) then "unsupported instrumentation"
                   end
          mutant = mutant.merge(invalid_reason: reason) if reason
          Mutant.from_analysis(mutant, invalid: reason ? true : nil)
        end
        { source:, code: (instrumented.fetch(:code) unless table.empty? && entries.empty?), table:, mutants:,
          warnings: analysis.fetch(:warnings) + instrumented.fetch(:warnings), static: analysis.fetch(:static),
          skipped: skipped || [], seconds: [finished - started, finished - analyzed] }
      end

      # Several processes add up to more than the time that passed, so the instrumentation gets its share of that time.
      def record_instrumentation(files, started)
        total, instrumentation = files.map { |file| file.fetch(:seconds) }.transpose.map(&:sum)
        return unless total&.positive?

        now = @profile.now
        @profile.phase("instrument", now - ((now - started) * instrumentation / total))
      end

      def warn_missing_acceptances(acceptances)
        known = @mutants.to_h { |mutant| [mutant.full_id, true] }
        acceptances.each do |full_id, entry|
          next if known.key?(full_id) || !@config[:operators].include?(entry["operator"])
          next if !@config[:static] && full_id.match?(/::<(?:load|singleton-body)>::/)

          file = full_id[/\A.+?\.rb(?=::)/]
          next unless file && (@sources.key?(file) || !File.file?(file))

          @warnings << "unused acceptance #{entry['id'] || full_id}: no mutation in #{file} matches it; remove it from ripr.accepted.yml"
        end
      end

      # Separates the lines from arguments such as lib/a.rb:12, lib/a.rb:12:5, and lib/a.rb:10-20.
      def split_lines(arguments)
        whole, located = arguments.partition { |path| File.exist?(path) || !path.match?(SOURCE_LINES) }
        located = located.map { |path| SOURCE_LINES.match(path) }
        ranges = located.group_by { |match| relative(match[:path]) }.except(*whole.map { |path| relative(path) })
        ranges.transform_values! do |matches|
          matches.map { |match| Range.new(*match.values_at(:first, :last).compact.map(&:to_i).minmax) }
        end
        [whole | located.map { |match| match[:path] }, ranges]
      end

      def select_lines(mutants)
        return mutants if @line_ranges.empty?

        missing = @line_ranges.flat_map { |file, ranges| ranges.map { |range| [file, range] } }
        selected = mutants.select do |mutant|
          location = mutant.location
          ranges = @line_ranges.fetch(location.file) { next true }
          matching = ranges.select { |range| range.overlap?(location.line..location.end_line) }
          missing -= matching.map { |range| [location.file, range] }
          matching.any?
        end
        return selected if missing.empty?

        message = "no mutations at #{missing.map { |file, range| "#{file}:#{range.minmax.uniq.join('-')}" }.join(', ')}"
        raise ArgumentError, message if selected.empty?

        @warnings << message
        selected
      end

      # A wrong path would otherwise pass with a score of 100.
      def reject_missing_sources(sources)
        if @paths.empty?
          raise ArgumentError, "no source files match include: #{@config[:include].join(', ')}" if sources.empty?
        else
          missing = @paths.reject { |path| File.exist?(path) || Dir.glob(path).any? }
          raise ArgumentError, "no source files match #{missing.join(', ')}" if missing.size == @paths.size

          @warnings << "no source files match #{missing.join(', ')}" unless missing.empty?
        end
      end

      def source_paths
        files = (@paths.empty? ? @config[:include] : @paths).flat_map do |path|
          if @paths.empty? || !File.exist?(path) then Dir.glob(path)
          elsif File.directory?(path) then Dir.glob("**/*.rb", base: path).map { |file| File.join(path, file) }
          else [path]
          end
        end
        files = files.uniq.sort.select { |p| File.file?(p) && p.end_with?(".rb") }
        files.map! { |path| relative(path) }
        files.uniq!
        files.reject { |path| @config[:exclude].any? { |pattern| File.fnmatch?(pattern, path, File::FNM_PATHNAME) } }
      end

      def static_plan
        {
          root: @plan_root,
          sources: @sources.transform_values { |source| Digest::SHA256.hexdigest(source) },
          codes: @codes.transform_values { |code| [code.encoding.name, [code].pack("m0")] },
          activations: @mutants.each_with_object({}) do |mutant, activations|
            activations[mutant.full_id] ||= static_activation(mutant) if mutant.static && !mutant.invalid
          end
        }
      end

      def restore_static_plan(prepared, full_id)
        return unless prepared.is_a?(Hash) && prepared["root"] == Dir.pwd
        return if full_id && !prepared.fetch("activations").key?(full_id)

        sources = prepared.fetch("sources")
        return unless source_paths == sources.keys && sources.all? { |path, digest| Digest::SHA256.file(path).hexdigest == digest }

        @codes = prepared.fetch("codes").transform_values { |encoding, bytes| bytes.unpack1("m0").force_encoding(encoding) }
        true
      rescue KeyError, TypeError, ArgumentError, SystemCallError, IOError
        false
      end

      def static_activation(mutant)
        [mutant.site, @table.fetch(mutant.site).index(mutant.id) + 1]
      end

      def collect_skipped_mutants(skipped)
        @mutants.each do |mutant|
          reason = mutant.accepted ? "accepted: #{mutant.accepted}" : mutant.invalid_reason
          next unless reason

          location = mutant.location
          skipped << [location.file, location.line, location.column, reason]
        end
      end

      def select_mutants
        started = @profile&.now
        candidates = select_lines(select_ids(@mutants))
        changes = changed_lines
        @changed_source_lines = changes || {}
        selected = changes ? select_source_mutants(candidates, changes) : candidates
        selection = Selection.new(candidates, selected, changed_test_files(changes))
        @profile&.phase("plan", started)
        selection
      end

      def track_methods?
        @config[:call_graph_reuse] && !@config[:static] && !@config[:verify_killed] && @config[:baseline_runs] == 1
      end

      def prepare_call_graph
        return unless track_methods?

        @call_graph = Core::CallGraph.new(@sources, tests: ["{test,spec}/**/*", *@config[:tests]])
      end

      def prepare_reach_selection(selection)
        return unless @config[:reach_map] && @file_loading != :full

        if @config[:baseline_runs] > 1
          @warnings << "reach-map fallback: repeated baselines require all test files"
          return
        end

        require_relative "reach_selection"
        @reach_selection = ReachSelection.new(@config, @sources, selection.observed)
      rescue ReachSelection::Unusable => e
        @warnings << "reach-map fallback: #{e.message}"
      end

      def prepare_test_file_loading
        return unless @file_loading == :prune && @reach_selection && !@config[:reach_map_files].empty?

        framework = test_framework
        files = test_file_paths(framework)
        allowed = Dir.glob(@config[:reach_map_files]).map { |path| relative(path) }
        return unless files.intersect?(allowed)

        retained = @reach_selection.load_files(files, framework, allowed:)
        return if retained == files

        @planned_test_discovery = [framework, files]
        @retained_test_files = retained
      end

      def run_sharding(selection, index:, total:, &)
        if @config[:dry_run] || @config[:reach_map] || @config[:baseline_runs] > 1
          raise ArgumentError, "sharding requires one full baseline and cannot use --dry-run, --reach-map, or repeated baselines"
        end

        probe_table = @table.slice(*selection.observed.map(&:site).uniq)
        @sharding = ShardPlan.new(@config, @sources, probe_table, index:, total:)
        unless selection.observed.empty?
          prepare_call_graph
          return run_project(selection, &)
        end

        @baseline = empty_baseline
        if @sharding.document
          data = @sharding.document.data
          unless data.key?("cache") && data.values_at("baseline", "cache") == [@baseline, nil]
            raise ArgumentError, "shard plan has an invalid empty baseline"
          end

          @sharding.select([])
          @static = 0
          @sharding.write_result(@config[:report_dir], [])
          []
        else
          write_shard_plan([], {}, {})
        end
      end

      def run_project(selection, &)
        # With IDs or lines, the baseline also observes the other mutations, so that the run can use and keep the results of a
        # complete run.
        part = !@config[:only].empty? || !(@line_ranges.empty? || @config[:since])
        observed = part && !@sharding ? @mutants : selection.observed
        probe_table = @table.slice(*observed.map(&:site).uniq)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        environment = { environment_hash: Snapshot.environment_hash, environment_digests: Snapshot.environment_digests }
        warn_enabled_yjit
        if @config[:boot] || @config[:rails]
          require_relative "boot_context"
          @boot_context = BootContext.new(boot: @config[:boot], rails: @config[:rails], source_paths: @sources.keys)
        end
        observer = @sharding || @reach_selection
        probe = Probe.new(probe_table, samples: @config[:samples])
        with_project(probe:, observer:, track_cache_inputs: !@sharding) do |adapter, inputs|
          boot_ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000
          load_reached = R.probe.snapshot.fetch("load_reached")
          R.probe = nil
          worker_config = if @rails && (@sharding || @config[:baseline_runs] > 1)
                            Config.new(@config.to_h.merge(jobs: 1))
                          else
                            @config.with_worker_limit { WorkerMemory.limit }
                          end
          workers = worker_config[:jobs]
          if @reach_selection && @rails
            _, compiled = @reach_selection.capture_ruby_inputs { prepare_rails_workers(workers, observer:) }
            ResultCache.merge_load_inputs!(inputs, compiled)
          else
            prepare_rails_workers(workers, observer:)
          end
          verify_reach_setup_inputs!(inputs)
          boot_digest = @boot_context&.fingerprint(sqlite_snapshots: @rails&.cache_snapshot_paths, test_paths: @test_files)
          if !@sharding && (obstacle = @boot_context&.obstacle)
            @warnings << "results of this run cannot be reused: #{obstacle}"
          end
          @profile&.phase("boot", started)
          baseline_started = @profile&.now
          build_cache = lambda do
            ResultCache.new(
              @config,
              paths: @paths,
              sources: @sources,
              test_files: @test_files,
              framework: @framework,
              method_hashes: @mutants.to_h { |mutant| [mutant.full_id, mutant.method_hash] },
              test_ids: adapter.tests.map { |test| test.fetch("id") },
              probe_sites: probe_table.keys,
              graph: @call_graph,
              load_dependencies: @load_dependencies,
              shared_baseline: !@sharding.nil?,
              **environment,
              boot_digest:,
              setup_inputs: inputs
            )
          end
          deferred_cache = build_cache if @reach_selection && @rails && !boot_digest
          @cache = deferred_cache ? nil : build_cache.call
          adapter.prepare_workers
          Process.warmup
          if @sharding
            @shard_boot = @sharding.boot_identity(@framework, @test_files, discovered_tests(adapter), @rails, load_reached)
            @sharding.validate_boot!(@shard_boot) if @sharding.document
          end
          prepare_baseline(adapter, probe_table, load_reached, jobs: worker_config[:jobs], deferred_cache:)
          @profile&.phase("baseline", baseline_started)
          warn_changed_inputs
          execute_selection(selection, adapter, worker_config, boot_ms, &)
        end
      rescue StandardError, ScriptError => e
        raise unless @narrowed_test_files && !@metrics["baseline_reach_map"]

        raise RetryFull, e.message
      end

      def warn_changed_inputs
        changed = @cache&.changed_inputs.to_a
        return if changed.empty? || !@config[:only].empty?

        @warnings << "no earlier results were reused, because these inputs changed: " \
                     "#{changed.first(5).join(', ')}#{" and #{changed.size - 5} more" if changed.size > 5}" \
                     "#{'; list variables that do not affect the tests in ignore_env' if changed.any? { |name| name.start_with?('$') }}"
      end

      def execute_selection(selection, adapter, worker_config, boot_ms, &)
        started = @profile&.now
        selected = selection.selected
        selected |= select_test_mutants(selection.candidates, selection.changed_tests) unless selection.changed_tests.empty?
        static_run = StaticRun.new(worker_config, @paths, boot_ms: boot_ms, &method(:static_plan))
        scheduler = Scheduler.new(worker_config, @baseline, @table, @cache, targets: method(:method_targets), warnings: @warnings,
                                                                            metrics: @metrics, rails: @rails,
                                                                            static_run: static_run, profile: @profile, sources: @sources,
                                                                            priority_test_ids: diff_test_priorities)
        if @sharding
          return write_shard_plan(selected, scheduler.shard_costs(selected), @shard_boot) unless @sharding.document

          selected = @sharding.select(selected)
          @static = 0
        end
        selected = check_types(selected) if @config[:typecheck]
        results = scheduler.call(selected, adapter, &)
        @interrupted_by = scheduler.interrupted_by
        warn_child_processes(results)
        @profile&.phase("mutation", started)
        if @sharding
          @sharding.write_result(@config[:report_dir], results, worker_load_inputs: scheduler.worker_load_inputs)
        elsif !@metrics["baseline_reach_map"]
          baseline = mark_unstable(@baseline, scheduler.unstable_tests)
          @cache.write(results, baseline, @metrics, test_load_inputs: @test_load_inputs, worker_load_inputs: scheduler.worker_load_inputs)
          lost = @cache.lost_inputs(@test_load_inputs, scheduler.worker_load_inputs)
          unless lost.empty?
            @warnings << "results of this run cannot be reused: tests changed or deleted Ruby files that they loaded: " \
                         "#{lost.first(3).map { |path| relative(path) }.join(', ')}#{', ...' if lost.size > 3}"
          end
        end
        results
      end

      # A process that a test starts has its own copy of the code and of the observations.
      def warn_child_processes(results)
        return unless results.any? { |mutant| mutant["status"] == "not_reached" }

        tests = @baseline.fetch("tests").select { |_id, test| test["children"] }.keys
        return if tests.empty?

        @warnings << "#{tests.size} tests start other processes, where ripr cannot observe your code: #{tests.first(3).join(', ')}" \
                     "#{', ...' if tests.size > 3}; mutations that only these processes run are reported as not reached"
      end

      def diff_test_priorities
        return {}.freeze if @changed_source_lines.empty?

        # shortcut: match declaration starts, use declaration ranges if body-only edits need priority.
        @baseline.fetch("tests").each_with_object({}) do |(id, test), priorities|
          priorities[id] = true if @changed_source_lines[test.fetch("file")]&.include?(test.fetch("line"))
        end.freeze
      end

      def empty_baseline
        { "success" => true, "failures" => [], "tests" => {},
          "probe" => Probe.empty_snapshot }
      end

      def write_shard_plan(selected, costs, boot)
        run = { "since" => @config[:since], "scope" => @config[:scope], "framework" => @framework, "metrics" => @metrics }
        report = { "run" => run, "public_subjects" => public_subjects,
                   "changed_source_lines" => @changed_source_lines, "static" => @static }
        shards = ShardPlan.assign(costs, @sharding.total)
        @sharding.write(boot:, baseline: @baseline, shards:, selected:, report:, cache: cache_metadata)
      end

      def cache_metadata
        return unless @cache

        { "scope" => @cache.scope, "env_hash" => @cache.env_hash, "source_hash" => @cache.source_hash, "test_hashes" => @cache.test_hashes,
          "reuse_hash" => @cache.reuse_hash, "graph_context" => @cache.graph_context }
      end

      def method_targets
        @method_targets ||= MethodExits.targets(@mutants)
      end

      def with_project(probe: nil, active: nil, observer: nil, track_cache_inputs: false)
        previous_ripr = ENV.fetch("RIPR", nil)
        ENV["RIPR"] = "1"
        load = -> { observer ? observer.capture { load_project(probe, active) } : load_project(probe, active) }
        adapter, inputs = track_cache_inputs ? ResultCache.capture_test_load_inputs(sources: @sources) { load.call } : [load.call, {}]
        yield adapter, inputs
      ensure
        @loader&.uninstall
        @rails&.close
        R.reset
        previous_ripr.nil? ? ENV.delete("RIPR") : ENV["RIPR"] = previous_ripr
      end

      # Each worker compiles the code again and ends before that pays off, unless the tests are heavy.
      def warn_enabled_yjit
        return unless defined?(RubyVM::YJIT) && RubyVM::YJIT.enabled?

        @warnings << "YJIT is enabled, which makes runs with short tests two to three times slower; " \
                     "remove --yjit from RUBYOPT or unset RUBY_YJIT_ENABLE"
      end

      def load_project(probe, active)
        if @config[:rails]
          require_relative "../integration/rails"
          @rails = Integration::Rails.new(boot: @config[:boot])
          capture_load_output { observe_boot { @rails.prepare } }
        end
        reject_preloaded_sources
        @loader = Loader.new(@codes).install
        R.configure(@table, samples: @config[:samples])
        R.probe = probe
        R.activate(*active) if active
        if @rails
          capture_load_output { observe_boot { @rails.boot } }
          observe_boot { add_load_path }
        else
          observe_boot { add_load_path }
          if (boot = @config[:boot])
            raise ArgumentError, "boot file does not exist: #{boot}" unless File.file?(boot)

            capture_load_output { observe_boot { require File.expand_path(boot) } }
          end
        end
        observe_boot { load_tests }
      end

      def observe_boot(&)
        @boot_context ? @boot_context.observe(&) : yield
      end

      def reject_preloaded_sources
        loaded = $LOADED_FEATURES.filter_map do |feature|
          [File.realpath(feature), feature]
        rescue Errno::ENOENT, Errno::ENOTDIR
          nil
        end.to_h
        preloaded = @codes.filter_map { |path, code| path if loaded.key?(File.realpath(path)) && !Loader.instrumented?(path, code) }
        return if preloaded.empty?

        unless bundled_project?
          raise ArgumentError,
                "target #{relative(preloaded.first)} was loaded before ripr; start ripr without pre-requiring target source"
        end

        features = preloaded.to_h { |path| [loaded.fetch(File.realpath(path)), true] }
        $LOADED_FEATURES.reject! { |feature| features.key?(feature) }
        @warnings << "loaded #{preloaded.size} source files again with instrumentation, because the gemspec loads them before ripr starts"
      end

      # Bundler evaluates the gemspec of a gem that it loads from its directory.
      def bundled_project?
        root = File.realpath(Dir.pwd)
        Gem.loaded_specs.each_value.any? { |spec| File.directory?(spec.full_gem_path) && File.realpath(spec.full_gem_path) == root }
      end

      def changed_lines
        return unless @config[:since] && !@config[:full]

        Git.new.changed_lines(@config[:since], include_all_paths: @config[:include_tests_diff])
      rescue Error => e
        raise ArgumentError, e.message
      end

      def select_ids(mutants)
        return mutants if @config[:only].empty?

        missing = @config[:only] - mutants.flat_map { |mutant| [mutant.id, mutant.full_id] }
        raise ArgumentError, "unknown mutant ids: #{missing.join(', ')}" unless missing.empty?

        mutants.select { |mutant| @config[:only].include?(mutant.id) || @config[:only].include?(mutant.full_id) }
      end

      def select_source_mutants(mutants, changed)
        mutants.select do |mutant|
          location = mutant.location
          range = if @config[:scope] == "method"
                    mutant.method_start..mutant.method_end
                  else
                    location.line..location.end_line
                  end
          changed.fetch(location.file, []).any? { |line| range.cover?(line) }
        end
      end

      def changed_test_files(changes)
        return [] unless changes && @config[:include_tests_diff]

        patterns = Array(@config[:tests]).map { |pattern| relative(pattern) }
        changes.keys.select do |file|
          %w[.rspec .rspec-local].include?(file) || file.start_with?("test/", "spec/") ||
            patterns.any? { |pattern| File.fnmatch?(pattern, file, File::FNM_PATHNAME) }
        end
      end

      def select_test_mutants(mutants, changed_files)
        return mutants if @sharding

        definitions = @baseline.fetch("tests")
        files = definitions.values.map { |test| test.fetch("file") }
        return mutants unless (changed_files - files).empty?

        tests = tests_defined_in(definitions, changed_files)
        probe = @baseline.fetch("probe")
        previous = @cache.previous["baseline"]
        previous_tests = tests_defined_in(previous["tests"], changed_files) if previous.is_a?(Hash) && previous["tests"].is_a?(Hash)
        previous_probe = previous["probe"] if previous.is_a?(Hash)
        previous_reach = previous_probe["reach"] if previous_probe.is_a?(Hash)
        mutants.select do |mutant|
          site = mutant.site
          old_ids = previous_reach[site] if previous_reach.is_a?(Hash)
          probe.fetch("load_reached").include?(site) || probe.fetch("reach").fetch(site, []).intersect?(tests) ||
            (previous_tests && old_ids.is_a?(Array) && old_ids.intersect?(previous_tests))
        end
      end

      def tests_defined_in(definitions, files)
        definitions.filter_map { |id, test| id if test.is_a?(Hash) && files.include?(test["file"]) }
      end

      def check_types(mutants)
        return mutants if mutants.all? { |mutant| mutant.accepted || mutant.invalid }

        require_relative "type_checker"
        TypeChecker.open(@config[:typecheck]) do |checker|
          mutants.map do |mutant|
            next mutant if mutant.accepted || mutant.invalid

            path = mutant.location.file
            code = Core::Instrumenter.mutate(@sources.fetch(path), mutant.to_h)
            diagnostic = checker.check(path, code)
            next mutant unless diagnostic

            @warnings << "typecheck excluded #{mutant.id}: #{diagnostic}"
            mutant.with(invalid: true, invalid_reason: diagnostic.freeze)
          end
        end
      end

      # A Rakefile can add directories such as test/core to the load path, which ripr does not read.
      def helper_outside_load_path(error)
        return if error.path.nil? || File.absolute_path?(error.path)

        Dir.glob("{test,spec}/**/#{error.path.delete_suffix('.rb')}.rb").min_by(&:length)
      end

      def add_load_path
        %w[lib test spec].reverse_each { |directory| $LOAD_PATH.unshift(File.expand_path(directory)) }
      end

      def load_tests
        @framework = test_framework
        @test_files = test_file_paths(@framework)
        if @planned_test_discovery && @planned_test_discovery != [@framework, @test_files]
          raise RetryFull, "test file discovery changed during boot"
        end
        raise ArgumentError, "no test files found; name them with --tests GLOB" if @test_files.empty?

        begin
          require_relative "../integration/#{@framework}"
        rescue LoadError => e
          raise unless e.path.nil? || e.path.start_with?("minitest", "rspec")

          raise ArgumentError, "#{e.message}. ripr runs Minitest and RSpec tests; add one of these gems to the bundle or set --framework"
        end
        @narrowed_test_files = !@retained_test_files.nil?
        files = @retained_test_files || @test_files
        adapter = if @framework == "rspec"
                    Integration::RSpec.new(files, seed: @config[:seed], seed_random: !@sharding.nil? || @config[:baseline_runs] > 1)
                  else
                    Integration::Minitest.new(files, seed: @config[:seed])
                  end
        capture_load_output do
          adapter.load
          @load_dependencies = R.entered.keys if @call_graph
        rescue LoadError => e
          raise unless (helper = helper_outside_load_path(e))

          raise LoadError, "#{e.message}. Found #{helper}; add its directory to the load path with RUBYLIB=#{File.dirname(helper)}"
        rescue NoMethodError => e
          # A Rakefile can load the helper with "ruby -r", which ripr does not read.
          helper = Dir.glob("{test,spec}/{test,spec}_helper.rb").first if e.name == :describe
          raise unless helper

          raise NoMethodError, "#{e.message}. If #{helper} defines it, load that file first with --boot #{helper}"
        end
        if adapter.tests.empty?
          raise BaselineFailure, "baseline failed: #{adapter.load_error}" if adapter.load_error

          others = files.length - 1
          raise BaselineFailure, "no tests were discovered in #{files.first}#{" and #{others} more files" if others.positive?}; " \
                                 "name the test files with --tests GLOB"
        end

        adapter
      end

      def test_framework
        framework = @config[:framework]
        return framework unless framework == "auto"

        rspec = Dir.glob("spec/**/*_spec.rb").any? && Gem::Specification.find_all_by_name("rspec-core").any?
        rspec ? "rspec" : "minitest"
      end

      def test_file_paths(framework)
        files = if @config[:tests]
                  Array(@config[:tests]).flat_map { |pattern| Dir.glob(pattern) }
                elsif framework == "rspec"
                  Dir.glob("spec/**/*_spec.rb")
                else
                  MINITEST_FILES.lazy.map { |pattern| Dir.glob(pattern).grep_v(%r{/test_helper\.rb\z}) }.find(&:any?) || []
                end
        files.map { |file| relative(file) }.uniq.sort
      end

      # rubocop:disable-next Style/GlobalStdStream -- Capture descriptor 1, including direct STDOUT writes.
      def capture_load_output
        Tempfile.create("ripr-load") do |output|
          STDOUT.flush
          descriptor = STDOUT.dup
          stream = $stdout
          begin
            STDOUT.reopen(output)
            $stdout = STDOUT
            yield
          ensure
            STDOUT.flush
            STDOUT.reopen(descriptor)
            $stdout = stream
            descriptor.close
            output.rewind
            IO.copy_stream(output, STDERR)
          end
        end
      end

      def prepare_baseline(adapter, probe_table, load_reached, jobs:, deferred_cache: nil)
        if deferred_cache
          selected = reach_baseline(adapter, probe_table, load_reached)
          return use_reach_baseline(selected, load_reached) if selected

          @cache = deferred_cache.call
        end

        tests = discovered_tests(adapter)
        context = { env_hash: @cache.baseline_env_hash, source_hash: @cache.source_hash, test_hashes: @cache.test_hashes, tests: tests }
        unstable = known_unstable_tests
        cache = BaselineCache.new(@cache.previous["baseline"], **context, full: @config[:full] || @config[:reach_map])
        if @sharding&.document
          use_shard_baseline(adapter, cache, tests, probe_table)
          return
        elsif @config[:baseline_runs] > 1
          require_relative "baseline_stability"
          stability = BaselineStability.new(@config[:baseline_runs], @warnings)
          fresh = stability.call { |ids| probe_baseline(adapter, probe_table, ids, allow_failure: true, record_outcomes: true) }
          @metrics["baseline_tests_run"] = stability.attempted_tests
        else
          fresh = reach_baseline(adapter, probe_table, load_reached) unless deferred_cache
          fresh ||= passing_baseline(adapter, probe_table, cache.test_ids, jobs) unless cache.test_ids == []
          @metrics["baseline_tests_run"] = fresh ? fresh.fetch("tests").length : 0
          if fresh && cache.reused_count.positive? && @cache.test_load_inputs_changed?(fresh.fetch("test_load_inputs"))
            @cache.discard_previous
            cache = BaselineCache.new(nil, **context, full: true)
            fresh = passing_baseline(adapter, probe_table, nil, jobs)
            @metrics["baseline_tests_run"] += fresh.fetch("tests").length
          end
        end
        @cache.discard_stale_worker_results if fresh
        fresh = normalize_baseline_paths(fresh) if fresh
        @baseline = mark_unstable(cache.combine(fresh, load_reached: load_reached), unstable)
        @metrics["baseline_reused"] = cache.reused_count.positive?
        @profile&.baseline_tests_reused = cache.reused_count
        unless @sharding
          previous_inputs = cache.reused_count.positive? ? @cache.previous.fetch("test_load_inputs") : {}
          @test_load_inputs = previous_inputs.merge(fresh&.fetch("test_load_inputs", {}) || {})
          return
        end

        @baseline["outcomes"] = fresh.fetch("outcomes")
        @shard_boot["test_load_inputs"] = fresh.fetch("test_load_inputs")
        @sharding.validate_test_load_inputs!(@shard_boot.fetch("test_load_inputs"))
        validate_shard_baseline(cache, tests, probe_table)
        @shard_boot["opaque_replay"] = replay_opaque_tests(adapter, probe_table, fresh.fetch("opaque_tests"))
      end

      def discovered_tests(adapter)
        adapter.tests.map { |test| test.merge("file" => relative(test.fetch("file"))) }
      end

      def use_reach_baseline(baseline, load_reached)
        probe = baseline.fetch("probe")
        @baseline = normalize_baseline_paths(baseline).merge(
          "probe" => probe.merge("load_reached" => probe.fetch("load_reached") | load_reached)
        )
        @metrics["baseline_tests_run"] = baseline.fetch("tests").length
        @metrics["baseline_reused"] = false
        @profile&.baseline_tests_reused = 0
      end

      def normalize_baseline_paths(baseline)
        tests = baseline.fetch("tests").transform_values { |test| test.merge("file" => relative(test.fetch("file"))) }
        baseline.merge("tests" => tests)
      end

      # Files and processes that ripr cannot track can differ between jobs, so each job runs these tests without mutations.
      # The plan records the same run, because a test can reach other code when fewer tests run before it.
      def replay_opaque_tests(adapter, probe_table, ids)
        return { "tests" => ids } if ids.empty?

        require_relative "baseline_stability"
        result = probe_baseline(adapter, probe_table, ids, record_outcomes: true)
        reach = result.fetch("probe").fetch("reach").transform_values(&:sort)
        { "tests" => ids, "outcomes" => result.fetch("outcomes"), "reach" => reach }
      end

      def use_shard_baseline(adapter, cache, tests, probe_table)
        data = @sharding.document.data
        raise ArgumentError, "shard plan does not match the cache inputs" unless data["cache"] == cache_metadata

        @sharding.validate_test_load_inputs!(data.fetch("identity")["test_load_inputs"])
        @baseline = data.fetch("baseline")
        validate_shard_baseline(cache, tests, probe_table)
        opaque_tests = data.fetch("identity").dig("opaque_replay", "tests")
        unless opaque_tests.is_a?(Array) && (opaque_tests - @baseline.fetch("outcomes").keys).empty?
          raise ArgumentError, "shard plan has invalid tests or probe observations"
        end

        @sharding.validate_opaque_replay!(replay_opaque_tests(adapter, probe_table, opaque_tests))
        @metrics["baseline_reused"] = true
        @profile&.baseline_tests_reused = @baseline.fetch("tests").length
      end

      def validate_shard_baseline(cache, tests, probe_table)
        unless cache.valid?(@baseline) && @baseline["test_hashes"] == @cache.test_hashes
          raise ArgumentError, "shard plan has an invalid baseline or test hashes"
        end

        registered = tests.to_h { |test| [test.fetch("id"), test.values_at("file", "line")] }
        actual = @baseline.fetch("tests")
        outcomes = @baseline["outcomes"]
        unless outcomes.is_a?(Hash) && outcomes.keys.sort == registered.keys.sort &&
               outcomes.values.all? { |status| %w[passed pending].include?(status) } &&
               (registered.keys - actual.keys).all? { |id| outcomes[id] == "pending" } &&
               actual.keys.any? { |id| outcomes[id] == "passed" }
          raise ArgumentError, "shard plan requires complete test outcomes and at least one passing test"
        end

        probe = @baseline.fetch("probe")
        variant_sites = probe_table.flat_map { |site, variants| variants.map { |variant| [variant, site] } }.to_h
        reach = probe.fetch("reach")
        infected = probe.fetch("infect").all? do |variant, ids|
          variant_sites.key?(variant) && (ids - reach.fetch(variant_sites.fetch(variant), [])).empty?
        end
        load_reached = probe.fetch("load_reached")
        unless actual.all? { |id, test| test.values_at("file", "line") == registered[id] } &&
               (reach.keys - probe_table.keys).empty? && infected &&
               (probe.fetch("samples").keys - probe_table.keys).empty? &&
               (load_reached - @table.keys).empty? && (@shard_boot.fetch("load_reached") - load_reached).empty?
          raise ArgumentError, "shard plan has invalid tests or probe observations"
        end
      end

      def reach_baseline(adapter, probe_table, load_reached)
        return unless @reach_selection

        ids = @reach_selection.test_ids(adapter.tests, framework: @framework, paths: @test_files, rails: @rails,
                                                       load_reached: load_reached & probe_table.keys)
        result = probe_baseline(adapter, probe_table, ids, allow_failure: true, reach_selection: @reach_selection)
        unless result["success"] && result.fetch("tests").keys == ids && !result.dig("probe", "load_reached").intersect?(probe_table.keys)
          raise ReachSelection::Unusable, "the selected baseline failed or had incomplete observations"
        end
        unless result.fetch("reach_inputs_match")
          raise ReachSelection::Unusable, "required input files changed during the selected baseline"
        end

        @metrics["baseline_reach_map"] = true
        result
      rescue ReachSelection::Unusable => e
        raise RetryFull, e.message if @narrowed_test_files

        @warnings << "reach-map fallback: #{e.message}"
        nil
      end

      def passing_baseline(adapter, probe_table, ids, jobs)
        skipped = []
        begin
          result = split_baseline(adapter, probe_table, ids, jobs)
        rescue BaselineFailure => e
          raise if !@config[:skip_failing_tests] || @sharding || e.test_ids.empty?

          skipped += e.test_ids
          ids = (ids || adapter.run_order) - e.test_ids
          retry unless ids.empty?
          raise if skipped.length == adapter.run_order.length
        end
        @warnings << "skipped #{skipped.length} tests that fail in the baseline: #{skipped.join(', ')}" if skipped.any?
        result
      end

      # Consecutive slices merged in order give the observations of a run in one process.
      def split_baseline(adapter, probe_table, ids, jobs)
        ordered = ids || adapter.run_order
        return probe_baseline(adapter, probe_table, ids) if jobs == 1 || ordered.length == 1 || @sharding

        slices = ordered.each_slice(ordered.length.fdiv(jobs * BASELINE_SLICES_PER_JOB).ceil).to_a
        observe = lambda do |parts|
          Child.batch(parts, jobs:, timeout: ->(_) { baseline_timeout_ms }) do |slice, slot|
            observe_baseline(adapter, probe_table, slice, slot:)
          end.to_h
        end
        outcomes = observe.call(slices)
        results = outcomes.values_at(*slices)
        return merge_baselines(results.map { |result| unpack_probe(result) }) if results.all? { |result| result["success"] }

        timeout = results.find { |result| result["status"] == "timeout" }
        raise_baseline_failure(timeout) if timeout

        # An unstable test must not repeat all other tests in one process.
        repeated = outcomes.merge(observe.call(slices.reject { |slice| outcomes.fetch(slice)["success"] })).values_at(*slices)
        if repeated.all? { |result| result["success"] }
          @warnings << "baseline tests failed and passed when repeated; check for tests that share files or depend on time" \
                       "#{shown_failures(results)}"
          baseline = merge_baselines(repeated.map { |result| unpack_probe(result) })
          unstable = results.flat_map { |result| result.fetch("failures", []) }.filter_map { |failure| failure["id"] }
          return mark_unstable(baseline, unstable)
        end

        if @config[:skip_failing_tests]
          # Tests that also fail alone are skipped, so the other tests need no run in one process.
          failing = results.flat_map { |result| result.fetch("failures", []) }.filter_map { |failure| failure["id"] }
          probe_baseline(adapter, probe_table, ordered & failing) unless failing.empty?
        end

        begin
          result = probe_baseline(adapter, probe_table, ids)
        rescue BaselineFailure => e
          raise if e.test_ids.empty?

          message = "#{e.message}\nIf these tests pass without ripr, they may share files or ports. " \
                    "Remove files that the tests left behind and try --jobs 1"
          raise BaselineFailure.new(message, test_ids: e.test_ids)
        end
        @warnings << "baseline tests failed when split across workers and passed in one process; " \
                     "check for tests that depend on each other#{shown_failures(results)}"
        result
      end

      def mark_unstable(baseline, ids)
        marked = baseline.fetch("tests").slice(*ids).transform_values { |test| test.merge("unstable" => true) }
        baseline.merge("tests" => baseline.fetch("tests").merge(marked))
      end

      # A test that failed without a mutation stays doubtful until its file changes, even if it passes in the next runs.
      def known_unstable_tests
        previous = @cache.previous["baseline"]
        return [] unless previous.is_a?(Hash) && previous["tests"].is_a?(Hash) && previous["test_hashes"].is_a?(Hash)

        previous["tests"].filter_map do |id, test|
          id if test.is_a?(Hash) && test["unstable"] && previous["test_hashes"][test["file"]] == @cache.test_hashes[test["file"]]
        end
      end

      def shown_failures(results)
        failures = results.flat_map { |failed| failed.fetch("failures", []) }.select { |failure| failure["id"] }
        shown = failures.first(MAX_SPLIT_FAILURES).map do |failure|
          "\n#{failure['id']}: #{failure['message'].to_s.strip.lines.first.to_s.chomp}"
        end
        shown << "\nand #{failures.size - shown.size} more" if failures.size > shown.size
        shown.join
      end

      def merge_baselines(results)
        inputs = results.each_with_object({}) { |result, all| ResultCache.merge_load_inputs!(all, result.fetch("test_load_inputs")) }
        { "success" => true, "failures" => [], "tests" => results.map { |result| result.fetch("tests") }.reduce({}, :merge),
          "probe" => Probe.merge(*results.map { |result| result.fetch("probe") }), "test_load_inputs" => inputs }
      end

      def probe_baseline(adapter, probe_table, ids, allow_failure: false, record_outcomes: false, reach_selection: nil)
        run_baseline(allow_failure: allow_failure) do
          observe_baseline(adapter, probe_table, ids, record_outcomes:, reach_selection:)
        end
      end

      def observe_baseline(adapter, probe_table, ids, slot: 0, record_outcomes: false, reach_selection: nil)
        probe = Probe.new(probe_table, samples: @config[:samples])
        R.probe = probe
        run = -> { run_baseline_tests(adapter, ids, slot:, record_outcomes:) }
        if reach_selection
          result, compiled = reach_selection.capture_ruby_inputs(&run)
          result["reach_inputs_match"] = result["success"] && reach_selection.matching_ruby_inputs?(compiled) &&
                                         reach_selection.required_inputs_match?
        elsif @sharding
          result = run.call
        else
          result, inputs = ResultCache.capture_test_load_inputs(sources: @sources) { run.call }
          result["test_load_inputs"] = inputs
        end
        result.merge("probe" => Probe.pack(probe.snapshot))
      end

      def verify_reach_setup_inputs!(inputs)
        return unless @reach_selection && !@reach_selection.matching_ruby_inputs?(inputs)

        if @reach_selection.current_ruby_inputs_match?(inputs)
          raise RetryFull, "required input files changed" if @narrowed_test_files

          @warnings << "reach-map fallback: required input files changed"
          @reach_selection = nil
          return
        end

        message = "Ruby dependencies changed while loading tests for the reach map"
        raise RetryFull, message if @file_loading == :prune

        raise ArgumentError, message
      end

      def baseline_timeout_ms
        [MIN_BASELINE_TIMEOUT_MS, @config[:timeout].fetch("base_ms")].max + (@rails&.worker_timeout_ms || 0)
      end

      def run_baseline(allow_failure: false, &)
        result = Child.call(timeout_ms: baseline_timeout_ms, &)
        return unpack_probe(result) if result["success"] || allow_failure

        raise_baseline_failure(result)
      end

      def unpack_probe(result)
        result.key?("probe") ? result.merge("probe" => Probe.unpack(result.fetch("probe"))) : result
      end

      def raise_baseline_failure(result)
        if result["status"] == "timeout"
          raise BaselineFailure,
                "baseline failed: timeout after #{baseline_timeout_ms / 1000} seconds; allow more time with --timeout-base MS"
        end

        failures = result["failures"] || [result["error"] || result["status"]]
        messages = failures.map do |failure|
          failure.is_a?(Hash) ? failure.values_at("id", "message").compact.join(": ") : failure
        end
        hidden = messages.length - MAX_BASELINE_FAILURES
        lines = messages.first(MAX_BASELINE_FAILURES)
        lines << "and #{hidden} more" if hidden.positive?
        test_ids = failures.filter_map { |failure| failure["id"] if failure.is_a?(Hash) }
        unless test_ids.empty?
          lines << 'If a test only fails in ripr, skip it with: skip "reason" if defined?(Ripr)'
          lines << "To continue without all failing tests, use --skip-failing-tests"
        end
        raise BaselineFailure.new("baseline failed: #{lines.join("\n")}", test_ids: test_ids)
      end

      def run_baseline_tests(adapter, test_ids, slot: 0, record_outcomes: false)
        run = if record_outcomes
                -> { BaselineStability.capture { adapter.run(test_ids, record_outcomes: true) } }
              elsif @sharding
                -> { @sharding.capture_baseline { adapter.run(test_ids, record_outcomes: true) } }
              else
                -> { adapter.run(test_ids) }
              end
        @rails ? @rails.with_worker(slot, &run) : run.call
      end

      def prepare_rails_workers(count, observer:)
        return unless @rails

        if observer
          observer.capture { @rails.prepare_workers(count) }
        else
          @rails.prepare_workers(count)
        end
      end

      def relative(path)
        Pathname.new(File.expand_path(path)).relative_path_from(Pathname.new(Dir.pwd)).to_s
      end
    end
  end
end
