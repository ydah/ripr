# frozen_string_literal: true

require "bundler"
require "digest"
require "fileutils"
require "json"
require "open3"
require "optparse"
require "rbconfig"
require "timeout"
require "tmpdir"
require_relative "../lib/ripr/core/analyzer"
require_relative "../lib/ripr/engine/child"

module SelfMutateEngine
  def self.focused_spec(path, description)
    source = File.expand_path(path, File.dirname(__dir__))
    declaration = %(it "#{description}" do)
    lines = File.foreach(source, encoding: "UTF-8").with_index(1).filter_map do |line, number|
      number if line.strip == declaration
    end
    raise ArgumentError, "Expected one example named #{description.inspect} in #{path}, found #{lines.size}" unless lines.one?

    "#{path}:#{lines.first}"
  end

  PROPAGATION_PROOF_METHODS = %w[Ripr::Engine::MethodExits.valid_proof? Ripr::Engine::MethodExits.valid_exit?].freeze
  CALL_GRAPH_REUSE_TEST = "spec/call_graph_reuse_cli_spec.rb"
  CACHE_TESTS = ["spec/cache_cli_spec.rb", "spec/kill_order_spec.rb", CALL_GRAPH_REUSE_TEST].freeze
  CLI_TESTS = ["spec/cli_spec.rb"].freeze
  PROBE_PROFILE_SPEC = focused_spec("spec/profile_spec.rb",
                                    "writes phase timings and actual mutation test counts without changing the agent report")
  RUNNER_REACH_METHODS = %w[record_reach_map reach_baseline prepare_test_file_loading
                            prepare_reach_selection verify_reach_setup_inputs!].freeze
  RUNNER_SHARD_METHODS = %w[record_shard_plan run_sharding empty_baseline write_shard_plan cache_metadata
                            use_shard_baseline validate_shard_baseline].freeze
  RESULT_CACHE_SHARD_METHODS = %w[Ripr::Engine::ResultCache.write_merged Ripr::Engine::ResultCache#matching_shard_inputs?].freeze
  PRODUCT_DIAGNOSIS_SUBJECTS = %w[Ripr::Engine::Scheduler#diagnose_products Ripr::Engine::Scheduler#execute_product
                                  Ripr::Engine::Scheduler#stable_original_replays].freeze
  PRODUCT_FALLBACK_SPEC = focused_spec("spec/literal_products_spec.rb",
                                       "preserves the existing exit trials before running a separate product fallback")
  RESULT_CACHE_EVIDENCE_SPECS = {
    "Ripr::Engine::ResultCache#valid_record?" => [
      focused_spec("spec/literal_products_spec.rb", "reruns a cached result with malformed product evidence")
    ],
    "Ripr::Engine::ResultCache#result_for" => [
      focused_spec("spec/literal_products_spec.rb", "drops product evidence when call-graph reuse downgrades the diagnosis"),
      focused_spec("spec/reach_selection_cli_spec.rb", "keeps verdicts current after an ignored Ruby helper changes \#{phase}")
    ]
  }.freeze
  RAILS_GEMFILE = "gemfiles/rails.gemfile"
  rails_baseline = "restores the same Rails test database and worker identity on repeated baselines"
  RAILS_BASELINE_SPEC = focused_spec("spec/rails_integration_spec.rb", rails_baseline)
  rails_workers = "uses both configured Rails workers for ordinary mutation trials"
  RAILS_WORKERS_SPEC = focused_spec("spec/rails_integration_spec.rb", rails_workers)
  rails_product = "diagnoses zero products using the booted Rails worker database"
  RAILS_PRODUCT_SPEC = focused_spec("spec/rails_integration_spec.rb", rails_product)
  RAILS_PRODUCT_WORKER_SUBJECTS = %w[Ripr::Engine::Scheduler#execute Ripr::Engine::Scheduler#observe_trials].freeze
  rails_reach = "selects Rails tests with a matching reach map and falls back when SQLite inputs change"
  RAILS_REACH_SPEC = focused_spec("spec/rails_integration_spec.rb", rails_reach)
  rails_gem_template = "narrows over unchanged gem templates and checks their bytes again on replay"
  RAILS_GEM_TEMPLATE_SPEC = focused_spec("spec/rails_integration_spec.rb", rails_gem_template)
  rails_upload = "omits only verified Active Storage upload checksum reads from a reduced baseline"
  RAILS_UPLOAD_SPEC = focused_spec("spec/rails_integration_spec.rb", rails_upload)
  rails_deferred_cache = "prepares the result cache only if a reach run with an opaque Rails boot falls back"
  RAILS_DEFERRED_CACHE_SPEC = focused_spec("spec/rails_integration_spec.rb", rails_deferred_cache)
  RAILS_EXAMPLES = {
    RAILS_BASELINE_SPEC => "Rails integration #{rails_baseline}",
    RAILS_WORKERS_SPEC => "Rails integration #{rails_workers}",
    RAILS_PRODUCT_SPEC => "Rails integration #{rails_product}",
    RAILS_REACH_SPEC => "Rails integration #{rails_reach}",
    RAILS_GEM_TEMPLATE_SPEC => "Rails integration #{rails_gem_template}",
    RAILS_UPLOAD_SPEC => "Rails integration #{rails_upload}",
    RAILS_DEFERRED_CACHE_SPEC => "Rails integration #{rails_deferred_cache}"
  }.freeze
  GEM_TEMPLATE_SUBJECTS = %w[
    Ripr::Engine::ReachMap#gem_template_key
    Ripr::Engine::ReachMap#gem_templates
    Ripr::Engine::ReachMap#matching_gem_templates?
  ].freeze
  RAILS_REACH_SUBJECTS = %w[
    Ripr::Engine::ReachMap#capture
    Ripr::Engine::ReachMap#matching_required_inputs?
    Ripr::Engine::ReachMap#record_template
    Ripr::Engine::ReachMap#required_inputs
    Ripr::Engine::ReachMap#start_template_trace
    Ripr::Engine::ReachSelection#required_inputs_match?
    Ripr::Engine::ReachSelection#test_ids
  ].freeze
  SHARD_EXTERNAL_OPTIONS_SPEC = focused_spec("spec/shard_cli_spec.rb",
                                             "preserves the existing merge when external RSpec options change after sharding")
  SHARD_BASELINE_SPEC = focused_spec("spec/shard_cli_spec.rb",
                                     "plans one baseline and runs disjoint slices without replacing the ordinary snapshot")
  STARTUP_SPEC = focused_spec("spec/cli_spec.rb", "prints the version from the executable")
  BOOT_STARTUP_SPEC = focused_spec("spec/cli_spec.rb",
                                   "loads a project boot file after installing mutation switches without mixing its output into reports")
  MERGE_STARTUP_SPEC = focused_spec("spec/shard_merge_cli_spec.rb",
                                    "aggregates all verdicts and rebuilds the cache before applying the project gate")
  STATIC_REPLAY_SPECS = [
    "reports replay reach absent from the \#{mode} baseline",
    "checks \#{framework} \#{mode} non-infection verification for \#{outcome} tests",
    "requires \#{mode} mutation reach before replaying an apparent kill on original code"
  ].map { |description| focused_spec("spec/kill_order_spec.rb", description) }.freeze
  VERIFY_REPLAY_SPEC = focused_spec(
    "spec/profile_spec.rb", "marks test counts unknown for interrupted mutants and counts completed tests and replays"
  )
  VERIFY_ALONE_SPEC = focused_spec("spec/cli_spec.rb", "verifies kills alone when the tests cannot run at the same time")
  SHARD_CACHE_REFRESH_SPEC = focused_spec("spec/shard_merge_cli_spec.rb",
                                          "reruns a merged baseline if an added test changes a retained Ruby dependency")
  WORKER_LOAD_CACHE_SPEC = focused_spec("spec/cache_cli_spec.rb",
                                        "reruns a mutation after a Ruby helper loaded only by a \#{mode} mutation worker changes")
  WORKER_LOAD_SHARD_SPEC = focused_spec("spec/shard_merge_cli_spec.rb",
                                        "rejects a stale fragment when a Ruby helper was only loaded by a mutation worker")
  DECLARATION_MATRIX_SPEC = focused_spec("spec/reach_selection_cli_spec.rb",
                                         "retains trailing Minitest declarations containing \#{declaration}")
  REACH_FALLBACK_SPEC = focused_spec("spec/reach_selection_cli_spec.rb",
                                     "runs the full baseline when a requested reach map is missing")
  STRING_SHARD_SPEC = focused_spec("spec/comparison_inputs_spec.rb",
                                   "preserves exact String guidance through a shared shard baseline and merge")
  STRING_OBSERVATION_SPEC = focused_spec(
    "spec/comparison_inputs_spec.rb", "uses exact String observations for the remaining comparison steps without changing numeric guidance"
  )
  independent_declarations = focused_spec("spec/reach_selection_cli_spec.rb",
                                          "loads fewer \#{framework} files when a trailing declaration is independent")
  RUNNER_BASELINE_SPECS = {
    "call" => [SHARD_BASELINE_SPEC, independent_declarations],
    "diff_test_priorities" => [
      focused_spec("spec/kill_order_spec.rb", "runs remaining covering tests after a changed test passes in diff mode")
    ],
    "execute_selection" => [
      SHARD_BASELINE_SPEC,
      focused_spec("spec/reach_selection_cli_spec.rb", "preserves \#{framework} verdicts while only executing the affected baseline test")
    ],
    "load_project" => [RAILS_BASELINE_SPEC],
    "load_tests" => [
      independent_declarations,
      focused_spec("spec/reach_selection_cli_spec.rb",
                   "restarts from the invoking directory and runs a full baseline after failed narrowing"),
      focused_spec("spec/shard_cli_spec.rb", "applies the configured RSpec random seed only to repeated and shared baselines")
    ],
    "prepare_rails_workers" => [RAILS_WORKERS_SPEC],
    "probe_baseline" => [
      focused_spec("spec/reach_selection_cli_spec.rb",
                   "reruns all tests when a Ruby dependency is restored after loading during \#{phase}"),
      focused_spec("spec/reach_selection_cli_spec.rb", "runs the full baseline when selected tests load a new Ruby dependency"),
      focused_spec("spec/reach_selection_cli_spec.rb", "runs the full baseline when selected tests first load a worktree alias")
    ],
    "run_baseline" => [
      focused_spec("spec/reach_map_cli_spec.rb", "honors a higher timeout base when recording a reach map"),
      focused_spec("spec/baseline_stability_cli_spec.rb", "uses the configured timeout base for repeated baseline workers")
    ],
    "run_baseline_tests" => [
      focused_spec("spec/baseline_stability_cli_spec.rb",
                   "quarantines changing outcomes, reports observed time and randomness, and uses a fresh retained baseline"),
      focused_spec("spec/shard_cli_spec.rb", "retains RSpec pending outcomes while requiring every runnable test in the baseline"),
      RAILS_BASELINE_SPEC
    ],
    "run_project" => ["spec/shard_cli_spec.rb", RAILS_WORKERS_SPEC, RAILS_BASELINE_SPEC, RAILS_DEFERRED_CACHE_SPEC],
    "use_reach_baseline" => [RAILS_BASELINE_SPEC, RAILS_DEFERRED_CACHE_SPEC],
    "with_project" => [
      focused_spec("spec/reach_map_cli_spec.rb", "records the full baseline with the \#{loader || 'default'} loader"),
      SHARD_BASELINE_SPEC
    ]
  }.freeze
  SUITES = {
    "baseline_cache.rb" => ["spec/baseline_cache_spec.rb", *CACHE_TESTS],
    "baseline_stability.rb" => %w[spec/baseline_stability_cli_spec.rb],
    "boot_context.rb" => %w[spec/boot_context_spec.rb spec/cache_cli_spec.rb],
    "child.rb" => %w[spec/engine_spec.rb],
    "implicit_returns.rb" => %w[spec/implicit_returns_spec.rb spec/propagation_cli_spec.rb],
    "method_exits.rb" => %w[spec/method_exits_spec.rb spec/propagation_cli_spec.rb],
    "mutant.rb" => %w[spec/mutation_plan_spec.rb spec/cli_spec.rb],
    "profile.rb" => %w[spec/profile_spec.rb],
    "reach_map.rb" => %w[spec/reach_map_cli_spec.rb spec/reach_selection_cli_spec.rb],
    "reach_selection.rb" => %w[spec/reach_selection_cli_spec.rb],
    "result_cache.rb" => ["spec/result_cache_spec.rb", *CACHE_TESTS],
    "runner.rb" => ["spec/mutation_plan_spec.rb", "spec/cli_spec.rb", "spec/cache_cli_spec.rb", CALL_GRAPH_REUSE_TEST,
                    "spec/profile_spec.rb"],
    "runtime.rb" => %w[spec/runtime_spec.rb spec/instrumenter_spec.rb],
    "scheduler.rb" => ["spec/kill_order_spec.rb", CALL_GRAPH_REUSE_TEST, "spec/cli_spec.rb", "spec/propagation_cli_spec.rb"],
    "shard_merge.rb" => %w[spec/shard_merge_spec.rb spec/shard_merge_cli_spec.rb],
    "shard_plan.rb" => %w[spec/shard_cli_spec.rb spec/shard_merge_cli_spec.rb],
    "shard_report.rb" => %w[spec/shard_merge_cli_spec.rb],
    "static_run.rb" => ["spec/static_run_spec.rb", *CLI_TESTS],
    "test_declarations.rb" => %w[spec/cache_cli_spec.rb spec/reach_selection_cli_spec.rb],
    "type_checker.rb" => %w[spec/type_checker_spec.rb],
    "worker_memory.rb" => %w[spec/worker_memory_spec.rb]
  }.freeze
  PROJECT_FILES = %w[Gemfile Gemfile.lock ripr.gemspec README.md CHANGELOG.md LICENSE.txt
                     gemfiles/rails.gemfile gemfiles/rails.gemfile.lock
                     {exe,lib,schema,skills,spec,test}/**/*].freeze
  STATUSES = %w[killed not_detected timeout error invalid].freeze

  module_function

  def run(root, jobs:, timeout_seconds:, only:, shard: nil, baseline_relative_timeout: false)
    selected = ENV.fetch("BUNDLE_GEMFILE", "")
    selected_path = File.expand_path(selected) unless selected.empty?
    gemfile = selected_path == File.expand_path(RAILS_GEMFILE, root) ? RAILS_GEMFILE : "Gemfile"
    configured_path = Bundler.settings[:path]
    bundle_root = selected_path ? File.dirname(selected_path) : root
    bundle_path = File.expand_path(configured_path, bundle_root) if configured_path
    bundle = { gemfile: gemfile, bundle_path: bundle_path }
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Dir.mktmpdir("ripr-self-mutate") do |workspace|
      project = File.join(workspace, "original")
      FileUtils.mkdir_p(project)
      copy_project(root, project)
      analyses = analyze(project)
      mutants = inventory(analyses, only)
      mutants = shard_mutants(mutants, shard) if shard
      valid, invalid = mutants.partition { |mutant| !mutant[:invalid] }
      raise ArgumentError, "No valid Engine or runtime mutants" if mutants.empty? || (!shard && valid.empty?)

      baselines = run_baselines(project, workspace, valid, jobs, timeout_seconds * 2, bundle)
      warn "Engine/runtime original tests passed in #{baselines.size} suites"
      results = run_mutants(
        project, workspace, valid, analyses, jobs, timeout_seconds, bundle, baselines:, baseline_relative_timeout:
      )
      results.concat(invalid.map { |mutant| outcome(mutant, "status" => "invalid") })
      report(analyses, baselines, results, seconds: (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(3))
    end
  end

  def merge_reports(root, paths, only:)
    analyses = analyze(root)
    expected = inventory(analyses, only).sort_by { |mutant| mutant.fetch(:full_id) }
    reports = paths.map { |path| JSON.parse(File.read(path)) }
    results = reports.flat_map { |shard| shard.fetch("mutants") }.sort_by { |result| result.fetch("full_id") }
    matches = expected.size == results.size && expected.zip(results).all? do |mutant, result|
      fields = outcome(mutant, {})
      fields["location"] = fields.fetch("location").transform_keys(&:to_s)
      status = result.fetch("status")
      fields <= result && STATUSES.include?(status) && (mutant[:invalid] || false) == (status == "invalid")
    end
    raise ArgumentError, "Engine shard reports do not match the mutation inventory" unless matches

    baselines = reports.reduce({}) do |merged, shard|
      merged.merge(shard.fetch("baselines")) do |suite, first, other|
        if first["passing_examples_hash"] != other["passing_examples_hash"]
          raise ArgumentError, "Engine shards passed different baseline examples for #{suite}"
        end

        other
      end
    end
    report(analyses, baselines, results, seconds: reports.map { |shard| shard.fetch("seconds") }.max)
  end

  def report(analyses, baselines, results, seconds:)
    counts = STATUSES.to_h { |status| [status, results.count { |result| result.fetch("status") == status }] }
    attempted = results.size - counts.fetch("invalid")
    executed = results.count { |result| result.key?("seconds") }
    score = attempted.zero? ? 0.0 : (100.0 * counts.fetch("killed") / attempted).round(1)
    { "baselines" => baselines.transform_values { |baseline| baseline.except("passing_examples") },
      "summary" => counts.merge("attempted" => attempted, "executed" => executed, "score" => score),
      "seconds" => seconds, "warnings" => analyses.values.flat_map { |analysis| analysis.fetch(:warnings) },
      "mutants" => results.sort_by { |result| result.fetch("full_id") } }
  end

  def analyze(project)
    Dir.glob("{lib/ripr/engine/**/*.rb,lib/ripr/runtime.rb}", base: project).to_h do |path|
      source = File.binread(File.join(project, path))
      [path, Ripr::Core::Analyzer.call(source, path, operators: Ripr::Core::Operators::FULL_NAMES, static: true)]
    end
  end

  def inventory(analyses, only)
    mutants = analyses.values.flat_map { |analysis| analysis.fetch(:mutants) }
    return mutants if only.empty?

    missing = only - mutants.flat_map { |mutant| mutant.values_at(:id, :full_id) }
    raise ArgumentError, "Unknown mutant IDs: #{missing.join(', ')}" unless missing.empty?

    mutants.select { |mutant| only.intersect?(mutant.values_at(:id, :full_id)) }
  end

  def shard_mutants(mutants, shard)
    match = %r{\A([1-9]\d*)/([1-9]\d*)\z}.match(shard)
    index, total = match.captures.map(&:to_i) if match
    raise ArgumentError, "--shard must be INDEX/TOTAL with 1 <= INDEX <= TOTAL" unless match && index <= total

    mutants.sort_by { |mutant| [mutant.fetch(:id), mutant.fetch(:full_id)] }.each_with_index.filter_map do |mutant, position|
      mutant if position % total == index - 1
    end
  end

  def copy_project(from, to)
    Dir.glob(PROJECT_FILES, base: from).each do |path|
      source = File.join(from, path)
      next unless File.file?(source)

      destination = File.join(to, path)
      FileUtils.mkdir_p(File.dirname(destination))
      FileUtils.cp(source, destination)
    end
  end

  def suite(mutant, gemfile: "Gemfile")
    file = File.basename(mutant.fetch(:location).fetch(:file))
    subject = mutant.fetch(:subject)
    return [RAILS_GEM_TEMPLATE_SPEC, *SUITES.fetch(file)] if gemfile == RAILS_GEMFILE && GEM_TEMPLATE_SUBJECTS.include?(subject)
    return [RAILS_UPLOAD_SPEC, RAILS_BASELINE_SPEC] if gemfile == RAILS_GEMFILE && file == "storage_upload_reads.rb"

    upload = gemfile == RAILS_GEMFILE && %w[Ripr::Engine::ReachMap#capture Ripr::Engine::ReachMap#observe_file].include?(subject)
    uploads = upload ? [RAILS_UPLOAD_SPEC, RAILS_BASELINE_SPEC] : []
    return [RAILS_REACH_SPEC, *uploads, *SUITES.fetch(file)] if gemfile == RAILS_GEMFILE && RAILS_REACH_SUBJECTS.include?(subject)
    return [*uploads, *SUITES.fetch(file)] unless uploads.empty?

    return ["spec/static_run_spec.rb", *SUITES.fetch(file), *STATIC_REPLAY_SPECS] if subject == "Ripr::Engine::Runner#run_static"
    return [*SUITES.fetch(file), *STATIC_REPLAY_SPECS] if %w[Ripr::Engine::StaticRun#call Ripr::Engine::StaticRun.run].include?(subject)

    if file == "shard_plan.rb" && (mutant[:static] || subject == "Ripr::Engine::ShardPlan.read")
      return ["spec/shard_plan_spec.rb", *SUITES.fetch(file)]
    end

    method = subject.delete_prefix("Ripr::Engine::Runner#")
    if file == "runner.rb" && method == "prepare_baseline"
      tests = ["spec/baseline_stability_cli_spec.rb", DECLARATION_MATRIX_SPEC, REACH_FALLBACK_SPEC, "spec/shard_cli_spec.rb",
               *SUITES.fetch(file)]
      return gemfile == RAILS_GEMFILE ? [RAILS_DEFERRED_CACHE_SPEC, RAILS_BASELINE_SPEC, *tests] : tests
    end
    if file == "runner.rb" && %w[plan collect_skipped_mutants].include?(method)
      return [*SUITES.fetch(file), "spec/dynamic_body_cli_spec.rb"]
    end
    return ["spec/static_run_spec.rb", *SUITES.fetch(file)] if file == "runner.rb" && method == "restore_static_plan"
    return %w[spec/result_cache_spec.rb spec/shard_merge_spec.rb] if PROPAGATION_PROOF_METHODS.include?(subject)
    return SUITES.fetch("reach_map.rb") if file == "runner.rb" && RUNNER_REACH_METHODS.include?(method)
    return SUITES.fetch("shard_plan.rb") if file == "runner.rb" && RUNNER_SHARD_METHODS.include?(method)

    if file == "runner.rb" && RUNNER_BASELINE_SPECS.key?(method)
      rails, ordinary = [*SUITES.fetch(file), *RUNNER_BASELINE_SPECS.fetch(method)].partition { |test| RAILS_EXAMPLES.key?(test) }
      return gemfile == RAILS_GEMFILE ? rails + ordinary : ordinary
    end
    return [*SUITES.fetch(file), PROBE_PROFILE_SPEC] if subject == "Ripr::Engine::Scheduler#classify"
    return [*SUITES.fetch(file), SHARD_BASELINE_SPEC] if subject == "Ripr::Engine::Scheduler#shard_costs"
    return [*SUITES.fetch(file), VERIFY_REPLAY_SPEC] if subject == "Ripr::Engine::Scheduler#verify_kills"
    return [*SUITES.fetch(file), VERIFY_ALONE_SPEC] if subject == "Ripr::Engine::Scheduler#rerun_alone"
    return SUITES.fetch("shard_report.rb") if file == "result_cache.rb" && RESULT_CACHE_SHARD_METHODS.include?(subject)
    return [*SUITES.fetch(file), SHARD_CACHE_REFRESH_SPEC] if subject == "Ripr::Engine::ResultCache#test_load_inputs_changed?"

    return [PRODUCT_FALLBACK_SPEC, *SUITES.fetch(file)] if subject == "Ripr::Engine::Scheduler#diagnose"

    return [RAILS_PRODUCT_SPEC, *SUITES.fetch(file)] if gemfile == RAILS_GEMFILE && RAILS_PRODUCT_WORKER_SUBJECTS.include?(subject)

    if PRODUCT_DIAGNOSIS_SUBJECTS.include?(subject)
      tests = [*SUITES.fetch(file), "spec/literal_products_spec.rb"]
      tests << RAILS_PRODUCT_SPEC if gemfile == RAILS_GEMFILE && subject == "Ripr::Engine::Scheduler#execute_product"
      return tests
    end

    return [*SUITES.fetch(file), WORKER_LOAD_CACHE_SPEC, WORKER_LOAD_SHARD_SPEC] if subject == "Ripr::Engine::Scheduler#run_workers"

    if file == "result_cache.rb" && (evidence_specs = RESULT_CACHE_EVIDENCE_SPECS[subject])
      return [*SUITES.fetch(file), *evidence_specs]
    end

    return [*SUITES.fetch(file), SHARD_EXTERNAL_OPTIONS_SPEC] if subject == "Ripr::Engine::ShardReport.verified_inputs"

    if file == "shard_report.rb" && mutant.fetch(:subject) == "Ripr::Engine::ShardReport.write"
      return [*SUITES.fetch(file), STRING_SHARD_SPEC]
    end

    return [*SUITES.fetch(file), STRING_OBSERVATION_SPEC] if subject == "Ripr::Probe#sample_operands"

    SUITES.fetch(file) { ["spec/engine_spec.rb", *CLI_TESTS] }
  end

  def run_baselines(project, workspace, mutants, jobs, timeout_seconds, bundle)
    suites = mutants.flat_map do |mutant|
      [suite(mutant, gemfile: bundle.fetch(:gemfile)), startup_suite(mutant)].compact
    end.uniq
    results = Ripr::Engine::Child.batch(suites, jobs: jobs, timeout: ->(_) { (timeout_seconds + 10) * 1000 }) do |tests, _|
      Dir.mktmpdir("baseline-", workspace) do |directory|
        copy_project(project, directory)
        run_specs(directory, tests, timeout_seconds: timeout_seconds, **bundle)
      end
    end
    results.to_h do |tests, result|
      unless result.fetch("status") == "not_detected"
        detail = result.values_at("error", "killed_by", "failure").compact.join("\n")
        raise "Original tests failed for #{tests.join(', ')} (#{result.fetch('status')}): #{detail}"
      end

      [tests.join(" "), result.merge("status" => "passed")]
    end
  end

  def startup_suite(mutant)
    return unless mutant[:static]

    spec = case File.basename(mutant.fetch(:location).fetch(:file))
           when "boot_context.rb" then BOOT_STARTUP_SPEC
           when "shard_merge.rb", "shard_plan.rb" then MERGE_STARTUP_SPEC
           else STARTUP_SPEC
           end
    [spec]
  end

  def run_mutants(project, workspace, mutants, analyses, jobs, timeout_seconds, bundle, baselines:,
                  baseline_relative_timeout:)
    timeout_for = lambda do |mutant|
      next timeout_seconds unless baseline_relative_timeout

      tests = suite(mutant, gemfile: bundle.fetch(:gemfile))
      seconds = baselines.fetch(tests.join(" ")).fetch("seconds")
      (seconds * 1.5).ceil.clamp(timeout_seconds, timeout_seconds * 2)
    end
    completed = 0
    progress = lambda do |_, _, _|
      completed += 1
      warn "Engine/runtime mutants: #{completed}/#{mutants.size}" if (completed % 100).zero? || completed == mutants.size
    end
    runs = Ripr::Engine::Child.batch(mutants, jobs: jobs, timeout: ->(mutant) { (timeout_for.call(mutant) + 10) * 1000 },
                                              on_result: progress) do |mutant, _|
      path = mutant.fetch(:location).fetch(:file)
      Dir.mktmpdir("#{mutant.fetch(:id)}-", workspace) do |directory|
        copy_project(project, directory)
        source = analyses.fetch(path).fetch(:source)
        File.binwrite(File.join(directory, path), Ripr::Core::Instrumenter.mutate(source, mutant))
        run_mutant_specs(directory, mutant, timeout_for.call(mutant), bundle, baselines:)
      end
    end
    runs.map { |mutant, result| outcome(mutant, result) }
  end

  def run_mutant_specs(directory, mutant, timeout_seconds, bundle, baselines:)
    tests = suite(mutant, gemfile: bundle.fetch(:gemfile))
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = run_specs(directory, tests, timeout_seconds: timeout_seconds, **bundle)
    unless result.fetch("status") == "error"
      validate_examples!(result, baselines.fetch(tests.join(" ")))
      return result
    end

    startup = startup_suite(mutant)
    remaining = timeout_seconds - (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started)
    return result unless startup && startup != tests && remaining.positive?

    checked = run_specs(directory, startup, timeout_seconds: remaining, **bundle)
    validate_examples!(checked, baselines.fetch(startup.join(" ")))
    verdict = checked.fetch("status") == "killed" ? checked : result
    verdict.merge("seconds" => (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(3))
  end

  def validate_examples!(result, baseline)
    case result.fetch("status")
    when "not_detected"
      result.delete("passing_examples")
      if result.delete("passing_examples_hash") != baseline.fetch("passing_examples_hash")
        result.merge!("status" => "error", "error" => "RSpec reported different passing examples from the original suite")
      end
    when "killed"
      return if baseline.fetch("passing_examples").include?(result.delete("failed_example"))

      name = result.delete("killed_by")
      result.delete("failure")
      result.merge!("status" => "error", "error" => "RSpec example did not pass on original code: #{name}")
    end
  end

  def example_identity(example)
    example.values_at("id", "line_number", "full_description")
  end

  def outcome(mutant, result)
    fields = mutant.slice(:id, :full_id, :location, :subject, :operator, :original, :mutated, :static)
    fields.transform_keys(&:to_s).merge(result)
  end

  def run_specs(directory, tests, timeout_seconds:, bundle_path:, gemfile: "Gemfile")
    rails_examples = RAILS_EXAMPLES.values_at(*tests).compact
    gemfile = "Gemfile" if rails_examples.empty?
    report = File.join(directory, "rspec-report.json")
    log = File.join(directory, "rspec-output.log")
    tmp = Dir.mktmpdir("ripr-engine-specs-")
    FileUtils.rm_f(report)
    environment = { "BUNDLE_GEMFILE" => File.join(directory, gemfile), "BUNDLE_LOCKFILE" => nil, "BUNDLE_PATH" => bundle_path,
                    "RUBYLIB" => nil, "RUBYOPT" => "-rbundler/setup", "SPEC_OPTS" => nil, "TMPDIR" => tmp }
    environment["RIPR_TEST_RAILS"] = gemfile == RAILS_GEMFILE ? "1" : nil
    command = [RbConfig.ruby, "-S", "rspec", "--options", File::NULL, "--require", "./spec/spec_helper",
               "--format", "json", "--out", report, "--failure-exit-code", "1", "--error-exit-code", "2", "--fail-fast", *tests]
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    pid = Process.spawn(environment, *command, chdir: directory, pgroup: true, out: log, err: %i[child out])
    result = begin
      _, status = Timeout.timeout(timeout_seconds) { Process.wait2(pid) }
      classify(status, report, log, rails_examples:)
    rescue Timeout::Error
      cleanup_error = stop_processes(pid)
      Process.wait(pid)
      { "status" => "timeout", "cleanup_error" => cleanup_error }.compact
    end
    result.merge("seconds" => (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(3))
  ensure
    FileUtils.remove_entry(tmp) if tmp
  end

  def classify(status, report, log, rails_examples:)
    return { "status" => "error", "error" => "RSpec terminated by signal #{status.termsig}" } if status.signaled?

    data = JSON.parse(File.read(report))
    if status.success? && !rails_examples.empty?
      passed = data.fetch("examples").filter_map { |entry| entry.fetch("full_description") if entry.fetch("status") == "passed" }
      missing = rails_examples - passed
      return { "status" => "error", "error" => "RSpec did not pass selected Rails examples: #{missing.join(', ')}" } unless missing.empty?
    end

    summary = data.fetch("summary")
    fields = { "examples" => summary.fetch("example_count"), "failures" => summary.fetch("failure_count") }
    if summary.fetch("errors_outside_of_examples_count").zero?
      if status.success? && fields.fetch("failures").zero?
        passing = data.fetch("examples").filter_map do |example|
          example_identity(example) if example.fetch("status") == "passed"
        end
        return fields.merge("status" => "error", "error" => "RSpec reported zero passing examples") if passing.empty?

        hash = Digest::SHA256.hexdigest(JSON.generate(passing.sort))
        return fields.merge("status" => "not_detected", "passing_examples_hash" => hash, "passing_examples" => passing)
      end

      if status.exitstatus == 1 && fields.fetch("failures").positive?
        failure = data.fetch("examples").find { |example| example.fetch("status") == "failed" }
        return fields.merge("status" => "killed", "killed_by" => failure.fetch("full_description"),
                            "failed_example" => example_identity(failure), "failure" => failure.fetch("exception").fetch("message"))
      end
    end
    messages = data.fetch("messages", [])
    detail = messages.empty? ? log_tail(log) : messages.join("\n")
    { "status" => "error", "error" => "RSpec exited #{status.exitstatus}: #{detail}" }
  rescue Errno::ENOENT, JSON::ParserError, KeyError => e
    { "status" => "error", "error" => "Incomplete RSpec report (#{e.class}): #{log_tail(log)}" }
  end

  def log_tail(log)
    text = File.binread(log)
    text.byteslice([text.bytesize - 4096, 0].max..).force_encoding(Encoding::UTF_8).scrub
  end

  def stop_processes(pid)
    descendants = [pid]
    cleanup_errors = []
    try_signal = lambda do |signal, target|
      send_signal(signal, target)
    rescue Errno::EACCES, Errno::EPERM => e
      cleanup_errors << "#{signal} PID #{target}: #{e.message}"
    end

    begin
      try_signal.call("STOP", -pid)
      2.times do
        output, status = Open3.capture2("ps", "-eo", "pid=,ppid=")
        unless status.success?
          cleanup_errors << "Cannot inspect Engine/runtime test process tree"
          break
        end

        rows = output.lines.map { |line| line.split.map(&:to_i) }
        loop do
          children = rows.filter_map { |child, parent| child if descendants.include?(parent) && !descendants.include?(child) }
          break if children.empty?

          descendants.concat(children)
        end
        descendants.each { |child| try_signal.call("STOP", child) }
      end
    rescue Errno::EACCES, Errno::EPERM => e
      cleanup_errors << e.message
    ensure
      try_signal.call("KILL", -pid)
      descendants.reverse_each { |child| try_signal.call("KILL", child) unless child == pid }
      send_signal("KILL", pid)
    end
    cleanup_errors.join("\n") unless cleanup_errors.empty?
  end

  def send_signal(signal, target)
    Process.kill(signal, target)
  rescue Errno::ESRCH
    nil
  end

  def main(arguments)
    options = { jobs: 4, timeout_seconds: 45, only: [] }
    merge = false
    parser = OptionParser.new do |cli|
      cli.banner = <<~USAGE.chomp
        Usage: ruby script/self_mutate_engine.rb [--jobs N] [--timeout-seconds N] [--only ID] [--shard INDEX/TOTAL]
               ruby script/self_mutate_engine.rb [--only ID] --merge REPORT...
      USAGE
      cli.on("--jobs N", Integer) { |number| options[:jobs] = number }
      cli.on("--timeout-seconds N", Integer) { |seconds| options[:timeout_seconds] = seconds }
      cli.on("--baseline-relative-timeout", "Allow up to twice the configured timeout for slow original suites") do
        options[:baseline_relative_timeout] = true
      end
      cli.on("--only ID") { |id| options[:only] << id }
      cli.on("--shard INDEX/TOTAL") { |shard| options[:shard] = shard }
      cli.on("--merge") { merge = true }
    end
    parser.parse!(arguments)
    root = File.expand_path("..", __dir__)

    if merge
      abort parser.to_s if arguments.empty? || options[:shard] || options[:baseline_relative_timeout]

      puts JSON.pretty_generate(merge_reports(root, arguments, only: options.fetch(:only)))
    else
      abort parser.to_s unless arguments.empty? && options.values_at(:jobs, :timeout_seconds).all?(&:positive?)

      puts JSON.pretty_generate(run(root, **options))
    end
  rescue ArgumentError, RuntimeError => e
    abort e.message
  end
end

SelfMutateEngine.main(ARGV) if $PROGRAM_NAME == __FILE__
