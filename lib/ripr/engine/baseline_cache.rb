# frozen_string_literal: true

require_relative "../runtime"

module Ripr
  module Engine
    class BaselineCache
      attr_reader :test_ids, :reused_count

      def initialize(previous, env_hash:, source_hash:, test_hashes:, tests:, full: false)
        @previous = previous
        @env_hash = env_hash
        @source_hash = source_hash
        @test_hashes = test_hashes
        @tests = tests.to_h { |test| [test.fetch("id"), test] }
        @retained = {}
        @test_ids = nil
        prepare unless full
        @reused_count = @retained.length
      end

      def combine(fresh, load_reached: [])
        fresh ||= { "tests" => {}, "probe" => Probe.empty_snapshot }
        retained = retained_probe
        probe = Probe.merge(retained, fresh.fetch("probe"))
        # Workers start after the project has loaded, so these sites affect only the tests that reach them.
        load_only = load_reached - retained.fetch("load_reached") - fresh.dig("probe", "load_reached")
        probe["load_reached"] |= load_reached
        probe["load_only"] = load_only unless load_only.empty?
        { "success" => true, "failures" => [], "tests" => @retained.merge(fresh.fetch("tests")), "probe" => probe,
          "env_hash" => @env_hash, "source_hash" => @source_hash, "test_hashes" => @test_hashes }
      end

      private

      def prepare
        return unless valid?(@previous)

        old_hashes = @previous.fetch("test_hashes")
        changed = old_hashes != @test_hashes
        return if changed && @tests.values.any? { |test| !@test_hashes.key?(test.fetch("file")) }

        @retained = @previous.fetch("tests").select do |id, metadata|
          current = @tests[id]
          current && current["file"] == metadata["file"] && current["line"] == metadata["line"] &&
            old_hashes[current["file"]] == @test_hashes[current["file"]]
        end
        @test_ids = @tests.keys - @retained.keys
      end

      def valid?(data)
        return false unless data.is_a?(Hash) && data["success"] == true && data["env_hash"] == @env_hash &&
                            data["source_hash"] == @source_hash && data["tests"].is_a?(Hash) && data["test_hashes"].is_a?(Hash)
        return false unless data["tests"].all? do |id, test|
          id.is_a?(String) && !id.empty? && test.is_a?(Hash) && test["file"].is_a?(String) && !test["file"].empty? &&
          test["line"].is_a?(Integer) && test["line"].positive? && test["duration_ms"].is_a?(Numeric) &&
          test["duration_ms"].finite? && test["duration_ms"] >= 0
        end

        probe = data["probe"]
        return false unless probe.is_a?(Hash) && probe["load_reached"].is_a?(Array) && probe["load_reached"].all?(String)
        return false unless probe.fetch("load_only", []).is_a?(Array)

        return false unless %w[reach infect].all? do |key|
          probe[key].is_a?(Hash) && probe[key].all? do |site, ids|
            site.is_a?(String) && ids.is_a?(Array) && ids.all? { |id| id.is_a?(String) && data["tests"].key?(id) }
          end
        end

        return false unless probe["evaluations"].is_a?(Hash) && probe["evaluations"].all? do |id, count|
          data["tests"].key?(id) && count.is_a?(Integer) && count.positive?
        end

        return false unless probe.fetch("conditions", {}).is_a?(Hash) && probe.fetch("conditions", {}).values.all?(Array)

        probe["samples"].is_a?(Hash) && probe["samples"].all? { |site, pairs| site.is_a?(String) && samples?(pairs) } &&
          Value.string_samples?(probe.fetch("string_samples", {}), probe.fetch("samples"))
      end
      public :valid?

      def samples?(samples)
        samples.is_a?(Array) && samples.length <= 3 && samples.all? do |pair|
          pair.is_a?(Array) && pair.length == 2 && pair.all? do |value|
            value.nil? || [true, false].include?(value) || value.is_a?(String) || (value.is_a?(Numeric) && value.finite?)
          end
        end
      end

      def retained_probe
        return Probe.empty_snapshot if @retained.empty?

        probe = @previous.fetch("probe")
        retained_ids = @retained.keys
        dirty_ids = @previous.fetch("tests").keys - retained_ids
        # The project loads again in each run. No test is known for the other sites that ran outside the tests.
        outside = probe.fetch("load_reached") - probe.fetch("load_only", [])
        dirty_sites = dirty_ids.empty? ? {} : outside.to_h { |site| [site, true] }
        clean = ->(site, _pairs) { !dirty_sites.key?(site) && !probe.fetch("reach").fetch(site, []).intersect?(dirty_ids) }
        members = %w[reach infect].to_h do |key|
          [key, probe.fetch(key).transform_values { |ids| ids & retained_ids }.reject { |_id, ids| ids.empty? }]
        end
        # A condition that a retained test reached keeps the values that only the other tests saw, so that it does not look
        # constant by mistake.
        conditions = probe.fetch("conditions", {}).slice(*members.fetch("reach").keys)
        probe.merge(members, "conditions" => conditions, "load_reached" => outside,
                             "evaluations" => probe.fetch("evaluations").slice(*retained_ids),
                             "samples" => probe.fetch("samples").select(&clean),
                             "string_samples" => probe.fetch("string_samples", {}).select(&clean))
      end
    end
  end
end
