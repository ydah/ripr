# frozen_string_literal: true

require "bundler"
require "fileutils"
require "json"
require "tmpdir"
require "prism"
require "ripr/config"
require "ripr/core/call_graph"
require "ripr/engine/result_cache"

RSpec.describe Ripr::Engine::ResultCache do
  let(:test) { { "id" => "BoundaryTest#test_adult", "file" => "boundary_test.rb", "line" => 3 } }
  let(:site) { "sample.rb::Sample#adult?::body::comparison" }
  let(:mutant) do
    { "id" => "boundary", "full_id" => "#{site}::>", "site" => site, "method_hash" => "adult-method" }
  end
  let(:result) do
    mutant.merge("status" => "killed", "killed_by" => test.fetch("id"), "covering_tests" => [test], "observed" => [[18, 18]])
  end
  let(:baseline) { { "tests" => { test.fetch("id") => test } } }
  let(:sources) { { "sample.rb" => "def adult?(age); age >= 18; end" } }

  around do |example|
    Dir.mktmpdir("ripr-result-cache") do |directory|
      Dir.chdir(directory) do
        File.write(test.fetch("file"), "class BoundaryTest; def test_adult; end; end\n")
        example.run
      end
    end
  end

  def cache(overrides = {}, method_hashes: { mutant.fetch("full_id") => mutant.fetch("method_hash") },
            framework: "minitest", environment_hash: nil, graph: nil, source_inputs: sources)
    config = Ripr::Config.load(overrides)
    described_class.new(config, sources: source_inputs,
                                test_files: [test.fetch("file")], framework: framework, method_hashes: method_hashes,
                                test_ids: [test.fetch("id")], probe_sites: [site], environment_hash: environment_hash,
                                graph: graph, load_dependencies: [])
  end

  def edit_snapshot
    data = JSON.parse(JSON.generate(Ripr::Snapshot.new.read))
    yield data
    Ripr::Snapshot.new.write(data)
  end

  def expect_option_file_to_invalidate_result(path)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "original\n")
    cache(framework: "rspec").write([result], baseline, {})
    expect(cache(framework: "rspec").result_for(mutant)).to include("reused" => true)

    File.write(path, "changed\n")
    expect(cache(framework: "rspec").result_for(mutant)).to be_nil, "expected a change to #{path} to invalidate the result"
  end

  it "does not count the files of Bundler as inputs if the other gems are in BUNDLE_PATH" do
    bundler = File.join(Gem.default_dir, "gems/bundler-0.0.0/lib/bundler/lockfile_generator.rb")
    allow(Gem).to receive(:path).and_return([File.expand_path("vendor/bundle")])
    allow(File).to receive(:realpath).and_call_original
    allow(File).to receive(:realpath).with(bundler).and_return(bundler)
    $LOADED_FEATURES << bundler

    expect(described_class.required_features("#{Dir.pwd}/")).not_to include(bundler)
  ensure
    $LOADED_FEATURES.delete(bundler)
  end

  it "invalidates RSpec results after project or user option files change" do
    user_dir = File.expand_path("user")
    config_dir = File.expand_path("xdg")
    allow(Dir).to receive(:home).and_return(user_dir)
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with("XDG_CONFIG_HOME", anything).and_return(config_dir)

    [".rspec", ".rspec-local", "Gemfile.lock", File.join(user_dir, ".rspec"), File.join(config_dir, "rspec", "options")].each do |path|
      expect_option_file_to_invalidate_result(path)
    end
  end

  it "invalidates RSpec results after options in the default configuration directory change" do
    config_dir = File.expand_path("user/.config")
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with("XDG_CONFIG_HOME", anything) { |_key, default| default }
    allow(File).to receive(:expand_path).and_call_original
    allow(File).to receive(:expand_path).with("~/.config").and_return(config_dir)

    expect_option_file_to_invalidate_result(File.join(config_dir, "rspec", "options"))
  end

  { "RIPR_LOADER" => "require", "SPEC_OPTS" => "--tag smoke" }.each do |name, value|
    it "invalidates results after #{name} changes" do
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with(name, nil).and_return(nil)
      cache.write([result], baseline, {})
      expect(cache.result_for(mutant)).to include("reused" => true)

      allow(ENV).to receive(:fetch).with(name, nil).and_return(value)
      expect(cache.result_for(mutant)).to be_nil
    end
  end

  it "allows reuse when Bundler is loaded without an active project bundle" do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("BUNDLE_GEMFILE").and_return(nil)
    allow(Bundler).to receive(:default_lockfile).and_raise(Bundler::GemfileNotFound)

    cache.write([result], baseline, {})
    expect(cache.result_for(mutant)).to include("reused" => true)
  end

  it "keeps the prior snapshot intact when repeating the baseline" do
    cache.write([result], baseline, {})
    prior = Ripr::Snapshot.new.read
    expect(cache.result_for(mutant)).to include("reused" => true)

    repeated = cache({ baseline_runs: 2 })
    expect(repeated.result_for(mutant)).to be_nil
    repeated.write([result], baseline, { "baseline_tests_run" => 2 })
    expect(Ripr::Snapshot.new.read).to eq(prior)
  end

  describe "reuse after an unrelated method changes" do
    let(:sources) { super().merge("independent.rb" => "def independent; 1; end") }
    let(:covered) { mutant.merge("covering_tests" => [test]) }
    let(:edited_sources) { sources.merge("independent.rb" => "def independent; 2; end") }
    let(:probe) do
      { "reach" => { site => [test.fetch("id")] }, "infect" => { mutant.fetch("id") => [test.fetch("id")] },
        "samples" => { site => [[18, 18]] }, "load_reached" => [] }
    end
    let(:original_graph) { Ripr::Core::CallGraph.new(sources) }
    let(:edited_graph) { Ripr::Core::CallGraph.new(edited_sources) }
    let(:survivor) do
      dependencies = original_graph.methods_at("sample.rb", 1, :adult?)
      result.merge("status" => "not_detected", "killed_by" => nil, "dependency_hashes" => original_graph.signature(dependencies))
    end

    def edited_cache
      cache(graph: edited_graph, source_inputs: edited_sources)
    end

    it "reuses an executed survivor when its trial dependencies and observations match" do
      original = cache(graph: original_graph)
      original.write([survivor], baseline.merge("probe" => probe), {})
      edited = edited_cache

      expect(edited.env_hash).not_to eq(original.env_hash)
      expect(edited.result_for(covered, probe: probe)).to include("status" => "not_detected", "reused" => true)
      different_samples = probe.merge("samples" => { site => [[19, 18]] })
      expect(edited.result_for(covered, probe: different_samples)).to be_nil
    end

    it "reruns a mutation when an edit also changes a test that reaches it or adds one" do
      cache(graph: original_graph).write([survivor], baseline.merge("probe" => probe), {})
      added = covered.merge("covering_tests" => [test, test.merge("id" => "BoundaryTest#test_new")])
      expect(edited_cache.result_for(added, probe: probe)).to be_nil
      File.write(test.fetch("file"), "class BoundaryTest; def test_adult = nil; end\n")
      expect(edited_cache.result_for(covered, probe: probe)).to be_nil
    end

    it "requires the original verdict and both mutation fingerprints to match the reuse rules" do
      original = cache(graph: original_graph)
      [
        { "status" => "not_infected" },
        { "full_id" => "#{site}::<" },
        { "method_hash" => "outdated-method" }
      ].each do |change|
        original.write([survivor], baseline.merge("probe" => probe), {})
        edit_snapshot { |data| data.fetch("mutants").fetch(mutant.fetch("full_id")).merge!(change) }

        expect(edited_cache.result_for(covered, probe: probe)).to be_nil, "unexpected cache hit after changing #{change.keys.first}"
      end
    end

    it "reruns a mutation reached while loading even when the observations would match" do
      load_probe = probe.merge("load_reached" => [site])
      cache(graph: original_graph).write([survivor], baseline.merge("probe" => load_probe), {})

      expect(cache(graph: original_graph).result_for(mutant, probe: load_probe)).to include("reused" => true)
      expect(edited_cache.result_for(covered, probe: load_probe)).to be_nil
    end
  end

  it "rejects merged results after a loaded input changes" do
    input = File.expand_path("boot-support.rb")
    File.write(input, "original\n")
    cache(environment_hash: "current").write([result], baseline, {})
    edit_snapshot do |snapshot|
      snapshot["shard_inputs"] = { "environment" => "current", "files" => {}, "features" => { input => Ripr::Snapshot.feature_fingerprint(input) } }
    end
    expect(cache(environment_hash: "current").result_for(mutant)).to include("reused" => true)

    File.write(input, "changed\n")
    expect(cache(environment_hash: "current").result_for(mutant)).to be_nil
  end

  it "recomputes results from snapshots that did not track files loaded during tests" do
    cache.write([result], baseline, {})
    expect(cache.result_for(mutant)).to include("reused" => true)

    edit_snapshot { |snapshot| snapshot.delete("test_load_inputs") }
    expect(cache.result_for(mutant)).to be_nil
  end

  it "keeps valid results from a previous partial run and writes covering test fingerprints" do
    second = result.merge("id" => "second", "full_id" => "#{site}::<", "status" => "not_infected")
    hashes = [mutant, second].to_h { |record| record.values_at("full_id", "method_hash") }
    cache({}, method_hashes: hashes).write([result, second], baseline, {})
    cache({}, method_hashes: hashes).write([second.merge("status" => "killed")], baseline, { "reused" => 1 })

    snapshot = Ripr::Snapshot.new.read
    expect(snapshot.fetch("mutants").keys).to contain_exactly(mutant.fetch("full_id"), second.fetch("full_id"))
    expect(cache({}, method_hashes: hashes).result_for(mutant)).to include(result.merge("reused" => true))
    stored = snapshot.fetch("mutants").fetch(second.fetch("full_id"))
    expect(stored.fetch("status")).to eq("killed")
    expect(stored.fetch("tests")).to eq(test.fetch("file") => Digest::SHA256.file(test.fetch("file")).hexdigest)
    expect(Time.iso8601(stored.fetch("recorded_at")).utc?).to be(true)
    expect(snapshot.fetch("source_hash")).to eq(cache.source_hash)
    expect(snapshot.fetch("metrics")).to eq("reused" => 1)
  end

  it "drops previous records whose method, environment, or evidence is no longer valid" do
    cache.write([result], baseline, {})
    original = Ripr::Snapshot.new.read
    changes = [
      { "method_hash" => "different-method" }, { "observed" => [1] },
      { "env_hash" => "different-environment", "reuse_hash" => "different-environment" }
    ]
    changes.each do |damage|
      Ripr::Snapshot.new.write(original)
      edit_snapshot { |data| data.fetch("mutants").fetch(mutant.fetch("full_id")).merge!(damage) }
      cache.write([], baseline, {})
      expect(Ripr::Snapshot.new.read.fetch("mutants")).to be_empty
    end
    Ripr::Snapshot.new.write(original)
    cache({}, method_hashes: {}).write([], baseline, {})
    expect(Ripr::Snapshot.new.read.fetch("mutants")).to be_empty
  end

  it "keeps records after an edit of a test and reuses those that only unchanged tests reach" do
    cache.write([result], baseline, {})
    edit_snapshot { |data| data.fetch("mutants").fetch(mutant.fetch("full_id"))["env_hash"] = "other-tests" }
    cache.write([], baseline, {})
    current = result.slice(*mutant.keys, "covering_tests")
    expect(cache.result_for(current)).to include("status" => "killed", "reused" => true)
    expect(cache.result_for(current.merge("covering_tests" => [test, test.merge("id" => "BoundaryTest#test_new")]))).to be_nil
    expect(cache.result_for(current.merge("load_reached" => true))).to be_nil

    File.write(test.fetch("file"), "class BoundaryTest; def test_adult = nil; end\n")
    expect(cache.result_for(current)).to be_nil
  end

  { verify_not_infected: "not_infected", verify_killed: "killed" }.each do |option, status|
    it "reruns #{status} records when #{option} is requested" do
      cache({ option => true }).write([result.merge("status" => status)], baseline, {})
      expect(cache({ option => true }).result_for(mutant)).to be_nil

      other_status = status == "killed" ? "not_infected" : "killed"
      cache({ option => true }).write([result.merge("status" => other_status)], baseline, {})
      expect(cache({ option => true }).result_for(mutant)).to include("status" => other_status, "reused" => true)
    end
  end

  it "reuses the maximum three observation pairs and rejects an oversized sample" do
    samples = [[true, false], [nil, "boundary"], [18, 18.5]]
    cache.write([result.merge("observed" => samples)], baseline, {})
    expect(cache.result_for(mutant)).to include("observed" => samples, "reused" => true)

    edit_snapshot { |data| data.fetch("mutants").fetch(mutant.fetch("full_id"))["observed"] << [19, 18] }
    expect(cache.result_for(mutant)).to be_nil
  end

  it "requires a valid propagation example before reusing not_revealed" do
    propagation = { "test_id" => test.fetch("id"), "call" => 1,
                    "original" => ["return", ["TrueClass", true]], "mutant" => ["return", ["FalseClass", false]] }
    cache.write([result.merge("status" => "not_revealed", "propagation" => propagation)], baseline, {})
    expect(cache.result_for(mutant)).to include("status" => "not_revealed", "propagation" => propagation)

    record = result.merge("status" => "not_revealed", "propagation" => propagation)
    invalid = [
      record.except("propagation"),
      record.merge("propagation" => []),
      record.merge("propagation" => propagation.merge("call" => 0)),
      record.merge("propagation" => propagation.merge("call" => "1")),
      record.merge("propagation" => propagation.merge("test_id" => "OtherTest#test_other")),
      record.merge("propagation" => propagation.merge("original" => propagation.fetch("mutant"))),
      record.merge("propagation" => propagation.merge("mutant" => ["return"])),
      record.merge("propagation" => propagation.merge("mutant" => ["return", ["NilClass"]])),
      record.merge("propagation" => propagation.merge("mutant" => ["raise", 1])),
      record.merge("propagation" => propagation.merge("mutant" => ["raise", ""])),
      record.merge("propagation" => propagation.merge("mutant" => ["unrecognized"])),
      record.merge("status" => "not_detected")
    ]
    aggregate_failures do
      invalid.each do |damaged|
        cache.write([damaged], baseline, {})
        expect(cache.result_for(mutant)).to be_nil
      end
    end
  end

  it "uses current branch guidance when reusing an older result" do
    guidance = { "expression" => "value", "patterns" => ["1"] }
    unreachable = result.merge("status" => "not_reached", "branch_condition" => guidance)
    cache.write([unreachable], baseline, {})
    saved = Ripr::Snapshot.new.read.fetch("mutants").fetch(mutant.fetch("full_id"))
    expect(saved).not_to have_key("branch_condition")

    edit_snapshot { |data| data.fetch("mutants").fetch(mutant.fetch("full_id"))["branch_condition"] = guidance }
    expect(cache.result_for(mutant)).not_to have_key("branch_condition")

    current = guidance.merge("patterns" => ["2"])
    expect(cache.result_for(mutant.merge("branch_condition" => current))).to include("reused" => true, "branch_condition" => current)
  end

  it "reuses diagnostic evidence for exceptions, implicit returns, and incomplete calls" do
    returned = ["return", ["TrueClass", true]]
    [
      [returned, %w[raise ArgumentError]],
      [%w[return_type Sample::Outcome], ["return", ["NilClass", nil]]],
      [returned, ["ambiguous_exit"]],
      [["not_called"], ["unknown"]]
    ].each do |original, changed|
      proof = { "test_id" => test.fetch("id"), "call" => 1, "original" => original, "mutant" => changed }
      cache.write([result.merge("status" => "not_revealed", "propagation" => proof)], baseline, {})
      expect(cache.result_for(mutant)).to include("status" => "not_revealed", "propagation" => proof, "reused" => true)
    end
  end

  it "uses kill history only while the killing test and its fingerprint still match" do
    cache.write([result], baseline, {})
    original = Ripr::Snapshot.new.read
    tests = baseline.fetch("tests")
    expect(cache.previous_killer(mutant, tests.keys, tests)).to eq(test.fetch("id"))

    damages = [
      ->(data) { data["baseline"] = nil },
      ->(data) { data["test_hashes"] = nil },
      ->(data) { data.fetch("baseline").fetch("tests")[test.fetch("id")] = nil },
      ->(data) { data.fetch("baseline").fetch("tests").fetch(test.fetch("id"))["line"] = 9 },
      ->(data) { data.fetch("test_hashes")[test.fetch("file")] = "old-fingerprint" },
      ->(data) { data.fetch("mutants").fetch(mutant.fetch("full_id"))["status"] = "not_detected" },
      ->(data) { data.fetch("mutants").fetch(mutant.fetch("full_id"))["full_id"] = "#{site}::<" },
      ->(data) { data.fetch("mutants").fetch(mutant.fetch("full_id")).fetch("tests")[test.fetch("file")] = "old-fingerprint" }
    ]
    damages.each do |damage|
      copy = JSON.parse(JSON.generate(original))
      damage.call(copy)
      Ripr::Snapshot.new.write(copy)
      expect(cache.previous_killer(mutant, tests.keys, tests)).to be_nil
    end
    Ripr::Snapshot.new.write(original)
    expect(cache.previous_killer(mutant, [], tests)).to be_nil
    expect(cache.previous_killer(mutant, tests.keys, {})).to be_nil
  end
end
