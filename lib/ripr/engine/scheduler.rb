# frozen_string_literal: true

require_relative "child"
require_relative "implicit_returns"
require_relative "method_exits"
require_relative "result_cache"
require_relative "../literal_products"

module Ripr
  module Engine
    class Scheduler
      Trial = Data.define(:mutant, :targets, :return_sites)
      ProductTrial = Data.define(:mutant, :products)
      MIN_EVALUATIONS = 100_000
      EVALUATIONS_FACTOR = 100
      TIMEOUT_RETRY_FACTOR = 3
      REPORT_MS = 500
      # Large enough to hide the start of a worker, small enough to keep all workers busy until the end.
      SLICE_MS = 2000
      KILLER_REPLAYS = 3
      # Errors of the system, which tests also raise when workers use the same file or port at the same time.
      SHARED_RESOURCE_ERROR = /\bErrno::E\w+| @ \w+ - |Address already in use/
      SHARED_DATABASE_ERROR = /database is locked|deadlock|lock (?:wait )?timeout|duplicate (?:key|entry)|UNIQUE constraint/i
      STOP_SIGNALS = %w[INT TERM].freeze
      MAX_ERROR_LENGTH = 300
      private_constant :Trial, :ProductTrial, :MIN_EVALUATIONS, :EVALUATIONS_FACTOR, :TIMEOUT_RETRY_FACTOR, :REPORT_MS, :SLICE_MS,
                       :KILLER_REPLAYS, :SHARED_RESOURCE_ERROR, :SHARED_DATABASE_ERROR, :STOP_SIGNALS, :MAX_ERROR_LENGTH
      attr_reader :worker_load_inputs, :unstable_tests

      def initialize(config, baseline, table, cache, targets:, warnings:, metrics:, rails: nil, static_run: nil, profile: nil,
                     sources: {}, priority_test_ids: {})
        @config = config
        @verify_killed = config[:verify_killed] || config[:baseline_runs] > 1
        @baseline = baseline
        @table = table
        @cache = cache
        @targets = targets
        @warnings = warnings
        @metrics = metrics
        @rails = rails
        @static_run = static_run
        @profile = profile
        @sources = sources
        @priority_test_ids = priority_test_ids
        @worker_load_inputs = {}
        @unstable_tests = baseline.fetch("tests").select { |_id, test| test["unstable"] }.keys
        @diagnosis_slots = Hash.new { |slots, test_ids| slots[test_ids] = slots.size % @config[:jobs] }
      end

      # The signal that stopped the run, if any.
      attr_reader :interrupted_by

      def call(selected, adapter, &)
        return run(selected, adapter, &) if @config[:shard]

        # The first Ctrl-C or SIGTERM keeps the results so far. The second one stops ripr.
        @previous_traps = STOP_SIGNALS.to_h do |signal|
          [signal, trap(signal) do
            @interrupted_by = signal
            restore_traps
          end]
        end
        begin
          run(selected, adapter, &)
        ensure
          restore_traps
        end
      end

      def shard_costs(selected)
        _, ready = classify(selected)
        costs = ready.to_h { |mutant| [mutant.fetch("full_id"), estimated_cost(mutant)] }
        selected.to_h { |mutant| [mutant.full_id, costs.fetch(mutant.full_id, 0)] }
      end

      private

      def run(selected, adapter, &progress)
        results, ready = classify(selected)
        ready, sampled_out = sample_lines(results, ready)
        @static_run&.prepare if @config[:static] && ready.count { |mutant| mutant["static"] } > 1
        ready.sort_by! { |mutant| estimated_cost(mutant) }
        timeout = method(:deadline)
        started = monotonic
        # Kills count only after verification, so it needs a part of the budget.
        @stop_at = started + @config[:time_budget].fdiv(@verify_killed ? 2 : 1) if @config[:time_budget]
        completed = run_trials(ready, adapter, progress:)
        completed = repeat_unstable_kills(completed, find_unstable_killers(completed, adapter), adapter)
        completed = confirm_timeouts(completed, adapter)
        @stop_at = started + @config[:time_budget] if @config[:time_budget]
        originals = @verify_killed ? verify_kills(completed, adapter, timeout) : {}
        completed, originals = rerun_alone(completed, originals, adapter, timeout) if @verify_killed && @config[:jobs] > 1
        completed = completed.reject { |mutant, outcome| verifiable_kill?(outcome) && !originals.key?(mutant) } if @verify_killed
        diagnoses = diagnose(completed, adapter)
        recorded = record_results(completed, originals, diagnoses)
        results.concat(recorded, pending(ready, completed), sampled_out)
        warn_undiagnosed(recorded)
        results.map { |mutant| with_lost_killer(mutant) }.sort_by { |mutant| mutant.fetch("full_id") }
      ensure
        @static_run&.close
      end

      # One worker would run all tests of a mutation that survives while the others have nothing to do. The first tests detect
      # most mutations, so only the survivors share their remaining tests among the workers.
      def run_trials(ready, adapter, progress: nil, record: @profile&.method(:record_mutation), jobs: @config[:jobs])
        slices = ready.to_h do |mutant|
          tests = test_slices(mutant)
          [mutant.fetch("full_id"), tests.each_with_index.map { |ids, index| mutant.merge("test_ids" => ids, "slice" => index) }]
        end
        elapsed = Hash.new(0)
        decided = {}
        run = lambda do |trials|
          on_result = lambda do |trial, outcome, duration|
            elapsed[trial.fetch("full_id")] += duration
            next if outcome["stopped_by_signal"]

            decided[trial.fetch("full_id")] = true if outcome["status"] || !(outcome["success"] || @config[:kill_matrix])
          end
          run_workers(trials, jobs:, timeout: method(:deadline), skip: ->(trial) { decided.key?(trial.fetch("full_id")) },
                              on_complete: progress, on_result:) { |trial, slot| execute(trial, slot, adapter) }
        end
        completed = run.call(slices.values.map(&:first))
        remaining = completed.flat_map { |trial, _outcome| slices.fetch(trial.fetch("full_id")).drop(1) }
        completed += run.call(remaining.reject { |trial| decided.key?(trial.fetch("full_id")) }) if remaining.any?
        completed = completed.group_by { |trial, _outcome| trial.fetch("full_id") }
        ready.filter_map do |mutant|
          id = mutant.fetch("full_id")
          outcomes = completed.fetch(id, []).sort_by { |trial, _outcome| trial.fetch("slice") }.map(&:last)
          next unless outcomes.size == slices.fetch(id).size || decided.key?(id)

          outcome = merge_slices(outcomes)
          record&.call(mutant, outcome, elapsed[id])
          [mutant, outcome]
        end
      end

      # Few tests detect most mutations, so a replay of each on the original code costs much less than a replay for each mutation.
      def find_unstable_killers(completed, adapter)
        return [] if @verify_killed || out_of_time?

        kills = completed.select { |mutant, outcome| verifiable_kill?(outcome) && !mutant["static"] }
        killers = kills.group_by { |_mutant, outcome| outcome["failures"]&.dig(0, "id") }.except(nil, *@unstable_tests)
        replays = killers.flat_map { |id, group| group.first(KILLER_REPLAYS).map { |mutant, _outcome| mutant.merge("test_ids" => [id]) } }
        return @unstable_tests if replays.empty?

        originals = run_workers(replays, jobs: @config[:jobs], timeout: method(:deadline),
                                         on_result: @profile&.method(:record_replay)) do |mutant, slot|
          execute(mutant, slot, adapter, original: true)
        end
        found = originals.reject { |_mutant, outcome| outcome["status"] }.flat_map { |_mutant, outcome| outcome["failures"].to_a }
        found = found.filter_map { |failure| failure["id"] }.uniq
        names = "#{found.sort.first(3).join(', ')}#{', ...' if found.size > 3}"
        unless found.empty?
          @warnings << "unstable tests also fail without a mutation: #{names}; if tests share files, ports, or a database, use --jobs 1"
        end
        @unstable_tests |= found
      end

      # A test that also failed without a mutation, or could not use a shared resource, detects one only if it fails each time.
      # The last repeat runs alone, because repeats at the same time can collide again.
      def repeat_unstable_kills(completed, unstable, adapter)
        [@config[:jobs], 1].each do |jobs|
          doubtful = doubtful_kills(completed, unstable)
          return completed if doubtful.empty? || out_of_time?

          repeated = run_trials(doubtful.keys, adapter, record: @profile&.method(:record_replay), jobs:).to_h
          completed = completed.map { |mutant, outcome| [mutant, repeated.fetch(mutant, outcome)] }
        end
        reject_broken_killers(completed, doubtful_kills(completed, unstable), adapter)
      end

      # The test that detects each of these mutations, which can also fail without the mutation.
      def doubtful_kills(completed, unstable)
        completed.each_with_object({}) do |(mutant, outcome), doubtful|
          failures = outcome["failures"].to_a
          next unless verifiable_kill?(outcome) && failures.any? && failures.all? do |failure|
            unstable.include?(failure["id"]) || shared_resource_error?(failure["message"].to_s)
          end

          doubtful[mutant] = failures.first["id"]
        end
      end

      # A test that needs another test, or that finds data which a collision left behind, fails with any code.
      def reject_broken_killers(completed, doubtful, adapter)
        replays = doubtful.uniq(&:last).filter_map { |mutant, id| mutant.merge("test_ids" => [id]) if id && !mutant["static"] }
        broken = run_workers(replays, jobs: 1, timeout: method(:deadline), on_result: @profile&.method(:record_replay)) do |mutant, slot|
          execute(mutant, slot, adapter, original: true)
        end
        broken = broken.flat_map { |_mutant, outcome| outcome["status"] ? [] : outcome["failures"].to_a.map { |failure| failure["id"] } }
        completed.map do |mutant, outcome|
          id = doubtful[mutant]
          next [mutant, outcome] unless id && broken.include?(id)

          [mutant, { "status" => "error", "error" => "#{id} also fails alone without the mutation; " \
                                                     "it may need another test or find data that a test left behind" }]
        end
      end

      # Rails workers have separate databases.
      def shared_resource_error?(message)
        SHARED_RESOURCE_ERROR.match?(message) || (!@rails && SHARED_DATABASE_ERROR.match?(message))
      end

      def test_slices(mutant)
        ids = mutant.fetch("test_ids")
        return [ids] if @config[:jobs] == 1 || @verify_killed || mutant["static"] || mutant["verification_status"]

        spent = 0
        ids.chunk do |id|
          slice = spent.div(SLICE_MS)
          spent += @baseline.fetch("tests").fetch(id).fetch("duration_ms")
          slice
        end.map(&:last)
      end

      # The result of the same tests in one worker, which stops at the first failure.
      def merge_slices(outcomes)
        return outcomes.first if outcomes.one?

        last = outcomes.index { |outcome| outcome["status"] || !(outcome["success"] || @config[:kill_matrix]) }
        outcomes = outcomes.take(last + 1) if last
        tests, dependencies = %w[tests dependency_hashes].map { |key| outcomes.map { |outcome| outcome[key] } }
        outcomes.last.merge("success" => outcomes.all? { |outcome| outcome["success"] },
                            "tests" => tests.compact.reduce({}, :merge),
                            "failures" => outcomes.flat_map { |outcome| outcome.fetch("failures", []) },
                            "dependency_hashes" => (dependencies.reduce(:merge) if dependencies.all?))
      end

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def out_of_time?
        !@interrupted_by.nil? || (!@stop_at.nil? && monotonic >= @stop_at)
      end

      def pending(ready, completed)
        finished = completed.to_h { |mutant, _outcome| [mutant.fetch("full_id"), true] }
        unfinished = ready.reject { |mutant| finished.key?(mutant.fetch("full_id")) }
        unless unfinished.empty?
          @warnings << "#{stop_reason}: #{unfinished.size} mutations were not tested and do not count toward the score"
        end
        unfinished.map { |mutant| untested(mutant) }
      end

      def warn_undiagnosed(results)
        count = results.count { |result| result["undiagnosed"] }
        return if count.zero?

        @warnings << "#{stop_reason}: #{count} surviving mutations are not_detected because no time was left to compare the method " \
                     "exits; a later run tests them again"
      end

      def stop_reason
        @interrupted_by ? "interrupted" : "time budget reached"
      end

      def with_lost_killer(mutant)
        killer = @cache&.lost_killer(mutant) if Core::Classifier::SURVIVORS.include?(mutant["status"])
        killer ? mutant.merge("previously_killed_by" => killer) : mutant.except("previously_killed_by")
      end

      def untested(mutant)
        mutant.except("test_ids", "verification_status").merge("status" => "pending")
      end

      # Counts cached mutations too, so that a warm cache does not change which mutations run.
      def sample_lines(results, ready)
        limit = @config[:mutants_per_line]
        return [ready, []] unless limit && @config[:only].empty?

        cached = results.select { |mutant| mutant["reused"] && !%w[not_reached not_infected].include?(mutant["status"]) }
        lines = (ready + cached).group_by { |mutant| mutant.fetch("location").values_at("file", "line") }
        kept = lines.each_value.flat_map do |mutants|
          mutants.min_by(limit) { |mutant| [Core::Operators::FULL_NAMES.index(mutant.fetch("operator")), mutant.fetch("id")] }
        end
        kept = kept.to_h { |mutant| [mutant.fetch("full_id"), true] }
        chosen, rest = ready.partition { |mutant| kept.key?(mutant.fetch("full_id")) || @config.critical?(mutant) }
        @warnings << "mutants per line: #{rest.size} mutations were not tested and do not count toward the score" unless rest.empty?
        [chosen, rest.map { |mutant| untested(mutant) }]
      end

      def classify(selected)
        probe = @baseline.fetch("probe")
        tests = @baseline.fetch("tests")
        # Mutants share these. A copy for each mutant and test takes gigabytes in a large suite, which slows every fork.
        coverage = Hash.new { |entries, id| entries[id] = tests[id]&.slice("file", "line", "duration_ms")&.merge("id" => id).freeze }
        covering = Hash.new { |lists, ids| lists[ids] = ids.filter_map { |id| coverage[id] }.freeze }.compare_by_identity
        test_order = Hash.new { |order, id| order[id] = [tests.fetch(id).fetch("duration_ms"), id] }
        sorted = Hash.new { |lists, ids| lists[ids] = ids.sort_by { |id| test_order[id] }.freeze }
        load_only = probe.fetch("load_only", []).to_h { |site| [site, true] }
        ready = []
        results = selected.filter_map do |mutant|
          reach = probe.fetch("reach").fetch(mutant.site, [])
          infect = probe.fetch("infect").fetch(mutant.id, [])
          unknown_reach = probe.fetch("load_reached").include?(mutant.site)
          status = if mutant.accepted then "accepted"
                   elsif mutant.invalid then "invalid"
                   elsif reach.empty? && !unknown_reach then "not_reached"
                   elsif mutant.mode == "value" && infect.empty? && !unknown_reach
                     "not_infected"
                   end
          data = mutant.to_record.merge("load_reached" => unknown_reach,
                                        "observed" => probe.fetch("samples").fetch(mutant.site, []),
                                        "covering_tests" => covering[reach])
          verify = %w[not_reached not_infected].include?(status) &&
                   (!@config[:only].empty? || (@config[:verify_not_infected] && status == "not_infected"))
          cached = @cache&.result_for(data, probe: probe) unless verify || %w[accepted invalid].include?(status)
          if cached && !@unstable_tests.include?(cached["killed_by"])
            @metrics["reused"] += 1
            with_constant_condition(cached)
          elsif status && !verify
            @profile&.skip_mutation(status)
            data.merge("status" => status)
          else
            ids = if unknown_reach && (mutant.static || !load_only.key?(mutant.site))
                    @baseline.fetch("tests").keys
                  else
                    (mutant.mode == "value" ? infect : reach)
                  end
            ids = reach if ids.empty?
            ids = @baseline.fetch("tests").keys if ids.empty?
            killer = @cache&.previous_killer(data, ids, tests)
            ids = sorted[ids]
            if killer
              ids = [killer, *(ids - [killer])] unless killer == ids.first
            elsif !@priority_test_ids.empty? && !mutant.static && !unknown_reach && !verify
              prioritized, remaining = ids.partition { |id| @priority_test_ids.key?(id) }
              ids = prioritized + remaining
            end
            ready << data.merge("test_ids" => ids, "verification_status" => verify ? status : nil)
            nil
          end
        end
        [results, ready]
      end

      def estimated_cost(mutant)
        mutant.fetch("test_ids").sum { |id| @baseline.fetch("tests").fetch(id).fetch("duration_ms") }
      end

      def deadline(mutant)
        boot_ms = mutant["static"] ? 2 * @static_run.boot_ms : 0
        @config[:timeout].fetch("base_ms") + (@config[:timeout].fetch("factor") * estimated_cost(mutant)) +
          boot_ms + (@rails&.worker_timeout_ms || 0)
      end

      # Load on the machine can push a correct run past its deadline, which would count as a detected mutation
      # or, on original code, as a failed verification.
      def confirm_timeouts(completed, adapter, original: false)
        lift_memory_limit(completed, adapter)
        expired = completed.filter_map do |mutant, outcome|
          mutant if outcome["status"] == "timeout" && !outcome["runaway"] && (@memory_unlimited || !outcome["oversized"])
        end
        return completed if expired.empty?

        repeated = run_workers(expired, jobs: @config[:jobs], timeout: ->(mutant) { TIMEOUT_RETRY_FACTOR * deadline(mutant) },
                                        on_result: @profile&.method(:record_replay)) do |mutant, slot|
          execute(mutant, slot, adapter, original:, repeated: true)
        end.to_h
        confirmed = completed.reject { |mutant, _outcome| expired.include?(mutant) && !repeated.key?(mutant) }
        confirmed.map { |mutant, outcome| [mutant, repeated.fetch(mutant, outcome)] }
      end

      # Memory says nothing about a mutation if its tests also exceed the limit on the original code.
      def lift_memory_limit(completed, adapter)
        oversized = completed.filter_map { |mutant, outcome| mutant if outcome["oversized"] }
        return if oversized.empty? || @memory_unlimited

        originals = run_workers(oversized, jobs: @config[:jobs], timeout: method(:deadline)) do |mutant, slot|
          execute(mutant, slot, adapter, original: true)
        end
        @memory_unlimited = originals.size < oversized.size || originals.any? { |_mutant, outcome| outcome["status"] }
      end

      def worker_budget
        @worker_budget ||= WorkerMemory.budget(@config[:jobs]) unless @memory_unlimited
      end

      # A test that evaluates far more expressions than any baseline test is taken for an endless loop. Its own baseline count
      # is not enough, because the first test to run pays for work that the project does once, such as loading a table.
      # A repeated test already passed its deadline, so twice that work on top of its own count shows that load is not the cause.
      def evaluation_limit(test, repeated)
        counts = @baseline.fetch("probe").fetch("evaluations")
        most = @most_evaluations ||= counts.values.max.to_i
        limit = EVALUATIONS_FACTOR * most
        limit = [limit, (EVALUATIONS_FACTOR * counts.fetch(test, 0)) + (2 * most)].min if repeated
        [MIN_EVALUATIONS, limit].max
      end

      # Counts the evaluations of each test and stops the worker in an endless loop. One heavy test makes the limit useless for
      # the others, so a test that also passes its own deadline stops early, and confirm_timeouts repeats the mutation.
      def evaluation_guard(repeated, dependencies)
        test = started = spent = nil
        limits = lambda do |id|
          test = id
          started = monotonic
          spent = evaluation_limit(id, true)
        end
        exceeded = lambda do
          runaway = spent >= evaluation_limit(test, repeated)
          if runaway || (monotonic - started) * 1000 >= test_deadline(test)
            outcome = { "status" => "timeout", "dependency_hashes" => dependencies.call }
            Child.finish_early(runaway ? outcome.merge("runaway" => true) : outcome)
          end
          spent += MIN_EVALUATIONS
          MIN_EVALUATIONS
        end
        [limits, exceeded]
      end

      def test_deadline(test)
        @config[:timeout].fetch("base_ms") +
          (@config[:timeout].fetch("factor") * @baseline.fetch("tests").fetch(test).fetch("duration_ms"))
      end

      def record_results(completed, originals, diagnoses)
        completed.map do |mutant, outcome|
          status = outcome["status"] || (outcome["success"] ? "not_detected" : "killed")
          failure = outcome["failures"]&.first
          error = outcome["error"]
          verification = mutant["verification_status"]
          verification_error = verification_error(mutant, outcome, originals[mutant])
          unrelated = verification == "not_reached" && status == "killed" && outcome["reached_tests"]&.empty?
          if verification_error
            status = "error"
            failure = nil
            error = verification_error
          end
          error = "#{error[0, MAX_ERROR_LENGTH]}..." if error && error.length > MAX_ERROR_LENGTH
          if verification_error
            @warnings << error
          elsif unrelated
            status = verification
            test = failure.is_a?(Hash) ? failure["id"] : failure
            @warnings << "could not verify #{mutant.fetch('id')}: #{test || 'a test'} failed without reaching the mutation"
            failure = nil
          elsif verification && status == "not_detected"
            status = verification
          elsif verification && status == "killed"
            @warnings << "verification discrepancy #{mutant.fetch('id')}: expected #{verification}, got killed"
          end
          result = mutant.except("test_ids", "verification_status").merge("status" => status,
                                                                          "killed_by" => failure.is_a?(Hash) ? failure["id"] : failure,
                                                                          "error" => error)
          killers = outcome.fetch("failures", []).map { |entry| entry["id"] if entry.is_a?(Hash) } if @config[:kill_matrix]
          result["killers"] = killers if status == "killed" && killers&.all?
          result["reported"] = true if status == "timeout" && outcome["reported"]
          result["verified"] = true if verification && !unrelated && (status == verification || status == "killed")
          diagnosis = diagnoses.fetch(mutant.fetch("full_id"), {})
          # A diagnosis also depends on the methods that only the original code runs.
          dependencies = [outcome["dependency_hashes"], *diagnosis["replayed"]]
          result["dependency_hashes"] = dependencies.reduce(:merge) if dependencies.all?
          result = with_constant_condition(result.merge(diagnosis.except("replayed")))
          result["undiagnosed"] = true if result["status"] == "not_detected" && !mutant["static"] && !mutant["load_reached"] && out_of_time?
          result
        end
      end

      # Tests that do not reach the mutation can also reach the condition, so a reused result needs the current value.
      def with_constant_condition(result)
        value = skipped_statement_condition(result) if %w[not_propagated not_detected].include?(result["status"])
        value = constant_condition(result.fetch("site")) if value.nil? && result["status"] == "not_propagated"
        value.nil? ? result.except("constant_condition") : result.merge("constant_condition" => value)
      end

      # The value of the condition that skipped a statement such as "return if done?" in all tests, or nil.
      def skipped_statement_condition(result)
        return unless result["operator"] == "statement_removal"

        value = constant_conditions["#{result.fetch('site').rpartition('::').first}.predicate::condition_negation"]&.first
        return if value.nil?

        node = Prism.parse(result.fetch("original")).value.statements.body.first
        # Without an else, the only children are the condition and the statements.
        value if node.is_a?(value ? Prism::UnlessNode : Prism::IfNode) && node.compact_child_nodes.size == 2
      end

      def constant_conditions
        @constant_conditions ||= @baseline.fetch("probe").fetch("conditions", {}).select { |_site, values| values.size == 1 }
      end

      # The only value that the condition around this site had in the baseline, or nil.
      def constant_condition(site)
        path = site.rpartition("::").first
        until path.empty?
          values = constant_conditions["#{path}::condition_negation"]
          return values.first if values

          path = path.rpartition(".").first
        end
      end

      def verification_error(mutant, outcome, original)
        status = outcome["status"] || (outcome["success"] ? "not_detected" : "killed")
        kill_verification_error(mutant, original, outcome["failures"]&.first) || replay_verification_error(mutant, outcome, status)
      end

      def replay_verification_error(mutant, outcome, status)
        verification = mutant["verification_status"]
        reached = outcome["reached_tests"]
        return unless reached

        if status == "killed"
          return if !reached.empty? || verification == "not_reached"

          failure = outcome["failures"]&.first
          test = failure.is_a?(Hash) ? failure["id"] : failure
          reason = failure["message"] if failure.is_a?(Hash)
          detail = "#{test || 'tests'} failed before the mutation ran"
          detail += " (#{reason})" if reason && !reason.empty?
        elsif status == "not_detected"
          case verification
          when "not_reached"
            unless reached.empty?
              test = reached.compact.first
              detail = test ? "#{test} reached the mutation" : "the mutation ran outside a test"
            end
          when "not_infected"
            tests = mutant.fetch("test_ids")
            if (test = tests.find { |id| outcome.dig("outcomes", id) != "passed" })
              detail = "#{test} did not pass during non-infection replay"
            elsif (test = (tests - reached).first)
              detail = "#{test} did not reach the mutation during non-infection replay"
            end
          end
        end

        return unless detail

        prefix = verification ? "verification discrepancy" : "could not verify kill"
        "#{prefix} #{mutant.fetch('id')}: #{detail}"
      end

      def kill_verification_error(mutant, original, failure)
        return unless original

        if original["success"]
          test_id = failure["id"] if failure.is_a?(Hash)
          return unless test_id && original.dig("outcomes", test_id) != "passed"

          detail = "#{test_id} did not pass"
        else
          detail = original.dig("failures", 0, "message") || original["error"] || original["status"]
        end
        "could not verify kill #{mutant.fetch('id')} on original code#{" (#{detail})" if detail}"
      end

      def execute(mutant, slot, adapter, original: false, repeated: false, targets: nil, return_sites: [], baseline: nil)
        tests = mutant.fetch("test_ids")
        verification = mutant["verification_status"]
        track_reach = !original && (@verify_killed || !verification.nil?)
        record_outcomes = original || verification == "not_infected"
        fail_fast = original || !@config[:kill_matrix]
        run = lambda do
          if mutant["static"]
            @static_run.call(original ? nil : mutant.fetch("full_id"), tests, record_outcomes:, track_reach:)
          else
            reached = {} if track_reach
            children = R.child_time
            # Another process has its own record of the methods that ran.
            dependencies = -> { @cache&.graph&.signature(R.entered.keys) unless R.child_time > children }
            unless original
              site = mutant.fetch("site")
              limits, exceeded = evaluation_guard(repeated, dependencies) unless targets
              R.activate(site, @table.fetch(site).index(mutant.fetch("id")) + 1, reached, limits:, &exceeded)
            end
            outcome =
              if targets
                (result, exits), returns = ImplicitReturns.observe(return_sites, tests) do
                  MethodExits.observe(targets) do |observer|
                    decided = lambda do
                      (return_sites.empty? && observer.exhausted?) || (baseline && observer.revealed?(baseline.fetch("exits")))
                    end
                    adapter.run(tests, fail_fast: true, stop: observer && decided)
                  end
                end
                result.merge("exits" => exits, "implicit_returns" => returns)
              else
                adapter.run(tests, fail_fast:, record_outcomes:)
              end
            outcome = outcome.merge("dependency_hashes" => dependencies.call) if @cache&.graph && (original || !targets)
            outcome["reached_tests"] = reached.keys if reached
            outcome
          end
        end
        @rails ? @rails.with_worker(slot, fresh_boot: mutant["static"] == true, &run) : run.call
      end

      def verifiable_kill?(outcome)
        !outcome["status"] && !outcome["success"] && !outcome["reached_tests"]&.empty?
      end

      def verify_kills(completed, adapter, timeout, jobs: @config[:jobs])
        # The mutant stopped at the test that detected it, so a failure of a later test says nothing about the kill.
        killed = completed.select { |_mutant, outcome| verifiable_kill?(outcome) }.to_h do |mutant, outcome|
          ran = outcome["tests"].to_h.keys
          [ran.empty? ? mutant : mutant.merge("test_ids" => ran), mutant]
        end
        originals = run_workers(killed.keys, jobs: jobs, timeout: timeout, on_result: @profile&.method(:record_replay)) do |mutant, slot|
          execute(mutant, slot, adapter, original: true)
        end
        confirm_timeouts(originals, adapter, original: true).to_h { |mutant, outcome| [killed.fetch(mutant), outcome] }
      end

      # Tests that share files or ports can fail only because other workers run, on mutated and on original code.
      def rerun_alone(completed, originals, adapter, timeout)
        unverified = completed.filter_map do |mutant, outcome|
          original = originals[mutant]
          mutant if original&.fetch("status", nil) != "timeout" && verification_error(mutant, outcome, original)
        end
        return [completed, originals] if unverified.empty?

        repeated = run_workers(unverified, jobs: 1, timeout: timeout, on_result: @profile&.method(:record_replay)) do |mutant, slot|
          execute(mutant, slot, adapter)
        end
        repeated = confirm_timeouts(repeated, adapter)
        replays = verify_kills(repeated, adapter, timeout, jobs: 1)
        repeated = repeated.reject { |mutant, outcome| verifiable_kill?(outcome) && !replays.key?(mutant) }.to_h
        resolved = repeated.count { |mutant, outcome| !verification_error(mutant, outcome, replays[mutant]) }
        if resolved.positive?
          @warnings << "#{resolved} mutations could be verified only while no other tests ran; if tests share files or ports, use --jobs 1"
        end
        [completed.map { |mutant, outcome| [mutant, repeated.fetch(mutant, outcome)] }, originals.except(*repeated.keys).merge(replays)]
      end

      def diagnose(completed, adapter)
        survivors = completed.filter_map do |mutant, outcome|
          if outcome["success"] && !outcome["status"] && !mutant["static"] && !mutant["load_reached"] && !mutant["verification_status"]
            ids = mutant.fetch("test_ids") | mutant.fetch("covering_tests").map { |test| test.fetch("id") }
            mutant.merge("test_ids" => ids)
          end
        end
        return {} if survivors.empty?

        @replayed = Hash.new { |replays, test_ids| replays[test_ids] = [] }
        targets = @targets.call.slice(*survivors.map { |mutant| mutant.fetch("subject") }.uniq)
        jobs = survivors.select { |mutant| targets.key?(mutant.fetch("subject")) || ImplicitReturns.site(mutant) }
        MethodExits.prepare_workers unless jobs.empty?
        originals = stable_exits(jobs, targets, adapter)
        trials = jobs.filter_map do |mutant|
          baseline = originals[mutant.fetch("test_ids")]
          next unless baseline

          subject = mutant.fetch("subject")
          site = ImplicitReturns.site(mutant)
          method_targets = baseline.fetch("exits").key?(subject) ? targets.slice(subject) : {}
          return_sites = baseline.fetch("implicit_returns").key?(site) ? [site] : []
          Trial.new(mutant, method_targets, return_sites) unless method_targets.empty? && return_sites.empty?
        end
        outcomes = observe_trials(trials, adapter, original: false, baselines: originals)
        diagnoses = outcomes.each_with_object({}) do |(trial, outcome), diagnoses|
          mutant = trial.mutant
          ids = mutant.fetch("test_ids")
          baseline = originals.fetch(ids)
          next unless outcome["success"] && same_order?(outcome.fetch("tests").keys, baseline.fetch("order"))

          subject = mutant.fetch("subject")
          diagnosis = MethodExits.compare(baseline.fetch("exits")[subject], outcome.fetch("exits")[subject], ids)
          if !diagnosis && (site = trial.return_sites.first)
            diagnosis = ImplicitReturns.compare(baseline.fetch("implicit_returns")[site], outcome.fetch("implicit_returns")[site], ids)
          end
          diagnoses[mutant.fetch("full_id")] = diagnosis if diagnosis
        end
        undecided = survivors.reject { |mutant| diagnoses.key?(mutant.fetch("full_id")) }
        diagnoses.merge!(diagnose_products(undecided, adapter))
        survivors.to_h do |mutant|
          id = mutant.fetch("full_id")
          [id, diagnoses.fetch(id, {}).merge("replayed" => @replayed[mutant.fetch("test_ids")])]
        end
      end

      # Either run can stop before the other one.
      def same_order?(first, second)
        shared = [first.length, second.length].min
        first.first(shared) == second.first(shared)
      end

      def diagnose_products(survivors, adapter)
        return {} unless @config[:samples]

        products = LiteralProducts.targets(survivors, @sources, table: @table, arid_callees: @config[:arid_callees])
        products.reject! { |_id, target| @baseline.fetch("probe").fetch("load_reached").include?(target.parent) }
        jobs = survivors.select { |mutant| products.key?(mutant.fetch("full_id")) }
        trials = jobs.group_by { |mutant| mutant.fetch("test_ids") }.values.map do |group|
          ProductTrial.new(group.first, group.map { |mutant| products.fetch(mutant.fetch("full_id")) }.uniq(&:site))
        end
        originals = stable_original_replays(trials, adapter, products: true) do |before, outcome, order|
          proofs = before.fetch("literal_products").select { |site, proof| outcome.fetch("literal_products")[site] == proof }
          { "proofs" => proofs, "order" => order }
        end
        active = jobs.filter_map do |mutant|
          target = products.fetch(mutant.fetch("full_id"))
          ProductTrial.new(mutant, [target]) if originals.dig(mutant.fetch("test_ids"), "proofs", target.site)
        end
        observe_trials(active, adapter, original: false, products: true).each_with_object({}) do |(trial, outcome), diagnoses|
          baseline = originals.fetch(trial.mutant.fetch("test_ids"))
          next unless outcome["success"] && outcome.fetch("tests").keys == baseline.fetch("order")

          site = trial.products.first.site
          proof = baseline.fetch("proofs").fetch(site)
          next unless outcome.fetch("literal_products")[site] == proof

          diagnoses[trial.mutant.fetch("full_id")] = { "status" => "not_propagated", "literal_product" => proof }
        end
      end

      def execute_product(trial, slot, adapter, original:)
        mutant = trial.mutant
        tests = mutant.fetch("test_ids")
        run = lambda do
          R.activate(mutant.fetch("site"), @table.fetch(mutant.fetch("site")).index(mutant.fetch("id")) + 1) unless original
          children = R.child_time
          result, proof = LiteralProducts.observe(trial.products, tests, active: original ? nil : mutant) do
            adapter.run(tests, fail_fast: true)
          end
          dependencies = @cache&.graph&.signature(R.entered.keys) if original && R.child_time <= children
          result.merge("literal_products" => proof, "dependency_hashes" => dependencies)
        end
        @rails ? @rails.with_worker(slot, fresh_boot: false, &run) : run.call
      end

      def stable_exits(jobs, targets, adapter)
        trials = jobs.group_by { |mutant| mutant.fetch("test_ids") }.values.map do |group|
          subjects = group.map { |mutant| mutant.fetch("subject") }
          Trial.new(group.first, targets.slice(*subjects), group.filter_map(&ImplicitReturns.method(:site)))
        end
        stable_original_replays(trials, adapter) do |before, outcome, order|
          exits = MethodExits.stable(before.fetch("exits"), outcome.fetch("exits"))
          returns = ImplicitReturns.stable(before.fetch("implicit_returns"), outcome.fetch("implicit_returns"))
          { "exits" => exits, "implicit_returns" => returns, "order" => order }
        end
      end

      def stable_original_replays(trials, adapter, products: false)
        first = observe_trials(trials, adapter, original: true, products:).to_h
        repeated = trials.select do |trial|
          outcome = first[trial]
          outcome && outcome["success"] &&
            (outcome["stopped"] || outcome.fetch("tests").keys.sort == trial.mutant.fetch("test_ids").sort)
        end
        observe_trials(repeated, adapter, original: true, products:).each_with_object({}) do |(trial, outcome), stable|
          before = first.fetch(trial)
          order = before.fetch("tests").keys
          next unless outcome["success"] && outcome.fetch("tests").keys == order

          if @cache&.graph
            dependencies = [before, outcome].map { |replay| replay["dependency_hashes"] }
            @replayed[trial.mutant.fetch("test_ids")] << (dependencies.reduce(:merge) if dependencies.all?)
          end
          stable[trial.mutant.fetch("test_ids")] = yield(before, outcome, order)
        end
      end

      def observe_trials(trials, adapter, original:, products: false, baselines: {})
        # Rails exposes the slot to tests through TEST_ENV_NUMBER. Product proofs need the baseline's slot, and method exits
        # are comparable only between trials that ran in the same slot.
        jobs = @rails && products ? 1 : @config[:jobs]
        slot_for = ->(trial) { @diagnosis_slots[trial.mutant.fetch("test_ids")] } if @rails && !products
        timeout = ->(trial) { deadline(trial.mutant) }
        on_result = ->(trial, outcome, elapsed) { @profile.record_diagnosis(trial.mutant, outcome, elapsed) } if @profile
        run_workers(trials, jobs: jobs, timeout: timeout, slot_for:, on_result:) do |trial, slot|
          if products
            execute_product(trial, slot, adapter, original: original)
          else
            execute(trial.mutant, slot, adapter, original: original, targets: trial.targets, return_sites: trial.return_sites,
                                                 baseline: baselines[trial.mutant.fetch("test_ids")])
          end
        end
      end

      def restore_traps
        @previous_traps&.each { |signal, handler| trap(signal, handler) }
      end

      def run_workers(tasks, **, &block)
        stop = method(:out_of_time?)
        work = lambda do |task, slot|
          restore_traps
          block.call(task, slot)
        end
        return finished(Child.batch(tasks, stop:, **, &work)) if @metrics["baseline_reach_map"]

        completed = Child.batch(tasks, stop:, report_ms: REPORT_MS, memory: method(:worker_budget), **) do |task, slot|
          result, inputs = ResultCache.capture_test_load_inputs(sources: @sources) do |loaded|
            # A static mutation runs in another process, and nothing is known about its files until it completes.
            unless task.is_a?(Hash) && task["static"]
              Child.on_early_finish { |outcome| with_load_inputs(outcome, loaded.call).merge("reported" => true) }
            end
            work.call(task, slot)
          end
          with_load_inputs(result, inputs)
        end
        completed.each do |pair|
          ResultCache.merge_load_inputs!(@worker_load_inputs, pair.last.fetch("worker_load_inputs", {}))
        end
        finished(completed)
      end

      # The signal that stops ripr can also reach its workers. What they were testing then has no result.
      def finished(completed)
        @interrupted_by ? completed.reject { |_task, outcome| outcome["stopped_by_signal"] } : completed
      end

      def with_load_inputs(result, inputs)
        return result if inputs.empty?

        ResultCache.merge_load_inputs!(inputs, result.fetch("worker_load_inputs", {}))
        result.merge("worker_load_inputs" => inputs)
      end
    end
  end
end
