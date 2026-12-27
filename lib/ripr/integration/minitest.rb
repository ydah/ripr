# frozen_string_literal: true

require "minitest"
require_relative "../runtime"

module Ripr
  module Integration
    class Minitest
      HookFailures = Struct.new(:results) do
        def record(result) = results << result
      end
      Crash = Struct.new(:failures) do
        def passed? = false
        def skipped? = false
      end
      private_constant :HookFailures, :Crash

      def initialize(test_files, seed: 0)
        @test_files = test_files.map { |path| File.expand_path(path) }
        @seed = seed
        @cases = {}
      end

      def load
        return self if @loaded

        ::Minitest.singleton_class.prepend(Module.new do
          def autorun; end
        end)
        # A boot file may already have asked Minitest to run when the process ends.
        at_exit { ::Minitest.singleton_class.prepend(Module.new { def run(*) = 0 }) }
        existing = ::Minitest::Runnable.runnables.dup
        @test_files.each { |file| require file }
        ::Minitest.seed = @seed
        srand(@seed)
        (::Minitest::Runnable.runnables - existing).each do |klass|
          klass.runnable_methods.sort.each do |method|
            file, line = klass.instance_method(method).source_location
            @cases["#{klass}##{method}"] = [klass, method, File.expand_path(file), line]
          end
        end
        @loaded = true
        self
      end

      # Minitest looks for the diff tool on the first failure, which would start commands again in every forked worker.
      def prepare_workers
        return if ::Minitest::Assertions.instance_variable_defined?(:@diff)

        directories = ENV.fetch("PATH", "").split(File::PATH_SEPARATOR)
        tool = %w[gdiff diff].find { |name| directories.any? { |directory| File.executable?(File.join(directory, name)) } }
        ::Minitest::Assertions.diff = tool && "#{tool} -u"
      end

      # A file that fails to load raises from load.
      def load_error
        "test-unit is not supported; ripr runs Minitest and RSpec tests" if defined?(::Test::Unit::TestCase)
      end

      def tests
        @cases.map do |id, (_, _, file, line)|
          { "id" => id, "file" => file.dup, "line" => line }
        end
      end

      def run_order
        @cases.keys.sort
      end

      # Skips the remaining tests when stop returns true after a passing test.
      def run(ids = nil, fail_fast: false, record_outcomes: false, stop: nil)
        ids ||= run_order
        unknown = ids.reject { |id| @cases.key?(id) }
        raise ArgumentError, "unknown test IDs: #{unknown.join(', ')}" unless unknown.empty?

        result = { "success" => !ids.empty?, "tests" => {}, "failures" => [] }
        outcomes = result["outcomes"] = {} if record_outcomes
        result["failures"] << { "message" => "No tests selected" } if ids.empty?
        srand(@seed)
        ids.each do |id|
          klass, method, file, line = @cases.fetch(id)
          R.current_test = id
          children = R.child_time
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          test = run_test(klass, method)
          duration = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000
          result["tests"][id] = { "file" => file.dup, "line" => line, "duration_ms" => duration }
          result["tests"][id]["children"] = true if R.child_time > children
          outcomes[id] = outcome(test) if outcomes
          if test.passed? || test.skipped?
            next unless stop&.call

            result["stopped"] = true
            break
          end

          result["success"] = false
          result["failures"] << { "id" => id, "message" => test.failures.map { |error| message(error) }.join("\n") }
          break if fail_fast
        ensure
          R.current_test = nil
        end
        result
      end

      private

      # minitest-hooks runs before_all, after_all, and around_all outside the tests of a class. Running them for each test
      # shows which tests need the code that they call.
      def run_test(klass, method)
        # Minitest stops the whole run with an exit code of 1 when a test exits.
        return run_one(klass, method) unless defined?(::Minitest::Hooks) && klass.include?(::Minitest::Hooks)

        test = nil
        failures = HookFailures.new([])
        klass.with_info_handler(failures) { test = run_one(klass, method) }
        failures.results.first || test
      rescue StandardError, SystemExit => e
        Crash.new([::Minitest::UnexpectedError.new(e)])
      end

      def run_one(klass, method)
        return ::Minitest.run_one_method(klass, method) if ::Minitest.respond_to?(:run_one_method)

        klass.new(method).run
      end

      # A mutation can break the message of an exception that the project defines.
      def message(failure)
        failure.message
      rescue StandardError => e
        "#{failure.error.class} (its message raised #{e.class})"
      end

      def outcome(test)
        return "pending" if test.skipped?

        test.passed? ? "passed" : "failed"
      end
    end
  end
end
