# frozen_string_literal: true

require "digest"
require "json"
require "tmpdir"
require "ripr/engine/shard_merge"

RSpec.describe Ripr::Engine::ShardMerge do
  let(:digest) { Digest::SHA256.hexdigest("plan") }
  let(:test_id) { "SampleTest#test_boundary" }
  let(:test) { { "file" => "test/sample_test.rb", "line" => 11, "duration_ms" => 3.2 } }

  def mutation(ast_path, status: "not_detected")
    site = "lib/sample.rb::Sample#boundary::#{ast_path}::comparison"
    full_id = "#{site}::>"
    location = { "file" => "lib/sample.rb", "line" => 4, "column" => 5, "end_line" => 4, "end_column" => 11 }
    { "id" => Digest::SHA256.hexdigest(full_id)[0, 10], "full_id" => full_id, "site" => site, "subject" => "Sample#boundary",
      "method_hash" => Digest::SHA256.hexdigest("method"), "operator" => "comparison", "original" => "x >= 4", "mutated" => "x > 4",
      "replacement" => ">", "mode" => "value", "status" => status, "location" => location,
      "covering_tests" => [test.merge("id" => test_id)], "observed" => [[4, 4]], "load_reached" => false }
  end

  def plan(*buckets)
    records = buckets.flatten(1)
    sites = records.map { |record| record.fetch("site") }
    reach = sites.to_h { |site| [site, [test_id]] }
    samples = sites.to_h { |site| [site, [[4, 4]]] }
    probe = { "reach" => reach, "samples" => samples, "load_reached" => [] }
    { "version" => 1, "shards" => buckets.map { |bucket| bucket.map { |record| record.fetch("full_id") } },
      "identity" => { "sources" => { "lib/sample.rb" => Digest::SHA256.hexdigest("source") },
                      "mutation_fingerprints" => records.to_h { |record| [record.fetch("full_id"), fingerprint(record)] } },
      "baseline" => { "tests" => { test_id => test }, "probe" => probe } }
  end

  def fingerprint(record)
    Ripr::Engine::ShardPlan.mutation_fingerprint(record)
  end

  def write_artifact(directory, index, total, records, name: "shard-#{index}.json", **overrides)
    document = { "version" => 1, "plan_digest" => digest, "index" => index, "total" => total,
                 "results" => records, "worker_load_inputs" => {} }
    path = File.join(directory, name)
    File.write(path, JSON.generate(document.merge(overrides.transform_keys(&:to_s))))
    path
  end

  it "returns all results in full ID order regardless of artifact order, including an empty shard" do
    first = mutation("a")
    second = mutation("b", status: "killed").merge("killed_by" => test_id)
    manifest = plan([second], [], [first])
    Dir.mktmpdir do |directory|
      paths = [write_artifact(directory, 3, 3, [first]), write_artifact(directory, 1, 3, [second]),
               write_artifact(directory, 2, 3, [])]

      expect(described_class.call(manifest, digest, paths)).to eq([first, second])
    end
  end

  it "requires a result artifact for every shard, including an empty shard" do
    first = mutation("a")
    Dir.mktmpdir do |directory|
      path = write_artifact(directory, 1, 2, [first])

      expect { described_class.call(plan([first], []), digest, [path]) }
        .to raise_error(ArgumentError, /missing shard results for 2/i)

      path = write_artifact(directory, 3, 3, [first])
      expect { described_class.call(plan([], [], [first]), digest, [path]) }
        .to raise_error(ArgumentError, "missing shard results for 1, 2")
    end
  end

  it "rejects duplicated shard indices without changing the inputs" do
    first = mutation("a")
    Dir.mktmpdir do |directory|
      paths = [write_artifact(directory, 1, 2, [first]), write_artifact(directory, 1, 2, [first], name: "retry.json")]
      bytes = paths.map { |path| File.binread(path) }

      expect { described_class.call(plan([first], []), digest, paths) }.to raise_error(ArgumentError, /duplicate shard result for 1/i)
      expect(paths.map { |path| File.binread(path) }).to eq(bytes)
    end
  end

  it "rejects a valid mutation assigned to a different shard" do
    first = mutation("a")
    second = mutation("b")
    Dir.mktmpdir do |directory|
      paths = [write_artifact(directory, 1, 2, [second]), write_artifact(directory, 2, 2, [first])]

      expect { described_class.call(plan([first], [second]), digest, paths) }
        .to raise_error(ArgumentError, /shard 1.*assigned mutations/i)
    end
  end

  it "rejects a result from a different plan" do
    first = mutation("a")
    Dir.mktmpdir do |directory|
      path = write_artifact(directory, 1, 1, [first], plan_digest: Digest::SHA256.hexdigest("different plan"))

      expect { described_class.call(plan([first]), digest, [path]) }.to raise_error(ArgumentError, /different shard plan/i)
    end
  end

  it "rejects malformed result JSON, including a non-object document" do
    Dir.mktmpdir do |directory|
      path = File.join(directory, "shard.json")

      ["{", "[]"].each do |contents|
        File.write(path, contents)
        expect { described_class.call(plan([]), digest, [path]) }.to raise_error(ArgumentError, /invalid shard result/i)
      end
    end
  end

  it "accepts a result at the byte limit and rejects oversized or non-file results" do
    record = mutation("a")
    manifest = plan([record])
    Dir.mktmpdir do |directory|
      path = write_artifact(directory, 1, 1, [record])
      stub_const("Ripr::Engine::ShardPlan::MAX_BYTES", File.size(path))
      expect(described_class.call(manifest, digest, [path])).to eq([record])

      File.open(path, "ab") { |file| file.write(" ") }
      expect { described_class.call(manifest, digest, [path]) }.to raise_error(ArgumentError, /shard result is too large/i)
      expect { described_class.call(manifest, digest, [directory]) }.to raise_error(ArgumentError, /shard result must be a regular file/i)
    end
  end

  it "rejects an unsupported result version, invalid shard index, or mismatched total" do
    Dir.mktmpdir do |directory|
      [write_artifact(directory, 0, 1, []), write_artifact(directory, 1, 2, []),
       write_artifact(directory, 1, 1, [], name: "unsupported.json", version: 2)].each do |path|
        expect { described_class.call(plan([]), digest, [path]) }.to raise_error(ArgumentError, /invalid shard result/i)
      end
    end
  end

  it "requires a well-formed plan before accepting its result" do
    record = mutation("a")
    Dir.mktmpdir do |directory|
      path = write_artifact(directory, 1, 1, [record])
      { "reach" => [], "samples" => [], "load_reached" => {} }.each do |field, value|
        manifest = plan([record])
        manifest.fetch("baseline").fetch("probe")[field] = value
        expect { described_class.call(manifest, digest, [path]) }
          .to raise_error(ArgumentError, "invalid shard plan observations or mutation fingerprints")
      end

      manifest = plan([record])
      manifest.fetch("identity")["mutation_fingerprints"] = {}
      expect { described_class.call(manifest, digest, [path]) }
        .to raise_error(ArgumentError, "invalid shard plan observations or mutation fingerprints")
    end
  end

  it "rejects duplicated, malformed, or unavailable mutation records" do
    first = mutation("a")
    manifest = plan([first])
    records = [[first, first], [nil], [first.merge("status" => "planned")], [first.merge("status" => "bogus")],
               [first.merge("location" => first.fetch("location").merge("file" => "../unplanned.rb"))],
               [first.merge("location" => first.fetch("location").merge("line" => 3))],
               [first.merge("covering_tests" => [test.merge("id" => "other")])], [first.merge("observed" => [[5, 4]])],
               [first.merge("status" => "not_revealed")], [first.merge("literal_product" => {})]]

    Dir.mktmpdir do |directory|
      records.each do |results|
        path = write_artifact(directory, 1, 1, results)
        expect { described_class.call(manifest, digest, [path]) }.to raise_error(ArgumentError, /invalid shard result|assigned mutations/i)
      end
    end
  end

  it "rejects mutation records with invalid locations, field types, or killing tests" do
    original = mutation("a")
    location = original.fetch("location")
    invalid_locations = { "file" => "lib/missing.rb", "column" => 0, "end_column" => 4 }.map do |field, value|
      original.merge("location" => location.merge(field => value))
    end
    invalid_fields = %w[operator accepted invalid_reason error].map { |field| original.merge(field => 1) }
    unknown_killer = mutation("a", status: "killed").merge("killed_by" => "OtherTest#test_boundary")

    Dir.mktmpdir do |directory|
      [*invalid_locations, *invalid_fields, unknown_killer].each do |record|
        path = write_artifact(directory, 1, 1, [record])

        expect { described_class.call(plan([record]), digest, [path]) }.to raise_error(ArgumentError, /invalid shard result record/i)
      end
    end
  end

  it "rejects unregistered covering tests and malformed observation pairs even when the samples match" do
    record = mutation("a")
    site = record.fetch("site")
    Dir.mktmpdir do |directory|
      path = write_artifact(directory, 1, 1, [record])
      [["unregistered"], { test_id => true }].each do |test_ids|
        manifest = plan([record])
        manifest.fetch("baseline").fetch("probe").fetch("reach")[site] = test_ids
        expect { described_class.call(manifest, digest, [path]) }.to raise_error(ArgumentError, /invalid shard result record/i)
      end

      ["xy", [1]].each do |pair|
        malformed = record.merge("observed" => [pair])
        manifest = plan([malformed])
        manifest.fetch("baseline").fetch("probe").fetch("samples")[site] = [pair]
        path = write_artifact(directory, 1, 1, [malformed])
        expect { described_class.call(manifest, digest, [path]) }.to raise_error(ArgumentError, /invalid shard result record/i)
      end
    end
  end

  it "accepts a propagation proof only for not-revealed results with two valid exits" do
    record = mutation("a", status: "not_revealed")
    other_id = "SampleTest#test_other_boundary"
    other = test.merge("line" => 12)
    record.fetch("covering_tests") << other.merge("id" => other_id)
    proof = { "test_id" => test_id, "call" => 1, "original" => ["return", ["TrueClass", true]],
              "mutant" => ["return", ["FalseClass", false]] }
    verified = record.merge("propagation" => proof)
    manifest = plan([record])
    manifest.fetch("baseline").fetch("tests")["OtherTest#test_other"] = test
    manifest.fetch("baseline").fetch("tests")[other_id] = other
    manifest.fetch("baseline").fetch("probe").fetch("reach").fetch(record.fetch("site")) << other_id
    Dir.mktmpdir do |directory|
      path = write_artifact(directory, 1, 1, [verified])
      expect(described_class.call(manifest, digest, [path])).to eq([verified])

      invalid = [record.merge("propagation" => proof.merge("original" => [1])),
                 record.merge("propagation" => proof.merge("mutant" => nil)),
                 record.merge("propagation" => proof.merge("test_id" => "OtherTest#test_other")),
                 record.merge("propagation" => proof.merge("mutant" => proof.fetch("original"))),
                 record.merge("propagation" => proof.merge("mutant" => ["return"])),
                 record.merge("propagation" => proof.merge("mutant" => ["not_called", 1])),
                 verified.merge("status" => "not_detected")]
      aggregate_failures do
        invalid.each do |result|
          path = write_artifact(directory, 1, 1, [result])
          expect { described_class.call(manifest, digest, [path]) }.to raise_error(ArgumentError, /invalid shard result record/i)
        end
      end
    end
  end
end
