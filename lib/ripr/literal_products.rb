# frozen_string_literal: true

require_relative "core/analyzer"
require_relative "runtime"

module Ripr
  class LiteralProducts
    MAX_PER_TEST = 32
    MAX_PER_SITE = 256
    MAX_TOTAL = 4096
    MULTIPLY = Integer.instance_method(:*)
    FIELDS = %i[id full_id site subject operator replacement mode original mutated method_hash start_offset end_offset].freeze
    Target = Data.define(:site, :parent, :value, :input, :expression)
    State = Struct.new(:target, :expected, :counts, :total, :invalid)
    Pending = Struct.new(:state, :test, :calls, :returns)
    private_constant :FIELDS, :Target, :State, :Pending

    def self.targets(records, sources, table: nil, arid_callees: [])
      candidates = records.select { |record| record["operator"] == "integer_literal" && !record["load_reached"] && !record["static"] }
      candidates.group_by { |record| record.dig("location", "file") }.each_with_object({}) do |(path, entries), targets|
        source = sources[path]
        next unless source

        analysis = Core::Analyzer.call(source, path, operators: %w[arithmetic integer_literal], arid_callees: arid_callees)
        variants = analysis.fetch(:mutants).to_h { |variant| [variant.fetch(:full_id), variant] }
        parents = analysis.fetch(:sites).each_with_object({}) do |site, parents|
          node = site.fetch(:node)
          next unless site[:pure] && site[:operator] == "arithmetic" && node.name == :* &&
                      node.arguments&.arguments&.one? && node.arguments.arguments.first.is_a?(Prism::IntegerNode)

          input = node.receiver
          if input.is_a?(Prism::CallNode)
            next if input.arguments || input.block || input.safe_navigation? || input.call_operator_loc&.slice != "."

            input = input.receiver
          end
          next unless input.is_a?(Prism::LocalVariableReadNode) || input.is_a?(Prism::InstanceVariableReadNode)

          parents["#{site.fetch(:key).delete_suffix('::arithmetic')}.arguments.arguments.0::integer_literal"] = site
        end
        entries.each do |record|
          variant = variants[record["full_id"]]
          parent = parents[record["site"]]
          next unless variant && parent && !variant[:accepted] && !variant[:invalid] &&
                      !record["accepted"] && !record["invalid"] && !record["invalid_reason"]
          next unless FIELDS.all? { |key| record[key.to_s] == variant[key] } &&
                      record["location"] == variant.fetch(:location).transform_keys(&:to_s)
          next if table && (!table.key?(parent.fetch(:key)) || !table.fetch(record.fetch("site"), []).include?(record.fetch("id")))

          node = parent.fetch(:node)
          literal = node.arguments.arguments.first
          next unless literal.location.start_offset == record.fetch("start_offset") &&
                      literal.location.end_offset == record.fetch("end_offset")

          targets[record.fetch("full_id")] = Target.new(record.fetch("site"), parent.fetch(:key), literal.value,
                                                        node.receiver.location.slice, node.location.slice)
        end
      end
    end

    def self.valid_proof?(record)
      proof = record["literal_product"]
      return true unless record.key?("literal_product")
      return false unless record["status"] == "not_propagated" && record["operator"] == "integer_literal" &&
                          !record["static"] && !record["load_reached"] && !record["accepted"] &&
                          !record["invalid"] && !record["invalid_reason"] &&
                          record["site"].is_a?(String) && record["site"].end_with?(".arguments.arguments.0::integer_literal")
      return false unless proof.is_a?(Hash) && proof.keys.sort == %w[counts parent] &&
                          proof["parent"] == "#{record['site'].delete_suffix('.arguments.arguments.0::integer_literal')}::arithmetic"

      counts = proof["counts"]
      tests = record["covering_tests"]
      return false unless tests.is_a?(Array) && tests.all? { |test| test.is_a?(Hash) && test["id"].is_a?(String) }

      ids = tests.map { |test| test.fetch("id") }
      counts.is_a?(Hash) && !counts.empty? && counts.keys.all?(String) && counts.keys.sort == ids.sort &&
        counts.values.all? { |count| count.is_a?(Integer) && count.between?(1, MAX_PER_TEST) } && counts.values.sum <= MAX_PER_SITE
    end

    def self.observe(targets, tests, active: nil, &)
      return [yield, {}] if targets.empty?

      observer = new(targets, tests, active: active)
      [observer.observe(&), observer.finish]
    end

    def initialize(targets, tests, active: nil)
      @tests = tests.to_h { |test| [test, true] }
      @states = targets.uniq(&:site).to_h do |target|
        expected = active && active["site"] == target.site ? Integer(active.fetch("replacement"), 10) : target.value
        [target.site, State.new(target, expected, {}, 0, false)]
      end
      @parents = @states.values.to_h { |state| [state.target.parent, state] }
      @pending = {}.compare_by_identity
      @remaining = MAX_TOTAL
      @lock = Mutex.new
    end

    def observe(&)
      previous = R.probe
      R.probe = self
      trace = TracePoint.new(:call, :c_call, :c_return) do |event|
        if event.method_id == :probe= && Value::IDENTITY.bind_call(event.self, R)
          @lock.synchronize { @states.each_value { |state| state.invalid = true } }
          next
        end
        next unless event.method_id == :* && @pending.key?(Fiber.current)

        @lock.synchronize do
          pending = @pending.fetch(Fiber.current)
          native = if event.event != :call && event.defined_class == Integer && Value::IDENTITY.bind_call(event.self, 0)
                     begin
                       Value::INSTANCE_METHOD.bind_call(Integer, :*)
                     rescue NameError
                       nil
                     end
                   end
          if native != MULTIPLY || !MULTIPLY.source_location.nil? || MULTIPLY.original_name != :* ||
             (event.event == :c_return && !Value::IDENTITY.bind_call(event.return_value, 0))
            pending.state.invalid = true
          elsif event.event == :c_call
            pending.calls += 1
          else
            pending.returns += 1
          end
        end
      end
      trace.enable(&)
    ensure
      trace&.disable
      R.probe = previous
    end

    def reach(site)
      @lock.synchronize do
        pending = @pending[Fiber.current]
        pending.state.invalid = true if pending
        state = @states[site] || @parents[site]
        next unless state

        test = R.current_test
        if site == state.target.parent || !@tests[test] || pending || state.total >= MAX_PER_SITE ||
           state.counts.fetch(test, 0) >= MAX_PER_TEST || @remaining.zero?
          state.invalid = true
        else
          state.counts[test] = state.counts.fetch(test, 0) + 1
          state.total += 1
          @remaining -= 1
          @pending[Fiber.current] = Pending.new(state, test, 0, 0)
        end
      end
    end

    def observe_bin(site, left, right, result, pure = true, _array_copy = false) # rubocop:disable Style/OptionalBooleanParameter
      @lock.synchronize do
        pending = @pending.delete(Fiber.current)
        state = @parents[site]
        pending.state.invalid = true if pending && pending.state != state
        next unless state

        native = [left, right, result].all? do |value|
          Value::IDENTITY.bind_call(Value::CLASS_OF.bind_call(value), Integer) && Value.scalar?(value)
        end
        unless pending && pending.state == state && pending.test == R.current_test &&
               pending.calls == 1 && pending.returns == 1 && pure == true && native &&
               Value::IDENTITY.bind_call(left, 0) && right == state.expected && Value::IDENTITY.bind_call(result, 0)
          state.invalid = true
        end
      end
    end

    def observe_ret(*)
      @lock.synchronize { @pending[Fiber.current]&.state&.invalid = true }
    end

    def finish
      @lock.synchronize do
        @pending.each_value { |pending| pending.state.invalid = true }
        @states.each_with_object({}) do |(site, state), valid|
          next if state.invalid || state.counts.keys.sort != @tests.keys.sort

          valid[site] = { "parent" => state.target.parent, "counts" => state.counts }
        end
      end
    end
  end
end
