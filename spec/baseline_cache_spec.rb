# frozen_string_literal: true

require "ripr/engine/baseline_cache"

RSpec.describe Ripr::Engine::BaselineCache do
  let(:tests) do
    [{ "id" => "a", "file" => "spec/a_spec.rb", "line" => 3, "duration_ms" => 0 },
     { "id" => "b", "file" => "spec/b_spec.rb", "line" => 5, "duration_ms" => 2 }]
  end
  let(:hashes) { { "spec/a_spec.rb" => "a1", "spec/b_spec.rb" => "b1" } }
  let(:previous) do
    { "success" => true, "env_hash" => "environment", "source_hash" => "source", "test_hashes" => hashes,
      "tests" => tests.to_h { |test| [test.fetch("id"), test] },
      "probe" => { "reach" => { "a" => ["a"], "shared" => %w[a b], "b" => ["b"] },
                   "infect" => { "mutant" => %w[a b] },
                   "samples" => { "a" => [[true, false], [nil, 0], ["x", 2]], "shared" => [[1, 2]], "b" => [[3, 4]] },
                   "evaluations" => { "a" => 5, "b" => 9 }, "load_reached" => [] } }
  end

  def cache(snapshot = previous, **options)
    described_class.new(snapshot, env_hash: "environment", source_hash: "source", test_hashes: hashes, tests: tests, **options)
  end

  it "reuses valid zero-duration tests and all three scalar observation samples" do
    baseline = cache

    expect(baseline.test_ids).to eq([])
    expect(baseline.reused_count).to eq(2)
    expect(baseline.combine(nil)).to eq(previous.merge("failures" => []))
  end

  it "prunes changed tests and their samples while combining fresh reach and infection evidence" do
    changed_hashes = hashes.merge("spec/b_spec.rb" => "b2")
    baseline = cache(test_hashes: changed_hashes)
    updated = tests.last.merge("duration_ms" => 7)
    fresh = { "tests" => { "b" => updated },
              "probe" => { "reach" => { "a" => ["b"] }, "infect" => { "mutant" => ["b"] },
                           "samples" => { "a" => [[false, true], [true, false]] },
                           "evaluations" => { "b" => 2 }, "load_reached" => ["fresh"] } }

    expect(baseline.test_ids).to eq(["b"])
    expect(baseline.reused_count).to eq(1)
    expect(baseline.combine(fresh, load_reached: ["current"])).to eq(
      "success" => true, "failures" => [], "tests" => { "a" => tests.first, "b" => updated },
      "probe" => { "reach" => { "a" => %w[a b], "shared" => ["a"] }, "infect" => { "mutant" => %w[a b] },
                   "samples" => { "a" => [[true, false], [nil, 0], ["x", 2]] }, "evaluations" => { "a" => 5, "b" => 2 },
                   "load_reached" => %w[fresh current], "load_only" => ["current"] },
      "env_hash" => "environment", "source_hash" => "source", "test_hashes" => changed_hashes
    )
  end

  it "keeps sites apart that also ran outside the tests after loading" do
    fresh = { "tests" => tests.to_h { |test| [test.fetch("id"), test] },
              "probe" => previous.fetch("probe").merge("load_reached" => ["both"]) }
    combined = cache(full: true).combine(fresh, load_reached: %w[both loaded])
    expect(combined.fetch("probe")).to include("load_reached" => %w[both loaded], "load_only" => ["loaded"])

    reused = cache(combined).combine(nil, load_reached: %w[both loaded])
    expect(reused.fetch("probe")).to include("load_reached" => %w[both loaded], "load_only" => ["loaded"])

    combined.fetch("probe")["load_only"] = nil
    expect(cache(combined).reused_count).to eq(0)
  end

  it "keeps sites that ran outside the tests, without their samples, when a test changes" do
    previous.fetch("probe").merge!("load_reached" => %w[a loaded], "load_only" => ["loaded"])

    expect(cache.combine(nil, load_reached: %w[loaded current]).fetch("probe"))
      .to include("load_reached" => %w[a loaded current], "load_only" => %w[loaded current], "samples" => include("a"))
    baseline = cache(test_hashes: hashes.merge("spec/b_spec.rb" => "b2"))
    expect(baseline.test_ids).to eq(["b"])
    fresh = { "tests" => { "b" => tests.last }, "probe" => Ripr::Probe.empty_snapshot }
    probe = baseline.combine(fresh, load_reached: ["current"]).fetch("probe")
    expect(probe).to include("load_reached" => %w[a current], "load_only" => ["current"])
    expect(probe.fetch("samples")).to be_empty
  end

  it "retains exact String evidence only for displayed pairs after partial reuse" do
    probe = previous.fetch("probe")
    probe["samples"] = { "a" => [%w[a a], %w[b b]], "shared" => [%w[old old]] }
    probe["string_samples"] = probe.fetch("samples").transform_values(&:dup)
    baseline = cache(test_hashes: hashes.merge("spec/b_spec.rb" => "b2"))
    fresh = { "tests" => { "b" => tests.last },
              "probe" => { "reach" => { "a" => ["b"], "shared" => ["b"] }, "infect" => {},
                           "samples" => { "a" => [%w[b b], %w[c c], %w[d d]], "shared" => [%w[old old], %w[new new]] },
                           "string_samples" => { "a" => [%w[b b], %w[c c], %w[d d]], "shared" => [%w[new new]] },
                           "evaluations" => {}, "load_reached" => [] } }
    result = baseline.combine(fresh).fetch("probe")
    expect(result.fetch("samples")).to eq("a" => [%w[a a], %w[b b], %w[c c]], "shared" => [%w[old old], %w[new new]])
    expect(result.fetch("string_samples")).to eq("a" => [%w[a a], %w[b b], %w[c c]], "shared" => [%w[new new]])
    expect(Ripr::Value.string_samples?(result.fetch("string_samples"), result.fetch("samples"))).to be(true)
  end

  it "rejects malformed String evidence instead of treating legacy strings as proof" do
    probe = previous.fetch("probe")
    [nil, [], { "a" => [["x", 2]] }, { "a" => [%w[missing pair]] }, { "unknown" => [] }].each do |invalid|
      probe["string_samples"] = invalid
      expect(cache.test_ids).to be_nil
    end
  end

  it "requires a complete baseline when evaluation counts are missing or unusable" do
    [nil, [], { "a" => 0 }, { "a" => "5" }, { "unknown" => 5 }].each do |evaluations|
      previous.fetch("probe")["evaluations"] = evaluations
      expect(cache.test_ids).to be_nil
    end
  end

  it "requires a complete baseline when an observation contains more than three samples" do
    previous.fetch("probe").fetch("samples").fetch("a") << [4, 5]

    expect(cache.test_ids).to be_nil
    expect(cache.reused_count).to eq(0)
  end

  it "requires a complete baseline when cached load observations have invalid shapes" do
    [nil, {}, [1]].each do |load_reached|
      previous.fetch("probe")["load_reached"] = load_reached

      expect(cache.test_ids).to be_nil
      expect(cache.reused_count).to eq(0)
    end
  end
end
