# frozen_string_literal: true

require "json"
require "tmpdir"
require "ripr/engine/shard_plan"

RSpec.describe Ripr::Engine::ShardPlan do
  it "rejects a directory as a shard plan" do
    Dir.mktmpdir("ripr-shard-plan") do |directory|
      expect { described_class.read(directory) }.to raise_error(ArgumentError, "shard plan must be a regular file")
    end
  end

  it "accepts a 64 MiB shard plan and rejects one byte more" do
    Dir.mktmpdir("ripr-shard-plan") do |directory|
      path = File.join(directory, "plan.json")
      plan = { "version" => 1, "identity" => {}, "baseline" => {}, "report" => {}, "shards" => [[]] }
      File.binwrite(path, JSON.generate(plan).ljust(64 * 1024 * 1024))

      expect(described_class.read(path).data).to eq(plan)

      File.open(path, "ab") { |file| file.write(" ") }
      expect { described_class.read(path) }.to raise_error(ArgumentError, "shard plan is too large")
    end
  end
end
