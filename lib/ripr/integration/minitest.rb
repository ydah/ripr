# frozen_string_literal: true

require "minitest"
require_relative "../runtime"

module Ripr
  module Integration
    class Minitest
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
      def load_error = nil

      def tests
        @cases.map do |id, (_, _, file, line)|
          { "id" => id, "file" => file.dup, "line" => line }
        end
      end

      def run_order
        @cases.keys.sort
      end

      def run(ids = nil, fail_fast: false, record_outcomes: false)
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
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          test = if ::Minitest.respond_to?(:run_one_method)
                   ::Minitest.run_one_method(klass, method)
                 else
                   klass.new(method).run
                 end
          duration = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000
          result["tests"][id] = { "file" => file.dup, "line" => line, "duration_ms" => duration }
          outcomes[id] = outcome(test) if outcomes
          next if test.passed? || test.skipped?

          result["success"] = false
          result["failures"] << { "id" => id, "message" => test.failures.map(&:message).join("\n") }
          break if fail_fast
        ensure
          R.current_test = nil
        end
        result
      end

      private

      def outcome(test)
        return "pending" if test.skipped?

        test.passed? ? "passed" : "failed"
      end
    end
  end
end
