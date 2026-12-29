# frozen_string_literal: true

require "rspec/core"
require "stringio"
require_relative "../runtime"

module Ripr
  module Integration
    class RSpec
      # Keeps error messages from outside examples. Other formatters parse source files to print each failure.
      class MessageFormatter
        ::RSpec::Core::Formatters.register self, :message

        def initialize(output)
          @output = output
        end

        def message(notification)
          @output.puts notification.message
        end
      end

      RIPR_ROOT = File.expand_path("../../..", __dir__)
      private_constant :RIPR_ROOT

      attr_reader :load_error

      def initialize(test_files, seed: 0, seed_random: false)
        @test_files = test_files.map { |path| File.expand_path(path) }
        @seed = seed
        @seed_random = seed_random
        @executed = {}
      end

      def load
        return self if @loaded

        ::RSpec::Core::Runner.disable_autorun!
        # A boot file may already have asked RSpec to run when the process ends.
        at_exit { ::RSpec::Core::Runner.singleton_class.prepend(Module.new { def invoke = nil }) }
        adapter = self
        ::RSpec.configure do |config|
          config.around(:each) { |example| adapter.record(example) }
        end
        options = ::RSpec::Core::ConfigurationOptions.new(["--seed", @seed.to_s, "--format", MessageFormatter.name, *@test_files])
        @runner = ::RSpec::Core::Runner.new(options)
        @output = StringIO.new
        @runner.setup(@output, @output)
        world = ::RSpec.world
        @load_error = summarize(@output.string) if world.wants_to_quit || world.non_example_failure
        groups = world.all_example_groups
        @examples = groups.flat_map { |group| world.filtered_examples[group] }.to_h { |example| [example.id, example] }
        # Each run selects its examples again.
        groups.each { |group| world.filtered_examples[group] = [] }
        @selected = {}
        @loaded = true
        self
      end

      # A broken helper fails every spec file, so each cause is shown once, without the frames of ripr and unrelated suggestions.
      def summarize(output)
        text = output.gsub(/ - Did you mean\?\n(?: +rspec .*\n)+/, "\n").gsub(/^No examples found\.\n/, "")
        lines = text.lines.reject { |line| line.start_with?("# #{RIPR_ROOT}/lib/", "# #{RIPR_ROOT}/exe/") }
        errors = lines.join.split(/^(?=An error occurred while loading )/).map(&:strip).reject(&:empty?)
        causes = errors.group_by do |error|
          file = error[/\AAn error occurred while loading (.+?)\.?$/, 1]
          file ? error.lines.drop(1).reject { |line| line.start_with?("# #{file}:") }.join.strip : error
        end
        causes.each_value.map do |same|
          same.one? ? same.first : "#{same.first}\nThe same error occurred while loading #{same.size - 1} more files"
        end.join("\n\n")
      end
      private :summarize

      # RSpec loads these on the first use of a matcher or the first failure, which would happen again in every forked worker.
      def prepare_workers
        require "rspec/core/profiler"
        %w[RSpec::Mocks RSpec::Mocks::Matchers RSpec::Matchers::BuiltIn].each do |name|
          namespace = Object.const_get(name) if Object.const_defined?(name)
          namespace&.constants&.each { |constant| namespace.const_get(constant) if namespace.autoload?(constant) }
        end
        return unless defined?(::RSpec::Matchers::BuiltIn)

        %w[pp io/console rspec/support/differ rspec/support/hunk_generator].each { |feature| require feature }
      rescue LoadError, NameError
        nil
      end

      def tests
        @examples.map do |id, example|
          { "id" => id, "file" => File.expand_path(example.metadata.fetch(:file_path)),
            "line" => example.metadata.fetch(:line_number) }
        end
      end

      def run_order
        @examples.keys
      end

      # Skips the remaining tests when stop returns true after a passing test.
      def run(ids = nil, fail_fast: false, record_outcomes: false, stop: nil)
        return { "success" => false, "tests" => {}, "failures" => [{ "message" => @load_error }] } if @load_error

        ids ||= run_order
        unknown = ids.reject { |id| @examples.key?(id) }
        raise ArgumentError, "unknown test IDs: #{unknown.join(', ')}" unless unknown.empty?
        return { "success" => false, "tests" => {}, "failures" => [{ "message" => "No tests selected" }] } if ids.empty?

        @executed = {}
        @stop = stop
        @stopped = false
        ::RSpec.configuration.fail_fast = fail_fast
        ::RSpec.world.wants_to_quit = false
        ::RSpec.world.non_example_failure = false
        ranks = select_examples(ids)
        # Most workers run a few examples. Leaving out the groups without them saves RSpec a visit to every group of the suite.
        ordering = ->(items) { items.select { |item| ranks.key?(item) }.sort_by { |item| ranks.fetch(item) } }
        ::RSpec.configuration.ordering_registry.register(:global, ::RSpec::Core::Ordering::Custom.new(ordering))
        @outcomes = record_outcomes ? {} : nil
        ::RSpec.configuration.reporter.register_listener(self, :example_finished) if record_outcomes
        srand(@seed) if @seed_random
        status = @runner.run_specs(::RSpec.world.ordered_example_groups)
        failures = (@outcomes || @executed).keys.filter_map do |id|
          result = @examples.fetch(id).execution_result
          { "id" => id, "message" => message(result.exception) } if result.status == :failed
        end
        # RSpec reports a failure when it skips examples.
        status = 0 if @stopped && failures.empty? && !::RSpec.world.non_example_failure
        if !status.zero? && (failures.empty? || (record_outcomes && ::RSpec.world.non_example_failure))
          failures << { "message" => @output.string }
        end
        result = { "success" => status.zero?, "tests" => @executed, "failures" => failures }
        result["outcomes"] = @outcomes if record_outcomes
        result["stopped"] = true if @stopped
        result
      end

      def example_finished(notification)
        example = notification.example
        @outcomes[example.id] = example.execution_result.status.to_s if @outcomes
      end

      def record(example)
        R.current_test = example.id
        children = R.child_time
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        example.run
        ::RSpec.world.wants_to_quit = @stopped = true if !example.exception && @stop&.call
      rescue SystemExit => e
        # RSpec stops the whole run with this exit code, so only a failing one shows that something is wrong.
        raise if e.success?

        raise "the test exited with status #{e.status}"
      ensure
        @executed[example.id] = { "file" => File.expand_path(example.metadata.fetch(:file_path)),
                                  "line" => example.metadata.fetch(:line_number),
                                  "duration_ms" => (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000 }
        @executed[example.id]["children"] = true if R.child_time > children
        R.current_test = nil
      end

      private

      # Returns the position of each selected example and, for a group, the position of its first one.
      def select_examples(ids)
        ranks = {}.compare_by_identity
        selected = ids.map { |id| @examples.fetch(id) }
        selected.each_with_index do |example, index|
          [example, *example.example_group.parent_groups].each { |item| ranks[item] ||= index }
        end
        @selected.each_key { |group| ::RSpec.world.filtered_examples[group] = [] }
        @selected = selected.group_by(&:example_group)
        ::RSpec.world.filtered_examples.update(@selected)
        ranks
      end

      # A mutation can break the message of an exception that the project defines.
      def message(exception)
        exception.message
      rescue StandardError => e
        "#{exception.class} (its message raised #{e.class})"
      end
    end
  end
end
