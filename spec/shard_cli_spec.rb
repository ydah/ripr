# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "../lib/ripr/engine/shard_plan"

RSpec.describe "ripr shared shard plan" do
  let(:executable) { File.expand_path("../exe/ripr", __dir__) }

  def git(directory, *args)
    output, error, status = Open3.capture3("git", "-C", directory, "-c", "maintenance.auto=false", *args)
    raise error unless status.success?

    output.strip
  end

  def command(directory, *args, env: {}, exit_code: 0)
    output, error, status = Open3.capture3(env, RbConfig.ruby, executable, *args, "--operators", "comparison", chdir: directory)
    expect(status.exitstatus).to eq(exit_code), error
    [output, error]
  end

  def with_project(spec_source: nil)
    Dir.mktmpdir("ripr-shards") do |directory|
      FileUtils.mkdir_p(File.join(directory, "lib"))
      File.write(File.join(directory, "lib/subject.rb"), <<~SOURCE)
        class Subject
          def self.low?(value) = value < 5
          def self.high?(value) = value > 10
          def self.unobserved?(value) = value >= 5
        end
      SOURCE
      test_source = <<~SOURCE
        require "minitest/autorun"
        require_relative "../lib/subject"

        class SubjectTest < Minitest::Test
          def test_low
            assert_equal false, Subject.low?(5)
          end

          def test_high
            assert_equal false, Subject.high?(10)
          end
        end
      SOURCE
      test_dir, basename = spec_source ? %w[spec subject_spec.rb] : %w[test subject_test.rb]
      FileUtils.mkdir_p(File.join(directory, test_dir))
      File.write(File.join(directory, test_dir, basename), spec_source || test_source)
      git(directory, "init", "-q")
      commit(directory)
      yield directory
    end
  end

  def commit(directory)
    git(directory, "add", "lib", File.directory?(File.join(directory, "test")) ? "test" : "spec")
    git(directory, "-c", "user.name=Ripr Test", "-c", "user.email=test@example.test", "commit", "-qm", "fixture")
  end

  def json(directory, path)
    JSON.parse(File.read(File.join(directory, path)))
  end

  it "plans one baseline and runs disjoint slices without replacing the ordinary snapshot" do
    with_project do |directory|
      File.open(File.join(directory, "lib/subject.rb"), "a") { |file| file.puts("EXCLUDED = 4 > 3") }
      commit(directory)
      output, = command(directory, "--full", "--reporter", "agent")
      excluded = JSON.parse(output).fetch("summary").fetch("static")
      expect(excluded).to be_positive
      snapshot = File.binread(File.join(directory, ".ripr/snapshot.json"))
      expected = JSON.parse(snapshot).fetch("mutants").transform_values { |result| result.fetch("status") }

      command(directory, "shard-plan", "2", "--profile")
      plan = json(directory, ".ripr/shard-plan.json")
      identity = plan.fetch("identity")
      expect(identity).to include("framework" => "minitest", "test_load_order" => ["test/subject_test.rb"],
                                  "database_inputs" => [], "load_reads" => match(/\A[0-9a-f]{64}\z/))
      discovered = identity.fetch("discovered").to_h { |test| [test.fetch("id"), test.values_at("file", "line")] }
      expect(discovered).to eq("SubjectTest#test_low" => ["test/subject_test.rb", 5],
                               "SubjectTest#test_high" => ["test/subject_test.rb", 9])
      expect(plan.dig("report", "run", "metrics", "baseline_tests_run")).to eq(2)
      expect(plan.dig("report", "static")).to eq(excluded)
      expect(plan.fetch("shards").flatten).to match_array(expected.keys)
      expect(plan.fetch("shards").map(&:size)).to all(be_positive)
      fragments = (1..2).flat_map do |index|
        report_dir = ".ripr/shard-#{index}"
        output, = command(directory, "--shard", "#{index}/2", "--report-dir", report_dir, "--reporter", "agent",
                          "--fail-on-survived", "--threshold", "100", "--profile")
        report = JSON.parse(output)
        expect(report.dig("run", "metrics")).to include("baseline_reused" => true, "baseline_tests_run" => 0)
        expect(report.fetch("summary").fetch("static")).to eq(0)
        expect(json(directory, "#{report_dir}/profile.json").fetch("baseline")).to eq(
          "tests_run" => 0, "tests_reused" => 2, "cache_hit_fraction" => 1.0
        )
        fragment = json(directory, "#{report_dir}/shard.json")
        expect(fragment).to include("version" => 1, "index" => index, "total" => 2, "plan_digest" => match(/\A[0-9a-f]{64}\z/))
        expect(fragment.fetch("results").map { |result| result.fetch("full_id") }).to match_array(plan.fetch("shards").fetch(index - 1))
        fragment.fetch("results")
      end
      expect(fragments.to_h { |result| result.values_at("full_id", "status") }).to eq(expected)
      expect(File.binread(File.join(directory, ".ripr/snapshot.json"))).to eq(snapshot)

      merged, = command(directory, "merge", ".ripr/shard-1/shard.json", ".ripr/shard-2/shard.json", "--reporter", "agent")
      expect(JSON.parse(merged).fetch("summary").fetch("static")).to eq(excluded)
    end
  end

  it "preserves an existing shard result when the plan has different cache inputs" do
    with_project do |directory|
      command(directory, "--full")
      command(directory, "shard-plan", "2")
      command(directory, "--shard", "1/2")
      paths = %w[.ripr/snapshot.json .ripr/report/shard.json].map { |path| File.join(directory, path) }
      before = paths.map { |path| File.binread(path) }
      plan_path = File.join(directory, ".ripr/shard-plan.json")
      plan = JSON.parse(File.read(plan_path))
      plan.fetch("cache")["env_hash"] = "0" * 64
      File.write(plan_path, JSON.generate(plan))

      output, error = command(directory, "--shard", "1/2", "--reporter", "agent", exit_code: 1)
      expect(error).to include("shard plan does not match the cache inputs")
      expect(output).to be_empty
      expect(paths.map { |path| File.binread(path) }).to eq(before)
    end
  end

  {
    worker: "shard worker Ruby inputs have changed or cannot be verified",
    baseline: "project inputs changed while preparing the shard plan"
  }.each do |input, diagnostic|
    it "preserves the previous shard result when a mutation changes a #{input} input" do
      with_project do |directory|
        FileUtils.mkdir_p(File.join(directory, ".ripr"))
        support = File.join(directory, ".ripr/worker_support.rb")
        trigger = File.join(directory, ".ripr/rewrite_input")
        fixture = File.join(directory, "test/worker_fixture.txt")
        File.write(support, "SHARD_WORKER_THRESHOLD = 5\n")
        File.write(fixture, "original\n")
        File.write(File.join(directory, ".git/info/exclude"), "/test/worker_fixture.txt\n")
        changed_path, changed_contents = input == :worker ? [support, "SHARD_WORKER_THRESHOLD = 4\n"] : [fixture, "changed\n"]
        File.write(File.join(directory, "test/subject_test.rb"), <<~RUBY)
          require "minitest/autorun"
          require_relative "../lib/subject"

          class SubjectTest < Minitest::Test
            def test_low
              return unless Subject.low?(5)

              require_relative "../.ripr/worker_support"
              File.binwrite(#{changed_path.dump}, #{changed_contents.dump}) if File.file?(#{trigger.dump})
              assert_equal 4, SHARD_WORKER_THRESHOLD
            end
          end
        RUBY
        commit(directory)
        command(directory, "shard-plan", "1", "--jobs", "1")
        command(directory, "--shard", "1/1", "--jobs", "1", "--reporter", "agent")
        fragment = File.join(directory, ".ripr/report/shard.json")
        previous = File.binread(fragment)
        expect(JSON.parse(previous).fetch("worker_load_inputs")).to have_key(File.realpath(support))

        File.write(trigger, "rewrite\n")
        output, error = command(directory, "--shard", "1/1", "--jobs", "1", "--reporter", "agent", exit_code: 1)

        expect(error).to include(diagnostic)
        expect(output).to be_empty
        expect(File.binread(changed_path)).to eq(changed_contents)
        expect(File.binread(fragment)).to eq(previous)
      end
    end
  end

  it "assigns the longest candidate first and resolves equal weights deterministically" do
    costs = { "zero-b" => 0, "slow" => 9, "equal-b" => 4, "medium" => 7, "equal-a" => 4, "zero-a" => 0 }
    shards = Ripr::Engine::ShardPlan.assign(costs, 2)
    expect(shards).to eq([%w[slow equal-b], %w[medium equal-a zero-a zero-b]])
    expect(shards.map { |ids| ids.sum { |id| costs.fetch(id) } }).to eq([13, 11])
    expect(Ripr::Engine::ShardPlan.assign(costs.to_a.reverse.to_h, 2)).to eq(shards)
  end

  it "reuses the same plan when the available memory changes the automatic worker limit" do
    with_project do |directory|
      FileUtils.mkdir_p(File.join(directory, ".ripr"))
      helper = File.join(directory, ".ripr/worker-limit.rb")
      worker_memory = File.expand_path("../lib/ripr/engine/worker_memory", __dir__)
      File.write(helper, <<~RUBY)
        require "etc"
        require #{worker_memory.dump}
        Etc.define_singleton_method(:nprocessors) { 4 }
        Ripr::Engine::WorkerMemory.define_singleton_method(:limit) { File.exist?(".ripr/limited") ? 1 : 2 }
      RUBY
      env = { "RUBYOPT" => "#{ENV.fetch('RUBYOPT', '')} -r#{File.realpath(helper)}" }
      command(directory, "shard-plan", "2", "--jobs", "auto", env:)
      File.write(File.join(directory, ".ripr/limited"), "")
      output, = command(directory, "--shard", "1/2", "--jobs", "auto", "--reporter", "agent", env:)
      expect(JSON.parse(output).dig("run", "metrics", "baseline_tests_run")).to eq(0)
    end
  end

  it "rejects incompatible baseline options while planning or running a shard" do
    with_project do |directory|
      options = [%w[--dry-run], %w[--reach-map previous.json], %w[--baseline-runs 2]]
      commands = [%w[shard-plan 2], %w[--shard 1/2]]
      commands.product(options).each do |arguments, flags|
        _, error = command(directory, *arguments, *flags, exit_code: 1)
        expect(error).to include("sharding requires one full baseline")
      end
      expect(File).not_to exist(File.join(directory, ".ripr/shard-plan.json"))
      expect(File).not_to exist(File.join(directory, ".ripr/report/shard.json"))
    end
  end

  it "emits an empty fragment without booting when the diff has no mutations" do
    with_project do |directory|
      File.open(File.join(directory, "lib/subject.rb"), "a") do |file|
        file.puts("BOUNDARY = 20 >= 18", 'raise "empty shard loaded the application"')
      end
      commit(directory)
      flags = %w[--since HEAD --shard-plan .ripr/empty.json]
      command(directory, "shard-plan", "2", *flags)
      plan = json(directory, ".ripr/empty.json")
      expect(plan.fetch("shards")).to eq([[], []])
      expect(plan.fetch("cache")).to be_nil
      expect(plan.dig("report", "run", "metrics", "baseline_tests_run")).to eq(0)
      expect(plan.dig("report", "static")).to be_positive

      output, = command(directory, "--shard", "2/2", *flags, "--reporter", "agent")
      expect(JSON.parse(output).fetch("summary")).to include("static" => 0, "killed" => 0, "survived" => 0)
      fragment = File.join(directory, ".ripr/report/shard.json")
      previous = File.binread(fragment)
      expect(JSON.parse(previous).fetch("results")).to be_empty

      invalid_baseline = plan.fetch("baseline").merge("success" => false)
      invalid_plans = [
        [plan.merge("baseline" => invalid_baseline), "shard plan has an invalid empty baseline"],
        [plan.merge("cache" => {}), "shard plan has an invalid empty baseline"],
        [plan.except("cache"), "shard plan has an invalid empty baseline"],
        [plan.merge("shards" => [[], ["unexpected-mutation"]]), "shard plan does not match the selected mutations"]
      ]
      invalid_plans.each do |invalid, message|
        File.write(File.join(directory, ".ripr/empty.json"), JSON.generate(invalid))
        _, error = command(directory, "--shard", "2/2", *flags, exit_code: 1)
        expect(error).to include(message)
        expect(File.binread(fragment)).to eq(previous)
      end
      expect(File).not_to exist(File.join(directory, ".ripr/snapshot.json"))
    end
  end

  it "applies the configured RSpec random seed only to repeated and shared baselines" do
    spec = <<~SOURCE
      require_relative "../lib/subject"

      $ripr_fixture_seed = nil
      module Kernel
        alias_method :ripr_fixture_original_srand, :srand
        def srand(*args)
          if caller_locations(1, 1).first.path.end_with?("/lib/ripr/integration/rspec.rb")
            $ripr_fixture_seed = args.first
          end
          ripr_fixture_original_srand(*args)
        end
      end

      RSpec.describe Subject do
        it "uses the expected random seed" do
          if ENV["RIPR_FIXTURE_SEED"]
            expect($ripr_fixture_seed).to eq(Integer(ENV.fetch("RIPR_FIXTURE_SEED")))
          else
            expect($ripr_fixture_seed).to be_nil
          end
          expect(Subject.low?(5)).to be(false)
        end
      end
    SOURCE
    with_project(spec_source: spec) do |directory|
      command(directory, "--full", "--seed", "-42")
      env = { "RIPR_FIXTURE_SEED" => "-42" }
      command(directory, "--full", "--baseline-runs", "2", "--seed", "-42", env:)
      command(directory, "shard-plan", "2", "--seed", "-42", env:)
    end
  end

  it "retains RSpec pending outcomes while requiring every runnable test in the baseline" do
    spec = <<~SOURCE
      require_relative "../lib/subject"

      RSpec.describe Subject do
        it("checks low") { expect(Subject.low?(5)).to be(false) }
        xit("checks high") { expect(Subject.high?(10)).to be(false) }
      end
    SOURCE
    with_project(spec_source: spec) do |directory|
      command(directory, "shard-plan", "2")
      plan = json(directory, ".ripr/shard-plan.json")
      expect(plan.dig("baseline", "outcomes").values).to contain_exactly("passed", "pending")
      command(directory, "--shard", "1/2", "--reporter", "agent")
    end
  end

  it "ignores the listed environment variables from the plan to the run after the merge" do
    with_project do |directory|
      File.write(File.join(directory, ".ripr.yml"), "ignore_env: [LABEL]\n")
      git(directory, "add", ".ripr.yml")
      commit(directory)
      command(directory, "shard-plan", "2", env: { "LABEL" => "plan" })
      %w[1 2].each do |index|
        command(directory, "--shard", "#{index}/2", "--report-dir", ".ripr/shard-#{index}", env: { "LABEL" => index })
      end
      command(directory, "merge", ".ripr/shard-1/shard.json", ".ripr/shard-2/shard.json", env: { "LABEL" => "merge" })
      output, error = command(directory, "--reporter", "agent", env: { "LABEL" => "after" })
      expect(JSON.parse(output).dig("run", "metrics", "reused")).to be_positive, error

      _, error = command(directory, "--shard", "1/2", env: { "OTHER" => "1" }, exit_code: 1)
      expect(error).to include("shard plan does not match")
    end
  end

  it "preserves the existing merge when external RSpec options change after sharding" do
    spec = <<~RUBY
      require_relative "../lib/subject"

      RSpec.describe Subject do
        it("checks low", :low) { expect(Subject.low?(5)).to be(false) }
        it("checks high", :high) { expect(Subject.high?(10)).to be(false) }
      end
    RUBY
    Dir.mktmpdir("ripr-rspec-options") do |config|
      options = File.join(config, "rspec/options")
      FileUtils.mkdir_p(File.dirname(options))
      File.write(options, "--tag low\n")
      env = { "XDG_CONFIG_HOME" => config }

      with_project(spec_source: spec) do |directory|
        command(directory, "shard-plan", "1", env:)
        expect(json(directory, ".ripr/shard-plan.json").dig("baseline", "tests").size).to eq(1)
        command(directory, "--shard", "1/1", env:)
        merge = %w[merge .ripr/report/shard.json --reporter json --report-dir .ripr/merged]
        command(directory, *merge, env:)
        outputs = %w[.ripr/merged/mutation.json .ripr/snapshot.json].map { |path| File.join(directory, path) }
        previous = outputs.map { |path| File.binread(path) }

        File.write(options, "--tag high\n")
        _, error = command(directory, *merge, env:, exit_code: 1)
        expect(error).to include("shard plan external settings have changed")
        expect(outputs.map { |path| File.binread(path) }).to eq(previous)
      end
    end
  end

  it "rejects a changed runtime environment and missing plan" do
    with_project do |directory|
      _, error = command(directory, "--shard", "1/2", exit_code: 1)
      expect(error).to include("shard plan")
      command(directory, "shard-plan", "2")
      _, error = command(directory, "--shard", "1/2", env: { "RIPR_FIXTURE_CHANGED" => "1" }, exit_code: 1)
      expect(error).to include("shard plan").and include("match")
      expect(File.exist?(File.join(directory, ".ripr/report/shard.json"))).to be(false)
    end
  end

  it "validates shard counts and one-based slice coordinates" do
    with_project do |directory|
      %w[0 1025].each do |count|
        _, error = command(directory, "shard-plan", count, exit_code: 1)
        expect(error).to include("shard count must be between 1 and 1024")
      end

      command(directory, "shard-plan", "1024")
      expect(json(directory, ".ripr/shard-plan.json").fetch("shards").size).to eq(1024)

      ["", "1/1024/"].each do |slice|
        _, error = command(directory, "--shard", slice, exit_code: 1)
        expect(error).to include("--shard requires INDEX/TOTAL")
      end
      _, error = command(directory, "--shard", "1025/1024", exit_code: 1)
      expect(error).to include("shard index cannot exceed the shard count")
      expect(File.exist?(File.join(directory, ".ripr/report/shard.json"))).to be(false)
    end
  end

  it "includes formerly reached mutations after a test-only diff" do
    with_project do |directory|
      before = git(directory, "rev-parse", "HEAD")
      path = File.join(directory, "test/subject_test.rb")
      File.write(path, File.read(path).sub("assert_equal false, Subject.low?(5)", "assert true"))
      commit(directory)

      command(directory, "shard-plan", "1", "--since", before, "--include-tests-diff")
      command(directory, "--shard", "1/1", "--since", before, "--include-tests-diff")
      results = json(directory, ".ripr/report/shard.json").fetch("results")
      expect(results).to include(a_hash_including("subject" => "Subject.low?", "status" => "not_reached"))
    end
  end

  it "rejects duplicated IDs, malformed baseline observations, or a new HEAD" do
    with_project do |directory|
      command(directory, "shard-plan", "2")
      path = File.join(directory, ".ripr/shard-plan.json")
      original = File.binread(path)
      plan = JSON.parse(original)
      ids = plan.fetch("shards")
      ids.last << ids.first.first
      File.write(path, JSON.generate(plan))
      _, error = command(directory, "--shard", "1/2", exit_code: 1)
      expect(error).to include("invalid shard plan")

      plan = JSON.parse(original)
      baseline = plan.fetch("baseline")
      dropped = baseline.fetch("tests").keys.first
      baseline.fetch("tests").delete(dropped)
      baseline.fetch("probe").fetch("evaluations").delete(dropped)
      baseline.fetch("probe").values_at("reach", "infect").each { |entries| entries.each_value { |members| members.delete(dropped) } }
      File.write(path, JSON.generate(plan))
      _, error = command(directory, "--shard", "1/2", exit_code: 1)
      expect(error).to include("complete test outcomes")

      File.write(path, original)
      git(directory, "-c", "user.name=Ripr Test", "-c", "user.email=test@example.test", "commit", "--allow-empty", "-qm", "new revision")
      _, error = command(directory, "--shard", "1/2", exit_code: 1)
      expect(error).to include("does not match the checkout")
    end
  end

  it "rejects shard baselines with inconsistent test and probe evidence" do
    with_project do |directory|
      File.open(File.join(directory, "test/subject_test.rb"), "a") do |file|
        file.puts("Subject.low?(5)", "class SubjectTest; def test_pending = skip; end")
      end
      commit(directory)
      command(directory, "shard-plan", "2")
      path = File.join(directory, ".ripr/shard-plan.json")
      original = File.binread(path)
      low = "SubjectTest#test_low"
      high = "SubjectTest#test_high"
      invalid_observations = "invalid tests or probe observations"
      invalid_baselines = [
        ["invalid baseline or test hashes", ->(baseline) { baseline.fetch("test_hashes")["test/subject_test.rb"] = "0" * 64 }],
        ["requires complete test outcomes", ->(baseline) { baseline.fetch("outcomes")[low] = "failed" }],
        [invalid_observations, ->(baseline) { baseline.fetch("tests").fetch(low)["line"] += 1 }],
        [invalid_observations, ->(baseline) { baseline.dig("probe", "infect").values.find { |ids| ids.include?(low) } << high }],
        [invalid_observations, ->(baseline) { baseline.dig("probe", "load_reached").clear }]
      ]

      invalid_baselines.each do |message, change|
        plan = JSON.parse(original)
        change.call(plan.fetch("baseline"))
        File.write(path, JSON.generate(plan))
        _, error = command(directory, "--shard", "1/2", exit_code: 1)
        expect(error).to include(message)
      end
      expect(File.exist?(File.join(directory, ".ripr/report/shard.json"))).to be(false)
    end
  end

  it "rejects malformed plan buckets, invalid dependency paths, and mismatched mutations" do
    with_project do |directory|
      command(directory, "shard-plan", "2")
      path = File.join(directory, ".ripr/shard-plan.json")
      plan = JSON.parse(File.binread(path))
      invalid_buckets = [[], [plan.fetch("shards").first, plan.fetch("shards").last + [""]]]

      invalid_buckets.each do |buckets|
        File.write(path, JSON.generate(plan.merge("shards" => buckets)))
        _, error = command(directory, "--shard", "1/2", exit_code: 1)
        expect(error).to include("invalid shard plan")
      end

      identity = plan.fetch("identity")
      relative_input = { "lib/subject.rb" => Digest::SHA256.file(File.join(directory, "lib/subject.rb")).hexdigest }
      File.write(path, JSON.generate(plan.merge("identity" => identity.merge("test_load_inputs" => relative_input))))
      _, error = command(directory, "--shard", "1/2", exit_code: 1)
      expect(error).to include("shard plan has invalid test load inputs")

      File.write(path, JSON.generate(plan.merge("identity" => identity.merge("mutation_fingerprints" => {}))))
      _, error = command(directory, "--shard", "1/2", exit_code: 1)
      expect(error).to include("shard plan does not match the selected mutations")
      expect(File.exist?(File.join(directory, ".ripr/report/shard.json"))).to be(false)
    end
  end

  it "runs the tests that read an ignored file again in each shard" do
    with_project do |directory|
      FileUtils.mkdir_p(File.join(directory, ".ripr"))
      File.write(File.join(directory, ".ripr/dependency"), "5")
      File.open(File.join(directory, "test/subject_test.rb"), "a") do |file|
        file.write(<<~SOURCE)
          class SubjectTest
            def test_hidden_input
              value = File.read(".ripr/dependency").to_i
              refute_equal 7, value
              assert_equal false, value < 5 ? Subject.high?(value) : Subject.low?(value)
            end
          end
        SOURCE
      end
      commit(directory)
      command(directory, "shard-plan", "2")
      expect(json(directory, ".ripr/shard-plan.json").dig("identity", "opaque_replay", "tests")).to eq(["SubjectTest#test_hidden_input"])
      command(directory, "--shard", "1/2", "--report-dir", ".ripr/shard-1")
      command(directory, "--shard", "2/2", "--report-dir", ".ripr/shard-2")
      merged, = command(directory, "merge", ".ripr/shard-1/shard.json", ".ripr/shard-2/shard.json", "--reporter", "agent")
      full, = command(directory, "--full", "--reporter", "agent")
      statuses = [merged, full].map { |report| JSON.parse(report).fetch("summary").slice("killed", "survived", "no_coverage", "error") }
      expect(statuses.uniq.length).to eq(1)
      expect(statuses.first.fetch("killed")).to be_positive

      File.write(File.join(directory, ".ripr/dependency"), "3")
      _, error = command(directory, "--shard", "1/2", exit_code: 1)
      expect(error).to match(/shard plan does not match these tests, .+ in this job: SubjectTest#test_hidden_input$/)

      File.write(File.join(directory, ".ripr/dependency"), "7")
      _, error = command(directory, "--shard", "1/2", exit_code: 4)
      expect(error).to include("baseline failed: SubjectTest#test_hidden_input")
    end
  end

  it "declines to publish a plan when test loading reads opaque file metadata" do
    with_project do |directory|
      File.open(File.join(directory, "test/subject_test.rb"), "a") { |file| file.puts("File.stat(__FILE__)") }
      commit(directory)

      _, error = command(directory, "shard-plan", "2", exit_code: 1)
      expect(error).to match(%r{shard plan cannot verify boot or test loading: File\.stat at test/subject_test\.rb:\d+$})
      expect(File.exist?(File.join(directory, ".ripr/shard-plan.json"))).to be(false)
    end
  end

  it "plans shards when test loading reads a fixture and makes a temporary directory" do
    with_project do |directory|
      FileUtils.mkdir_p(File.join(directory, "test/fixtures"))
      File.write(File.join(directory, "test/fixtures/values.yml"), "low: 5\n")
      test = File.join(directory, "test/subject_test.rb")
      load = <<~RUBY
        require "tmpdir"
        require "yaml"
        VALUES = YAML.load_file(File.expand_path("fixtures/values.yml", __dir__))
        WORK = Dir.mktmpdir
        Minitest.after_run { FileUtils.remove_entry(WORK) }
      RUBY
      File.write(test, File.read(test).sub("\nclass", "\n#{load}\nclass").sub("low?(5)", 'low?(VALUES.fetch("low"))'))
      commit(directory)
      command(directory, "shard-plan", "2")
      expect(json(directory, ".ripr/shard-plan.json").dig("identity", "opaque_replay", "tests")).to be_empty
      command(directory, "--shard", "1/2")

      File.write(File.join(directory, "test/fixtures/values.yml"), "low: 6\n")
      commit(directory)
      _, error = command(directory, "--shard", "1/2", exit_code: 1)
      expect(error).to include("shard plan does not match")

      File.write(test, File.read(test).sub("YAML.load_file(", "File.open(").sub("__dir__))", "__dir__), 'r+') { |file| file }"))
      commit(directory)
      _, error = command(directory, "shard-plan", "2", exit_code: 1)
      expect(error).to match(%r{cannot verify boot or test loading: File\.open at test/subject_test\.rb:\d+$})
    end
  end

  it "compares the files that Dir.glob gives to a block during test loading" do
    with_project do |directory|
      FileUtils.mkdir_p([File.join(directory, "test/support"), File.join(directory, "data")])
      File.write(File.join(directory, ".git/info/exclude"), "data/\n")
      File.write(File.join(directory, "data/one.txt"), "")
      File.write(File.join(directory, "test/support/helper.rb"), "LOW = 5\n")
      test = File.join(directory, "test/subject_test.rb")
      load = <<~RUBY
        Dir.glob("support/**/*.rb", base: __dir__) { |path| require_relative path }
        Dir.glob("data/*") { |path| path }
      RUBY
      File.write(test, File.read(test).sub("\nclass", "\n#{load}\nclass").sub("low?(5)", "low?(LOW)"))
      commit(directory)
      command(directory, "shard-plan", "2")
      command(directory, "--shard", "1/2")

      File.write(File.join(directory, "data/two.txt"), "")
      _, error = command(directory, "--shard", "1/2", exit_code: 1)
      expect(error).to include("shard plan does not match loaded tests")
    end
  end

  it "plans and runs shards when the tests write an ignored log" do
    with_project do |directory|
      FileUtils.mkdir_p(File.join(directory, "test/log"))
      File.write(File.join(directory, ".git/info/exclude"), "log/\n")
      test = File.join(directory, "test/subject_test.rb")
      setup = "def setup = File.write('test/log/test.log', rand.to_s, mode: 'a')"
      File.write(test, File.read(test).sub("< Minitest::Test\n", "\\0  #{setup}\n"))
      commit(directory)
      command(directory, "shard-plan", "2")
      command(directory, "--shard", "1/2")
      expect(File.size(File.join(directory, "test/log/test.log"))).to be_positive
      command(directory, "--shard", "2/2")
      command(directory, "reach-map")
    end
  end

  it "leaves reserved outputs and existing non-plan files intact" do
    with_project do |directory|
      source = File.join(directory, "lib/subject.rb")
      before = File.binread(source)
      _, error = command(directory, "shard-plan", "2", "--shard-plan", "lib/subject.rb", exit_code: 1)
      expect(error).to include("existing non-plan file")
      expect(File.binread(source)).to eq(before)

      _, error = command(directory, "shard-plan", "2", "--report-dir", ".ripr/worker", "--shard-plan", ".ripr/worker/profile.json",
                         exit_code: 1)
      expect(error).to include("cannot replace a report or the ordinary snapshot")
    end
  end

  {
    boot: "loaded tests, boot inputs, or database",
    baseline: "dependencies loaded by the baseline"
  }.each do |phase, message|
    it "rejects changed Ruby dependencies loaded during #{phase}" do
      with_project do |directory|
        FileUtils.mkdir_p(File.join(directory, ".ripr"))
        dependency = File.join(directory, ".ripr/support.rb")
        File.write(dependency, "SHARD_TEST_DEPENDENCY = 5\n")
        line = 'require_relative "../.ripr/support"'
        helpers = phase == :boot ? line : "    #{line}"
        File.write(File.join(directory, "test/subject_test.rb"), <<~SOURCE)
          require "minitest/autorun"
          require_relative "../lib/subject"
          #{helpers if phase == :boot}

          class SubjectTest < Minitest::Test
            def test_low
              #{helpers if phase == :baseline}
              assert_equal false, Subject.low?(SHARD_TEST_DEPENDENCY)
            end
          end
        SOURCE
        commit(directory)
        command(directory, "shard-plan", "2")
        File.write(dependency, "SHARD_TEST_DEPENDENCY = 9\n")
        _, error = command(directory, "--shard", "1/2", exit_code: 1)
        expect(error).to include(message)
      end
    end
  end

  it "preserves a shard plan when a baseline dependency changes before publication" do
    with_project do |directory|
      FileUtils.mkdir_p(File.join(directory, ".ripr"))
      dependency = File.join(directory, ".ripr/support.rb")
      before = "SHARD_TEST_DEPENDENCY = 5\n"
      after = "SHARD_TEST_DEPENDENCY = 4\n"
      File.write(dependency, before)
      test = File.join(directory, "test/subject_test.rb")
      File.write(test, File.read(test).sub("assert_equal false, Subject.low?(5)", <<~RUBY.chomp))
        require_relative "../.ripr/support"
        assert_equal false, Subject.low?(SHARD_TEST_DEPENDENCY)
      RUBY
      commit(directory)
      command(directory, "shard-plan", "2")
      plan_path = File.join(directory, ".ripr/shard-plan.json")
      plan = File.binread(plan_path)
      expect(JSON.parse(plan).dig("identity", "test_load_inputs").keys).to include(File.realpath(dependency))

      Dir.mktmpdir("ripr-shard-edit") do |temporary|
        hook = File.join(temporary, "edit.rb")
        engine = File.expand_path("../lib/ripr/engine", __dir__)
        stages = {
          "Ripr::Engine::Child.method(:call)" => "dependencies loaded by the baseline",
          "Ripr::Engine::ShardPlan.instance_method(:validate_test_load_inputs!)" => "project inputs changed while preparing the shard plan"
        }
        stages.each do |target, diagnostic|
          File.write(dependency, before)
          File.write(hook, <<~RUBY)
            require #{File.join(engine, 'child').dump}
            require #{File.join(engine, 'shard_plan').dump}
            TracePoint.new(:return) { File.write(#{dependency.dump}, #{after.dump}) }.enable(target: #{target})
          RUBY
          env = { "RUBYOPT" => "#{ENV.fetch('RUBYOPT', '')} -r#{hook}" }
          _, error = command(directory, "shard-plan", "2", env:, exit_code: 1)
          expect(error).to include(diagnostic)
          expect(File.binread(dependency)).to eq(after)
          expect(File.binread(plan_path)).to eq(plan)
        end
      end
    end
  end

  it "rejects a shard plan after a required symlink resolves to an identical file in a different directory" do
    with_project do |directory|
      support = File.join(directory, ".ripr")
      { "original" => 6, "updated" => 5 }.each do |name, threshold|
        folder = File.join(support, name)
        FileUtils.mkdir_p(folder)
        File.write(File.join(folder, "helper.rb"), "require_relative 'threshold'\n")
        File.write(File.join(folder, "threshold.rb"), "SHARD_TEST_DEPENDENCY = #{threshold}\n")
      end
      link = File.join(support, "helper.rb")
      File.symlink("original/helper.rb", link)
      test = File.join(directory, "test/subject_test.rb")
      replacement = "require_relative '../.ripr/helper'\n    assert_equal false, Subject.low?(SHARD_TEST_DEPENDENCY)"
      File.write(test, File.read(test).sub("assert_equal false, Subject.low?(5)", replacement))
      File.write(File.join(directory, ".rspec"), "# Project options\n")
      git(directory, "add", ".rspec")
      commit(directory)
      command(directory, "shard-plan", "1")
      command(directory, "--shard", "1/1", "--report-dir", ".ripr/before")
      fragment = ".ripr/before/shard.json"
      command(directory, "merge", fragment)
      output, = command(directory, "--reporter", "agent")
      expect(JSON.parse(output).dig("run", "metrics")).to include("baseline_tests_run" => 0, "reused" => 3)
      snapshot = File.binread(File.join(directory, ".ripr/snapshot.json"))

      FileUtils.ln_sf("updated/helper.rb", link)
      _, error = command(directory, "--shard", "1/1", "--report-dir", ".ripr/after", exit_code: 1)
      expect(error).to include("dependencies loaded by the baseline")
      expect(File).not_to exist(File.join(directory, ".ripr/after/shard.json"))
      _, error = command(directory, "merge", fragment, exit_code: 1)
      expect(error).to include("shard plan test, Ruby, or boot inputs have changed")
      expect(File.binread(File.join(directory, ".ripr/snapshot.json"))).to eq(snapshot)
    end
  end

  %i[setup baseline].each do |phase|
    it "rejects a Ruby dependency rewritten after loading during #{phase}" do
      with_project do |directory|
        FileUtils.mkdir_p(File.join(directory, ".ripr"))
        dependency = File.join(directory, ".ripr/support.rb")
        File.write(dependency, "SHARD_TEST_DEPENDENCY = 6\n")
        require_line = 'require_relative "../.ripr/support"'
        test = File.realpath(File.join(directory, "test/subject_test.rb"))
        source = File.read(test).sub("Subject.low?(5)", "Subject.low?(SHARD_TEST_DEPENDENCY)")
        source = if phase == :setup
                   source.sub('require_relative "../lib/subject"', "\\0\n#{require_line}")
                 else
                   source.sub("def test_low\n", "\\0    #{require_line}\n")
                 end
        File.write(test, source)
        commit(directory)
        command(directory, "shard-plan", "2")
        plan_path = File.join(directory, ".ripr/shard-plan.json")
        previous = File.binread(plan_path)

        Dir.mktmpdir("ripr-shard-rewrite") do |temporary|
          hook = File.join(temporary, "edit.rb")
          watch = if phase == :setup
                    "TracePoint.new(:end) { |event| edit.call if event.path == #{test.dump} }.enable"
                  else
                    <<~RUBY
                      require "minitest"
                      TracePoint.new(:return) do |event|
                        edit.call if event.self.name == "test_low"
                      end.enable(target: Minitest::Test.instance_method(:run))
                    RUBY
                  end
          File.write(hook, <<~RUBY)
            edit = -> { File.binwrite(#{dependency.dump}, "SHARD_TEST_DEPENDENCY = 5\\n") }
            #{watch}
          RUBY
          env = { "RUBYOPT" => "#{ENV.fetch('RUBYOPT', '')} -r#{hook}" }
          exit_code = phase == :setup ? 1 : 4
          _, error = command(directory, "shard-plan", "2", env:, exit_code:)
          expect(error).to include("Ruby dependencies changed during #{phase}: .ripr/support.rb\n")
          expect(File.read(dependency)).to eq("SHARD_TEST_DEPENDENCY = 5\n")
          expect(File.binread(plan_path)).to eq(previous)
        end
      end
    end
  end

  it "accepts tests that write temporary Ruby files and load them" do
    with_project do |directory|
      Dir.mktmpdir("ripr-shard-outside") do |outside|
        File.write(File.join(directory, "test/loader_test.rb"), <<~RUBY)
          require "minitest/autorun"
          require "tmpdir"
          class LoaderTest < Minitest::Test
            def make(path)
              File.write(path, "MADE = 1 unless defined?(MADE)\n")
              require path
            end

            def test_deleted = Dir.mktmpdir { |directory| assert make(File.join(directory, "made.rb")) }
            def test_kept = assert(make(File.join(#{outside.dump}, "made-\#{Process.pid}.rb")))
          end
        RUBY
        commit(directory)
        command(directory, "shard-plan", "2")
        fragments = [1, 2].map do |index|
          command(directory, "--shard", "#{index}/2", "--report-dir", ".ripr/#{index}")
          ".ripr/#{index}/shard.json"
        end
        output, = command(directory, "merge", *fragments, "--reporter", "agent")
        expect(JSON.parse(output).fetch("summary")).to include("error" => 0, "killed" => be_positive)

        _, error, status = Open3.capture3(RbConfig.ruby, executable, "reach-map", chdir: directory)
        expect(status).to be_success, error
        expect(json(directory, ".ripr/reach-map.json").fetch("external_features")).to be_a(Hash)
      end
    end
  end

  it "rejects a changed preloaded Ruby dependency" do
    with_project do |directory|
      FileUtils.mkdir_p(File.join(directory, ".ripr"))
      dependency = File.join(directory, ".ripr/preload.rb")
      File.write(dependency, "SHARD_PRELOADED = 1\n")
      env = { "RUBYOPT" => "#{ENV.fetch('RUBYOPT', '')} -r#{File.realpath(dependency)}" }
      command(directory, "shard-plan", "2", env:)
      File.write(dependency, "SHARD_PRELOADED = 2\n")
      _, error = command(directory, "--shard", "1/2", env:, exit_code: 1)
      expect(error).to include("does not match the checkout, runtime")
    end
  end
end
