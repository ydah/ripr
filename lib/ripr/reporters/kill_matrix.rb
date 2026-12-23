# frozen_string_literal: true

module Ripr
  module Reporters
    # Compares tests by the mutations they kill. Requires results that ran every relevant test.
    KillMatrix = Data.define(:mutations, :excluded, :kills, :unmeasured_tests, :no_kills, :subsumed, :duplicates) do
      def self.build(results)
        executed = results.reject do |mutant|
          %w[accepted invalid static planned].include?(mutant.fetch("status")) || mutant.fetch("covering_tests", []).empty?
        end
        measured, excluded = executed.partition { |mutant| complete?(mutant) }
        incomplete = covering(excluded).to_h { |id| [id, true] }
        ids = covering(measured).reject { |id| incomplete.key?(id) }
        killers = measured.to_h { |mutant| [mutant.fetch("full_id"), mutant.fetch("killers", [])] }
        kills = ids.to_h { |id| [id, []] }
        killers.each { |mutation, tests| tests.each { |id| kills[id]&.push(mutation) } }
        killing = kills.reject { |_id, mutations| mutations.empty? }
        new(mutations: measured.size, excluded: excluded.size, kills: kills.transform_values(&:size), unmeasured_tests: incomplete.size,
            no_kills: (ids - killing.keys).sort, subsumed: subsumed(killing, killers),
            duplicates: killing.keys.group_by { |id| killing.fetch(id) }.values.select { |tests| tests.size > 1 }.map(&:sort).sort)
      end

      # A survivor ran every relevant test. Timeouts and errors leave open which tests would have failed.
      def self.complete?(mutant)
        status = mutant.fetch("status")
        status == "killed" ? mutant.key?("killers") : Core::Classifier::SURVIVORS.include?(status)
      end

      def self.covering(mutants)
        mutants.flat_map { |mutant| mutant.fetch("covering_tests").map { |test| test.fetch("id") } }.uniq
      end

      def self.subsumed(kills, killers)
        entries = kills.filter_map do |id, mutations|
          candidates = mutations.map { |mutation| killers.fetch(mutation) }.min_by(&:size) & kills.keys
          wider = candidates.select { |other| kills.fetch(other).size > mutations.size && (mutations - kills.fetch(other)).empty? }
          { "id" => id, "by" => wider.min_by { |other| [-kills.fetch(other).size, other] } } unless wider.empty?
        end
        entries.sort_by { |entry| entry.fetch("id") }
      end
      private_class_method :complete?, :covering, :subsumed

      def write_text(stdout)
        stdout.puts "Kill matrix · #{mutations} mutations compared · #{excluded} left out (timeout, error, or incomplete result)"
        section(stdout, "Tests that kill no mutation", no_kills)
        section(stdout, "Tests whose kills are a subset of another test's", subsumed.map do |entry|
          id, by = entry.values_at("id", "by")
          "#{id} (#{kills.fetch(id)}) in #{by} (#{kills.fetch(by)})"
        end)
        section(stdout, "Tests with identical kills", duplicates.map { |tests| "#{tests.join(', ')} (#{kills.fetch(tests.first)})" })
      end

      private

      def section(stdout, title, entries, limit: 20)
        return if entries.empty?

        stdout.puts "#{title}: #{entries.size}"
        entries.first(limit).each { |entry| stdout.puts "  #{entry}" }
        stdout.puts "  #{entries.size - limit} more in the agent-v2 report" if entries.size > limit
      end
    end
  end
end
