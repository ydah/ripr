# frozen_string_literal: true

require "prism"
require_relative "../runtime"
require_relative "operators"

module Ripr
  module Core
    module InputSuggestions
      BOUNDARY = %w[>= > <= <].freeze
      TO_FLOAT = Integer.instance_method(:to_f)
      TO_INTEGER = Float.instance_method(:to_i)
      INTEGER_MODULO = Integer.instance_method(:%)

      def self.for(mutant)
        return unless mutant["status"] == "not_infected"

        original, replacement, operator = mutant.values_at("original_operator", "replacement", "operator")
        definition = Operators::REGISTRY[operator]
        infection = definition&.infection_condition
        return unless infection && original && replacement && definition.variants[original.to_sym] == replacement

        observed = mutant.fetch("observed", [])
        fixed_operands = mutant.fetch("fixed_operands", [])
        samples = observed.select { |pair| pair.all? { |value| Operators.native_operand?(value, original) } }
        integers = samples.flatten(1).all? { |value| Value::CLASS_OF.bind_call(value) == Integer }
        steps = integers ? multipliers(mutant["original"], original) : [1, 1]
        inputs = samples.filter_map do |sample|
          candidates(*sample, original, steps).find do |pair|
            possible = pair.each_with_index.all? do |value, index|
              Value.same?(value, sample[index]) || (!fixed_operands[index] && multiple?(value, steps[index]))
            end
            possible && infection.call(*pair, original) == true
          end
        end.uniq
        return if inputs.empty?

        same_samples = samples.size == observed.size && samples.all? { |pair| infection.call(*pair, original) == false }
        reason = explanation(original, samples) if same_samples
        { inputs: inputs, reason: reason }
      end

      # For left and right, an integer that divides each value of the operand. 0 if the operand cannot change.
      def self.multipliers(source, original)
        node = Prism.parse(source.to_s).value.statements.body.first
        return [1, 1] unless Operators.fetch("arithmetic").matcher.call(node, nil) && node.name.to_s == original

        [node.receiver, node.arguments.arguments.first].map { |operand| multiplier(operand) }
      end

      def self.multiplier(node)
        node = node.body&.body&.last while node.is_a?(Prism::ParenthesesNode)
        return 1 unless Operators.fetch("arithmetic").matcher.call(node, nil) && node.name == :*

        operands = [node.receiver, node.arguments.arguments.first]
        return 0 if operands.all?(Prism::IntegerNode)

        operands.find { |operand| operand.is_a?(Prism::IntegerNode) }&.value || 1
      end

      def self.multiple?(value, step)
        return Value::INTEGER_EQ.bind_call(step, 1) if Value::INTEGER_EQ.bind_call(step, 0) || Value::INTEGER_EQ.bind_call(step, 1)

        Value::INTEGER_EQ.bind_call(INTEGER_MODULO.bind_call(value, step), 0)
      end

      def self.candidates(left, right, original, steps)
        return [[left, right]] if Operators::EQUALITY.include?(original)
        return [[as_type(right, left), right], [left, as_type(left, right)]] if BOUNDARY.include?(original)

        nonzero_right = as_type(%w[+ -].include?(original) ? steps.last : steps.last * 2, right)
        nonzero_left = as_type(steps.first * 3, left)
        [[left, nonzero_right], [nonzero_left, right], [left, as_type(left, right)], [nonzero_left, nonzero_right]]
      end

      def self.as_type(value, sample)
        return value if Value::CLASS_OF.bind_call(sample) == Value::CLASS_OF.bind_call(value)

        Value::CLASS_OF.bind_call(sample) == Float ? TO_FLOAT.bind_call(value) : TO_INTEGER.bind_call(value)
      end

      def self.explanation(original, samples)
        return "No sampled pair had equal operands." if BOUNDARY.include?(original)
        return "Every sampled right operand was zero." if %w[+ -].include?(original) && samples.all? { |_, b| b == as_type(0, b) }
        return "Every sampled left operand was zero." if original == "%" && samples.all? { |a, _| a == as_type(0, a) }
        if %w[* /].include?(original) && samples.all? { |a, b| a == as_type(0, a) || b == as_type(1, b) || b == as_type(-1, b) }
          return "Each sampled pair had a zero left operand or a right operand of 1 or -1."
        end

        "Both operators produced the same result for each sampled pair."
      end

      private_class_method :multipliers, :multiplier, :multiple?, :candidates, :as_type, :explanation
    end
  end
end
