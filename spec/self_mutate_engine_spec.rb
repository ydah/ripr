# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"

RSpec.describe "Engine and runtime self-mutation" do
  let(:root) { File.expand_path("..", __dir__) }
  let(:script) { File.join(root, "script/self_mutate_engine.rb") }

  it "uses the prepared worker examples for static plan mutations in Runner" do
    require_relative "../script/self_mutate_engine"

    %w[run_static restore_static_plan].each do |method|
      mutant = { location: { file: "lib/ripr/engine/runner.rb" }, subject: "Ripr::Engine::Runner##{method}" }
      expect(SelfMutateEngine.suite(mutant)).to include("spec/static_run_spec.rb")
    end
  end

  it "exercises probe and kill verification for static replay mutations" do
    require_relative "../script/self_mutate_engine"

    examples = [
      "reports replay reach absent from the \#{mode} baseline",
      "checks \#{framework} \#{mode} non-infection verification for \#{outcome} tests",
      "requires \#{mode} mutation reach before replaying an apparent kill on original code"
    ]
    expected = examples.map { |example| SelfMutateEngine.focused_spec("spec/kill_order_spec.rb", example) }
    subjects = {
      "Ripr::Engine::Runner#run_static" => "runner.rb",
      "Ripr::Engine::StaticRun#call" => "static_run.rb",
      "Ripr::Engine::StaticRun.run" => "static_run.rb"
    }
    subjects.each do |subject, file|
      mutant = { location: { file: "lib/ripr/engine/#{file}" }, subject: subject }
      suite = SelfMutateEngine.suite(mutant)
      expect(suite).to include(*SelfMutateEngine::SUITES.fetch(file))
      expect(suite.grep(%r{\Aspec/kill_order_spec\.rb:\d+\z})).to match_array(expected)
    end

    plan_reader = { location: { file: "lib/ripr/engine/static_run.rb" }, subject: "Ripr::Engine::StaticRun.read_plan" }
    expect(SelfMutateEngine.suite(plan_reader)).to eq(SelfMutateEngine::SUITES.fetch("static_run.rb"))
  end

  it "follows moved example declarations and rejects missing or ambiguous matches" do
    require_relative "../script/self_mutate_engine"

    Dir.mktmpdir("ripr-focused-example") do |directory|
      path = File.join(directory, "fixture_spec.rb")
      example = "it \"runs the selected example\" do\nend\n"
      File.write(path, example)
      expect(SelfMutateEngine.focused_spec(path, "runs the selected example")).to eq("#{path}:1")
      File.write(path, "\n#{example}")
      expect(SelfMutateEngine.focused_spec(path, "runs the selected example")).to eq("#{path}:2")
      expect { SelfMutateEngine.focused_spec(path, "unknown example") }
        .to raise_error(ArgumentError, /"unknown example".*found 0/)
      File.write(path, example * 2)
      expect { SelfMutateEngine.focused_spec(path, "runs the selected example") }
        .to raise_error(ArgumentError, /"runs the selected example".*found 2/)
    end
  end

  it "uses the reach-map specifications for reach mutations in Runner" do
    require_relative "../script/self_mutate_engine"

    location = { file: "lib/ripr/engine/runner.rb" }
    %w[record_reach_map reach_baseline prepare_test_file_loading prepare_reach_selection verify_reach_setup_inputs!].each do |method|
      mutant = { location: location, subject: "Ripr::Engine::Runner##{method}" }
      expect(SelfMutateEngine.suite(mutant)).to eq(%w[spec/reach_map_cli_spec.rb spec/reach_selection_cli_spec.rb])
    end
    mutant = { location: location, subject: "Ripr::Engine::Runner#load_tests" }
    expect(SelfMutateEngine.suite(mutant)).to include("spec/cache_cli_spec.rb", "spec/profile_spec.rb")
  end

  it "runs the skipped-site CLI cases when Runner plans or collects skipped mutations" do
    require_relative "../script/self_mutate_engine"

    location = { file: "lib/ripr/engine/runner.rb" }
    %w[plan collect_skipped_mutants].each do |method|
      mutant = { location: location, subject: "Ripr::Engine::Runner##{method}" }
      expect(SelfMutateEngine.suite(mutant)).to eq([*SelfMutateEngine::SUITES.fetch("runner.rb"), "spec/dynamic_body_cli_spec.rb"])
    end
  end

  it "uses baseline feature specifications when Runner prepares a baseline" do
    require_relative "../script/self_mutate_engine"

    mutant = { location: { file: "lib/ripr/engine/runner.rb" }, subject: "Ripr::Engine::Runner#prepare_baseline" }
    suite = SelfMutateEngine.suite(mutant)
    expect(suite).to include("spec/baseline_stability_cli_spec.rb", "spec/shard_cli_spec.rb",
                             *SelfMutateEngine::SUITES.fetch("runner.rb"))
    declarations = suite.grep(%r{\Aspec/reach_selection_cli_spec\.rb:\d+\z}).map do |selector|
      path, line = selector.split(":")
      File.readlines(File.join(root, path)).fetch(Integer(line) - 1)
    end
    expect(declarations).to include(a_string_including("retains trailing Minitest declarations containing"),
                                    a_string_including("runs the full baseline when a requested reach map is missing"))
  end

  it "keeps the ordinary Runner suite and adds the CLI examples for baseline workflows" do
    require_relative "../script/self_mutate_engine"

    workflows = {
      "call" => ["plans one baseline and runs disjoint slices", "files when a trailing declaration is independent"],
      "diff_test_priorities" => ["runs remaining covering tests after a changed test passes"],
      "execute_selection" => ["plans one baseline and runs disjoint slices", "verdicts while only executing the affected baseline test"],
      "load_tests" => ["files when a trailing declaration is independent", "runs a full baseline after failed narrowing"],
      "probe_baseline" => ["runs the full baseline when selected tests load a new Ruby dependency", "first load a worktree alias",
                           "Ruby dependency is restored after loading"],
      "run_baseline" => ["honors a higher timeout base when recording a reach map", "uses the configured timeout base"],
      "run_baseline_tests" => ["quarantines changing outcomes", "retains RSpec pending outcomes"],
      "with_project" => ["records the full baseline with the", "plans one baseline and runs disjoint slices"]
    }
    workflows.each do |method, descriptions|
      mutant = { location: { file: "lib/ripr/engine/runner.rb" }, subject: "Ripr::Engine::Runner##{method}" }
      suite = SelfMutateEngine.suite(mutant)
      expect(suite).to include(*SelfMutateEngine::SUITES.fetch("runner.rb"))
      examples = suite.filter_map do |selector|
        path, line = selector.split(":")
        File.readlines(File.join(root, path)).fetch(Integer(line) - 1) if line
      end
      descriptions.each { |description| expect(examples).to include(a_string_including(description)) }
    end
  end

  it "adds the Rails baseline case for mutations of project boot and baseline execution" do
    require_relative "../script/self_mutate_engine"

    %w[load_project run_baseline_tests].each do |method|
      mutant = { location: { file: "lib/ripr/engine/runner.rb" }, subject: "Ripr::Engine::Runner##{method}" }
      ordinary = SelfMutateEngine.suite(mutant)
      expect(ordinary).not_to include(SelfMutateEngine::RAILS_BASELINE_SPEC)
      expect(SelfMutateEngine.suite(mutant, gemfile: "gemfiles/rails.gemfile"))
        .to eq([SelfMutateEngine::RAILS_BASELINE_SPEC, *ordinary])
    end
  end

  it "exercises gem template replay for the reach-map template methods" do
    require_relative "../script/self_mutate_engine"

    example = SelfMutateEngine.focused_spec("spec/rails_integration_spec.rb",
                                            "narrows over unchanged gem templates and checks their bytes again on replay")
    location = { file: "lib/ripr/engine/reach_map.rb" }
    %w[gem_template_key gem_templates matching_gem_templates?].each do |method|
      mutant = { location: location, subject: "Ripr::Engine::ReachMap##{method}" }
      ordinary = SelfMutateEngine.suite(mutant)
      expect(ordinary).not_to include(example)
      expect(SelfMutateEngine.suite(mutant, gemfile: SelfMutateEngine::RAILS_GEMFILE)).to eq([example, *ordinary])
    end
  end

  it "adds the Rails product case when mutating product replays with the Rails bundle" do
    require_relative "../script/self_mutate_engine"

    mutant = { location: { file: "lib/ripr/engine/scheduler.rb" }, subject: "Ripr::Engine::Scheduler#execute_product" }
    ordinary = SelfMutateEngine.suite(mutant)
    expect(ordinary).to include("spec/literal_products_spec.rb")
    expect(ordinary).not_to include(SelfMutateEngine::RAILS_PRODUCT_SPEC)
    expect(SelfMutateEngine.suite(mutant, gemfile: SelfMutateEngine::RAILS_GEMFILE))
      .to eq([*ordinary, SelfMutateEngine::RAILS_PRODUCT_SPEC])
  end

  it "runs the Rails reach-map case for input tracking mutations with the Rails bundle" do
    require_relative "../script/self_mutate_engine"

    description = "selects Rails tests with a matching reach map and falls back when SQLite inputs change"
    example = SelfMutateEngine.focused_spec("spec/rails_integration_spec.rb", description)
    subjects = {
      "reach_map.rb" => %w[ReachMap#capture ReachMap#matching_required_inputs? ReachMap#record_template
                           ReachMap#required_inputs ReachMap#start_template_trace],
      "reach_selection.rb" => %w[ReachSelection#required_inputs_match? ReachSelection#test_ids]
    }
    subjects.each do |file, methods|
      methods.each do |method|
        mutant = { location: { file: "lib/ripr/engine/#{file}" }, subject: "Ripr::Engine::#{method}" }
        ordinary = SelfMutateEngine.suite(mutant)
        expect(ordinary).not_to include(example)
        uploads = method == "ReachMap#capture" ? [SelfMutateEngine::RAILS_UPLOAD_SPEC, SelfMutateEngine::RAILS_BASELINE_SPEC] : []
        expect(SelfMutateEngine.suite(mutant, gemfile: SelfMutateEngine::RAILS_GEMFILE)).to eq([example, *uploads, *ordinary])
      end
    end

    unrelated = { location: { file: "lib/ripr/engine/reach_map.rb" }, subject: "Ripr::Engine::ReachMap#method_ids" }
    expect(SelfMutateEngine.suite(unrelated, gemfile: SelfMutateEngine::RAILS_GEMFILE)).to eq(SelfMutateEngine.suite(unrelated))
  end

  it "uses the shard specifications for shard-only mutations in Runner" do
    require_relative "../script/self_mutate_engine"

    location = { file: "lib/ripr/engine/runner.rb" }
    %w[record_shard_plan run_sharding empty_baseline write_shard_plan cache_metadata
       use_shard_baseline validate_shard_baseline].each do |method|
      mutant = { location: location, subject: "Ripr::Engine::Runner##{method}" }
      expect(SelfMutateEngine.suite(mutant)).to eq(%w[spec/shard_cli_spec.rb spec/shard_merge_cli_spec.rb])
    end
  end

  it "keeps the Runner suite and exercises shard setup for run_project mutations" do
    require_relative "../script/self_mutate_engine"

    mutant = { location: { file: "lib/ripr/engine/runner.rb" }, subject: "Ripr::Engine::Runner#run_project" }
    suite = SelfMutateEngine.suite(mutant)
    expect(suite).to include("spec/shard_cli_spec.rb", *SelfMutateEngine::SUITES.fetch("runner.rb"))
    rails_suite = SelfMutateEngine.suite(mutant, gemfile: "gemfiles/rails.gemfile")
    description = "uses both configured Rails workers for ordinary mutation trials"
    workers = SelfMutateEngine.focused_spec("spec/rails_integration_spec.rb", description)
    expect(rails_suite).to eq([workers, SelfMutateEngine::RAILS_BASELINE_SPEC, SelfMutateEngine::RAILS_DEFERRED_CACHE_SPEC, *suite])

    preparation = mutant.merge(subject: "Ripr::Engine::Runner#prepare_rails_workers")
    expect(SelfMutateEngine.suite(preparation, gemfile: SelfMutateEngine::RAILS_GEMFILE))
      .to eq([workers, *SelfMutateEngine.suite(preparation)])
  end

  it "adds the String shard guidance example only for shard-report writing mutations" do
    require_relative "../script/self_mutate_engine"

    location = { file: "lib/ripr/engine/shard_report.rb" }
    mutant = { location: location, subject: "Ripr::Engine::ShardReport.write" }
    suite = SelfMutateEngine.suite(mutant)
    expect(suite[0...-1]).to eq(SelfMutateEngine::SUITES.fetch("shard_report.rb"))
    path, line = suite.last.split(":")
    expect(path).to eq("spec/comparison_inputs_spec.rb")
    expect(File.readlines(File.join(root, path)).fetch(Integer(line) - 1))
      .to include('it "preserves exact String guidance through a shared shard baseline and merge"')
    expect(SelfMutateEngine.suite({ location: location, subject: "Ripr::Engine::ShardReport.sources_for" }))
      .to eq(SelfMutateEngine::SUITES.fetch("shard_report.rb"))
  end

  it "exercises exact String guidance for operand sampling mutations" do
    require_relative "../script/self_mutate_engine"

    location = { file: "lib/ripr/runtime.rb" }
    mutant = { location:, subject: "Ripr::Probe#sample_operands" }
    suite = SelfMutateEngine.suite(mutant)
    expect(suite[0...-1]).to eq(SelfMutateEngine::SUITES.fetch("runtime.rb"))
    path, line = suite.last.split(":")
    expect(path).to eq("spec/comparison_inputs_spec.rb")
    expect(File.readlines(File.join(root, path)).fetch(Integer(line) - 1)).to include("uses exact String observations")
    expect(SelfMutateEngine.suite(mutant.merge(subject: "Ripr::Probe#record"))).to eq(SelfMutateEngine::SUITES.fetch("runtime.rb"))
  end

  it "uses the merge specifications for merged result-cache mutations" do
    require_relative "../script/self_mutate_engine"

    location = { file: "lib/ripr/engine/result_cache.rb" }
    %w[Ripr::Engine::ResultCache.write_merged Ripr::Engine::ResultCache#matching_shard_inputs?].each do |subject|
      mutant = { location: location, subject: subject }
      expect(SelfMutateEngine.suite(mutant)).to eq(%w[spec/shard_merge_cli_spec.rb])
    end
    mutant = { location: location, subject: "Ripr::Engine::ResultCache#write" }
    expect(SelfMutateEngine.suite(mutant)).to include("spec/result_cache_spec.rb", "spec/cache_cli_spec.rb")
  end

  it "exercises merged dependencies when mutating partial baseline validation" do
    require_relative "../script/self_mutate_engine"

    mutant = { location: { file: "lib/ripr/engine/result_cache.rb" }, subject: "Ripr::Engine::ResultCache#test_load_inputs_changed?" }
    suite = SelfMutateEngine.suite(mutant)
    expect(suite).to include(*SelfMutateEngine::SUITES.fetch("result_cache.rb"))
    selectors = suite.grep(%r{\Aspec/shard_merge_cli_spec\.rb:\d+\z})
    expect(selectors.length).to eq(1)
    path, line = selectors.first.split(":")
    expect(File.readlines(File.join(root, path)).fetch(Integer(line) - 1))
      .to include("reruns a merged baseline if an added test changes a retained Ruby dependency")
  end

  it "runs the literal-product diagnosis specs for the Scheduler's product methods" do
    require_relative "../script/self_mutate_engine"

    location = { file: "lib/ripr/engine/scheduler.rb" }
    scheduler_specs = SelfMutateEngine::SUITES.fetch("scheduler.rb")
    %w[diagnose_products execute_product stable_original_replays].each do |method|
      mutant = { location: location, subject: "Ripr::Engine::Scheduler##{method}" }
      expect(SelfMutateEngine.suite(mutant)).to eq([*scheduler_specs, "spec/literal_products_spec.rb"])
    end

    diagnose = { location: location, subject: "Ripr::Engine::Scheduler#diagnose" }
    fallback = SelfMutateEngine.focused_spec("spec/literal_products_spec.rb",
                                             "preserves the existing exit trials before running a separate product fallback")
    expect(SelfMutateEngine.suite(diagnose)).to eq([fallback, *scheduler_specs])
  end

  it "runs the Rails zero-product fixture for scheduler worker selection" do
    require_relative "../script/self_mutate_engine"

    location = { file: "lib/ripr/engine/scheduler.rb" }
    scheduler_specs = SelfMutateEngine::SUITES.fetch("scheduler.rb")
    %w[execute observe_trials].each do |method|
      mutant = { location: location, subject: "Ripr::Engine::Scheduler##{method}" }
      expect(SelfMutateEngine.suite(mutant)).to eq(scheduler_specs)
      expect(SelfMutateEngine.suite(mutant, gemfile: SelfMutateEngine::RAILS_GEMFILE))
        .to eq([SelfMutateEngine::RAILS_PRODUCT_SPEC, *scheduler_specs])
    end
  end

  it "adds product and reach-map evidence examples to result-cache mutations" do
    require_relative "../script/self_mutate_engine"

    location = { file: "lib/ripr/engine/result_cache.rb" }
    examples = {
      "valid_record?" => [["spec/literal_products_spec.rb", "reruns a cached result with malformed product evidence"]],
      "result_for" => [
        ["spec/literal_products_spec.rb", "drops product evidence when call-graph reuse downgrades the diagnosis"],
        ["spec/reach_selection_cli_spec.rb", "keeps verdicts current after an ignored Ruby helper changes"]
      ]
    }
    base = SelfMutateEngine::SUITES.fetch("result_cache.rb")
    examples.each do |method, expected|
      mutant = { location: location, subject: "Ripr::Engine::ResultCache##{method}" }
      suite = SelfMutateEngine.suite(mutant)
      expect(suite.take(base.size)).to eq(base)
      selectors = suite.drop(base.size)
      expect(selectors.size).to eq(expected.size)
      selectors.zip(expected).each do |selector, (file, description)|
        path, line = selector.split(":")
        expect(path).to eq(file)
        expect(File.readlines(File.join(root, path)).fetch(Integer(line) - 1)).to include(%(it "#{description}))
      end
    end
  end

  it "runs the cache and shard regressions for mutations to worker dependency tracking" do
    require_relative "../script/self_mutate_engine"

    mutant = { location: { file: "lib/ripr/engine/scheduler.rb" }, subject: "Ripr::Engine::Scheduler#run_workers" }
    examples = SelfMutateEngine.suite(mutant).grep(/:\d+\z/).to_h do |selector|
      path, line = selector.split(":")
      [path, File.readlines(File.join(root, path)).fetch(Integer(line) - 1)]
    end
    expect(examples.fetch("spec/cache_cli_spec.rb")).to include("loaded only by a")
    expect(examples.fetch("spec/shard_merge_cli_spec.rb")).to include("only loaded by a mutation worker")
  end

  it "adds the shard cost and verification replay CLI examples to the scheduler suite" do
    require_relative "../script/self_mutate_engine"

    examples = {
      "shard_costs" => ["spec/shard_cli_spec.rb", "plans one baseline and runs disjoint slices without replacing the ordinary snapshot"],
      "verify_kills" => ["spec/profile_spec.rb", "marks test counts unknown for interrupted mutants and counts completed tests and replays"]
    }
    examples.each do |method, (file, description)|
      mutant = { location: { file: "lib/ripr/engine/scheduler.rb" }, subject: "Ripr::Engine::Scheduler##{method}" }
      suite = SelfMutateEngine.suite(mutant)
      expect(suite[0...-1]).to eq(SelfMutateEngine::SUITES.fetch("scheduler.rb"))
      path, line = suite.last.split(":")
      expect(path).to eq(file)
      expect(File.readlines(File.join(root, path)).fetch(Integer(line) - 1)).to include(%(it "#{description}"))
    end
  end

  it "runs known Engine and runtime variants with the same suites as their original sources" do
    options = ["--jobs", "2", "--only", "9b991da16a", "--only", "33ef81ef7c"]
    output, error, status = Open3.capture3(RbConfig.ruby, script, *options, chdir: root)

    expect(status).to be_success, error
    report = JSON.parse(output)
    expect(report.fetch("mutants").map { |result| result.values_at("id", "status") })
      .to contain_exactly(%w[9b991da16a killed], %w[33ef81ef7c killed])
    expect(report.fetch("baselines").values).to all(include("status" => "passed"))

    Dir.mktmpdir("ripr-engine-shards") do |directory|
      paths = (1..2).map do |index|
        output, error, status = Open3.capture3(RbConfig.ruby, script, *options, "--shard", "#{index}/2", chdir: root)
        expect(status).to be_success, error
        expect(JSON.parse(output).fetch("mutants").size).to eq(1)
        path = File.join(directory, "#{index}.json")
        File.write(path, output)
        path
      end

      merge = ->(files) { Open3.capture3(RbConfig.ruby, script, *options, "--merge", *files, chdir: root) }
      output, error, status = merge.call(paths.reverse)
      expect(status).to be_success, error
      merged = JSON.parse(output)
      expect(merged.fetch("summary")).to eq(report.fetch("summary"))
      expect(merged.fetch("mutants").map { |result| result.values_at("full_id", "status") })
        .to eq(report.fetch("mutants").map { |result| result.values_at("full_id", "status") })
      expect(merged.fetch("baselines").keys).to match_array(report.fetch("baselines").keys)

      [paths.take(1), [paths.first, paths.first], [*paths, paths.first]].each do |incomplete|
        output, error, status = merge.call(incomplete)
        expect(status).not_to be_success
        expect(output).to be_empty
        expect(error).to include("mutation inventory")
      end

      stale = JSON.parse(File.read(paths.first))
      stale.fetch("mutants").first["original"] = "older source"
      File.write(paths.first, JSON.generate(stale))
      output, error, status = merge.call(paths)
      expect(status).not_to be_success
      expect(output).to be_empty
      expect(error).to include("mutation inventory")
    end
  end

  it "extends the mutant deadline to fit a slow original suite when requested" do
    require_relative "../script/self_mutate_engine"

    Dir.mktmpdir("ripr-engine-baseline-deadline") do |directory|
      %w[Gemfile Gemfile.lock ripr.gemspec lib/ripr.rb lib/ripr/version.rb spec/spec_helper.rb].each do |path|
        source = File.join(root, path)
        destination = File.join(directory, path)
        next unless File.exist?(source)

        FileUtils.mkdir_p(File.dirname(destination))
        FileUtils.cp(source, destination)
      end
      FileUtils.mkdir_p(File.join(directory, "lib/ripr/engine"))
      File.write(File.join(directory, "lib/ripr/engine/child.rb"), "module Fixture; def self.value; 1; end; end\n")
      File.write(File.join(directory, "spec/engine_spec.rb"), <<~RUBY)
        require_relative "../lib/ripr/engine/child"
        RSpec.describe "slow original" do
          it "passes after the mutant deadline" do
            sleep 3.2
            expect(Fixture.value).to eq(1)
          end
        end
      RUBY
      mutants = SelfMutateEngine.analyze(directory).fetch("lib/ripr/engine/child.rb").fetch(:mutants)
      mutant = mutants.find { |candidate| candidate.values_at(:original, :mutated) == %w[1 2] }

      options = { jobs: 1, timeout_seconds: 3, only: [mutant.fetch(:id)] }
      report = SelfMutateEngine.run(directory, **options)

      expect(report.fetch("baselines").fetch("spec/engine_spec.rb")).to include("status" => "passed", "examples" => 1)
      expect(report.fetch("mutants").map { |result| result.fetch("status") }).to eq(["timeout"])

      calibrated = SelfMutateEngine.run(directory, **options, baseline_relative_timeout: true)

      expect(calibrated.fetch("mutants")).to contain_exactly(include("status" => "killed", "examples" => 1))
    end
  end

  it "distinguishes an example failure, an error loading specs, a crashed process, and a timeout" do
    require_relative "../script/self_mutate_engine"

    Dir.mktmpdir("ripr-self-mutation-fixture") do |directory|
      %w[Gemfile Gemfile.lock ripr.gemspec lib spec/spec_helper.rb].each do |path|
        source = File.join(root, path)
        destination = File.join(directory, path)
        next unless File.exist?(source)

        FileUtils.mkdir_p(File.dirname(destination))
        FileUtils.cp_r(source, destination)
      end
      file = "spec/fixture_spec.rb"
      absolute = File.join(directory, file)
      config = { bundle_path: Bundler.settings[:path] && File.expand_path(Bundler.settings[:path], root), timeout_seconds: 10 }

      File.write(absolute, <<~RUBY)
        RSpec.describe "fixture" do
          it "uses the copied bundle lock" do
            expect(File.identical?(Bundler.default_lockfile, "Gemfile.lock")).to be(true)
          end
        end
      RUBY
      expect(SelfMutateEngine.run_specs(directory, [file], **config)).to include("status" => "not_detected", "examples" => 1)

      rails_gemfile = File.join(directory, SelfMutateEngine::RAILS_GEMFILE)
      FileUtils.mkdir_p(File.dirname(rails_gemfile))
      File.write(rails_gemfile, 'eval_gemfile "../Gemfile"')
      ordinary = SelfMutateEngine.run_specs(directory, [file], gemfile: SelfMutateEngine::RAILS_GEMFILE, **config)
      expect(ordinary).to include("status" => "not_detected", "examples" => 1)

      File.write(absolute, 'RSpec.describe("fixture") { it("fails") { expect(1).to eq(2) } }')
      failure = SelfMutateEngine.run_specs(directory, [file], **config)
      expect(failure).to include("status" => "killed", "examples" => 1)

      File.write(absolute, 'raise "load error"')
      load_error = SelfMutateEngine.run_specs(directory, [file], **config)
      expect(load_error).to include("status" => "error", "error" => include("load error"))

      File.write(absolute, 'Process.kill("KILL", Process.pid)')
      crash = SelfMutateEngine.run_specs(directory, [file], **config)
      expect(crash).to include("status" => "error", "error" => include("signal"))

      File.write(absolute, "sleep 30")
      timeout = SelfMutateEngine.run_specs(directory, [file], **config, timeout_seconds: 0.5)
      expect(timeout).to include("status" => "timeout")
    end
  end

  it "rejects an original suite with no passing examples" do
    require_relative "../script/self_mutate_engine"

    Dir.mktmpdir("ripr-engine-pending-suite") do |directory|
      SelfMutateEngine.copy_project(root, directory)
      path = "lib/ripr/engine/profile.rb"
      File.write(File.join(directory, path), "module Fixture; def self.value = 1; end\n")
      spec = File.join(directory, "spec/profile_spec.rb")
      mutant = SelfMutateEngine.analyze(directory).fetch(path).fetch(:mutants).first
      ['RSpec.describe("fixture") { it("is pending") { skip "unavailable" } }', ""].each do |source|
        File.write(spec, source)
        expect { SelfMutateEngine.run(directory, jobs: 1, timeout_seconds: 10, only: [mutant.fetch(:id)]) }
          .to raise_error(RuntimeError, /Original tests failed.*RSpec reported zero passing examples/m)
      end
    end
  end

  it "requires a surviving mutation to pass the same examples as its baseline" do
    require_relative "../script/self_mutate_engine"

    Dir.mktmpdir("ripr-engine-example-identity") do |directory|
      SelfMutateEngine.copy_project(root, directory)
      path = "lib/ripr/engine/profile.rb"
      File.write(File.join(directory, path), "module Fixture; def self.value = 1; end\n")
      File.write(File.join(directory, "spec/profile_spec.rb"), <<~RUBY)
        require_relative "../lib/ripr/engine/profile"
        RSpec.describe "fixture" do
          it("is pending") { skip "unavailable" }

          if Fixture.value == 2
            it "checks the alternate value" do
              expect(Fixture.value).to be > 1
            end
          else
            it "checks the usual value" do
              expect(Fixture.value).to be < 2
            end
          end
        end
      RUBY
      variants = SelfMutateEngine.analyze(directory).fetch(path).fetch(:mutants)
      ids = variants.select { |mutant| %w[0 2].include?(mutant.fetch(:mutated)) }.map { |mutant| mutant.fetch(:id) }
      report = SelfMutateEngine.run(directory, jobs: 1, timeout_seconds: 10, only: ids)

      expect(report.fetch("mutants")).to contain_exactly(
        include("mutated" => "0", "status" => "not_detected"),
        include("mutated" => "2", "status" => "error", "error" => include("different passing examples"))
      )
    end
  end

  it "credits a kill only when its failing example passed on the original code" do
    require_relative "../script/self_mutate_engine"

    Dir.mktmpdir("ripr-engine-killing-example") do |directory|
      SelfMutateEngine.copy_project(root, directory)
      path = "lib/ripr/engine/profile.rb"
      File.write(File.join(directory, path), "module Fixture; def self.value = 1; end\n")
      spec = File.join(directory, "spec/profile_spec.rb")
      File.write(spec, <<~RUBY)
        require_relative "../lib/ripr/engine/profile"
        RSpec.describe "fixture" do
          it "checks the alternate value when available" do
            skip "unavailable" unless Fixture.value == 2
            expect(Fixture.value).to eq(1)
          end

          it "requires a positive value" do
            expect(Fixture.value).to be_positive
          end
        end
      RUBY
      variants = SelfMutateEngine.analyze(directory).fetch(path).fetch(:mutants)
      ids = variants.select { |mutant| %w[0 2].include?(mutant.fetch(:mutated)) }.map { |mutant| mutant.fetch(:id) }
      report = SelfMutateEngine.run(directory, jobs: 1, timeout_seconds: 10, only: ids)

      expect(report.fetch("mutants")).to contain_exactly(
        include("mutated" => "0", "status" => "killed", "killed_by" => "fixture requires a positive value"),
        include("mutated" => "2", "status" => "error", "error" => include("did not pass on original code"))
      )
      expect(report.fetch("baselines").fetch("spec/profile_spec.rb")).not_to have_key("passing_examples")
      report.fetch("mutants").each { |mutant| expect(mutant).not_to have_key("failed_example") }
    end
  end

  it "rejects shards that passed different examples in the same original suite" do
    require_relative "../script/self_mutate_engine"

    Dir.mktmpdir("ripr-engine-shard-baselines") do |directory|
      SelfMutateEngine.copy_project(root, directory)
      path = "lib/ripr/engine/profile.rb"
      File.write(File.join(directory, path), "module Fixture; def self.value = 1; end\n")
      spec = File.join(directory, "spec/profile_spec.rb")
      original = 'RSpec.describe("fixture") { it("passes the original example") {} }'
      File.write(spec, original)
      variants = SelfMutateEngine.analyze(directory).fetch(path).fetch(:mutants)
      ids = variants.select { |mutant| %w[0 2].include?(mutant.fetch(:mutated)) }.map { |mutant| mutant.fetch(:id) }

      write_shard = lambda do |index|
        fragment = SelfMutateEngine.run(directory, jobs: 1, timeout_seconds: 10, only: ids, shard: "#{index}/2")
        report = File.join(directory, "shard-#{index}.json")
        File.write(report, JSON.generate(fragment))
        report
      end
      reports = [write_shard.call(1), write_shard.call(2)]
      expect(SelfMutateEngine.merge_reports(directory, reports, only: ids).fetch("mutants").length).to eq(2)

      File.write(spec, original.sub("original example", "replacement example"))
      write_shard.call(2)
      expect { SelfMutateEngine.merge_reports(directory, reports, only: ids) }
        .to raise_error(ArgumentError, "Engine shards passed different baseline examples for spec/profile_spec.rb")
    end
  end

  it "reaps a timed-out RSpec process when signaling its group is denied" do
    require_relative "../script/self_mutate_engine"

    Dir.mktmpdir("ripr-engine-denied-signal") do |directory|
      SelfMutateEngine.copy_project(root, directory)
      file = "spec/sleeping_spec.rb"
      File.write(File.join(directory, file), "sleep 30\n")
      pid = nil
      kill_process = Process.method(:kill)
      allow(Process).to receive(:spawn).and_wrap_original do |spawn, *args, **kwargs|
        spawn.call(*args, **kwargs).tap { |child| pid ||= child }
      end
      allow(Process).to receive(:kill).and_wrap_original do |kill, signal, target|
        raise Errno::EPERM, "injected group denial" if pid && target == -pid

        kill.call(signal, target)
      end

      result = SelfMutateEngine.run_specs(directory, [file], timeout_seconds: 0.5, bundle_path: nil)
      expect(result).to include("status" => "timeout", "cleanup_error" => include("injected group denial"))
      expect { Process.wait(pid) }.to raise_error(Errno::ECHILD)
    ensure
      begin
        if pid && Process.waitpid(pid, Process::WNOHANG).nil?
          kill_process.call("KILL", pid)
          Process.wait(pid)
        end
      rescue Errno::ECHILD, Errno::ESRCH
        nil
      end
    end
  end

  it "counts a static loading error when the executable also fails" do
    require_relative "../script/self_mutate_engine"

    mutants = SelfMutateEngine.analyze(root).fetch("lib/ripr/runtime.rb").fetch(:mutants)
    mutant = mutants.find { |candidate| candidate.values_at(:original, :mutated) == ["[name, String.instance_method(name)]", "[]"] }
    report = SelfMutateEngine.run(root, jobs: 1, timeout_seconds: 60, only: [mutant.fetch(:id)])

    expect(report.fetch("mutants")).to contain_exactly(
      include("status" => "killed", "killed_by" => start_with("ripr command"))
    )
  end

  it "keeps the suite error when the executable starts" do
    require_relative "../script/self_mutate_engine"

    Dir.mktmpdir("ripr-engine-startup") do |directory|
      SelfMutateEngine.copy_project(root, directory)
      path = "lib/ripr/engine/profile.rb"
      File.write(File.join(directory, path), "PROFILE_FIXTURE = 1\n")
      File.write(File.join(directory, "spec/profile_spec.rb"), <<~RUBY)
        require_relative "../lib/ripr/engine/profile"
        raise "suite load failed" unless PROFILE_FIXTURE == 1

        RSpec.describe("fixture") { it("passes") {} }
      RUBY
      mutants = SelfMutateEngine.analyze(directory).fetch(path).fetch(:mutants)
      mutant = mutants.find { |candidate| candidate.values_at(:original, :mutated) == %w[1 2] }
      report = SelfMutateEngine.run(directory, jobs: 1, timeout_seconds: 60, only: [mutant.fetch(:id)])

      expect(report.fetch("mutants")).to contain_exactly(include("status" => "error", "error" => include("suite load failed")))
    end
  end

  it "requires selected Rails examples to pass alongside other specs" do
    require_relative "../script/self_mutate_engine"

    Dir.mktmpdir("ripr-engine-rails-spec") do |directory|
      SelfMutateEngine.copy_project(root, directory)
      File.write(File.join(directory, "spec/ordinary_spec.rb"), 'RSpec.describe("ordinary") { it("passes") {} }')
      File.write(File.join(directory, "spec/rails_integration_spec.rb"), "")

      config = { bundle_path: Bundler.settings[:path] && File.expand_path(Bundler.settings[:path], root), timeout_seconds: 10 }
      tests = ["spec/ordinary_spec.rb", SelfMutateEngine::RAILS_BASELINE_SPEC, SelfMutateEngine::RAILS_PRODUCT_SPEC,
               SelfMutateEngine::RAILS_REACH_SPEC, SelfMutateEngine::RAILS_GEM_TEMPLATE_SPEC]
      result = SelfMutateEngine.run_specs(directory, tests, **config)

      expect(result).to include("status" => "error")
      expect(result.fetch("error")).to include("restores the same Rails test database", "diagnoses zero products", "selects Rails tests",
                                               "narrows over unchanged gem templates")
    end
  end
end
