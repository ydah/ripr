# frozen_string_literal: true

require_relative "../core/analyzer"

module Ripr
  module Reporters
    module LiteralInputs
      FIELDS = %i[id full_id site subject operator replacement mode original mutated method_hash start_offset end_offset
                  original_operator fixed_operands].freeze
      private_constant :FIELDS

      def self.enrich(results, sources)
        candidates = results.select do |entry|
          entry["status"] == "not_propagated" && entry["operator"] == "integer_literal" && entry["location"].is_a?(Hash)
        end
        return results if candidates.empty?

        records = results.to_h { |entry| [entry["full_id"], entry] }
        suggestions = {}
        candidates.group_by { |entry| entry.dig("location", "file") }.each do |path, entries|
          source = sources[path]
          next unless source

          analysis = Core::Analyzer.call(source, path, operators: %w[comparison integer_literal], arid_callees: [])
          variants = analysis.fetch(:mutants).to_h { |variant| [variant.fetch(:full_id), variant] }
          sites = analysis.fetch(:sites).to_h { |site| [site.fetch(:key), site] }
          entries.each do |entry|
            variant = variants[entry["full_id"]]
            next unless matches?(entry, variant)

            edge = %w[receiver arguments.arguments.0].find { |field| entry.fetch("site").end_with?(".#{field}::integer_literal") }
            next unless edge

            key = "#{entry.fetch('site').delete_suffix(".#{edge}::integer_literal")}::comparison"
            site = sites[key]
            next unless site&.fetch(:pure)

            parent_variant = site.fetch(:variants).first
            parent = records[parent_variant.fetch(:full_id)]
            next unless matches?(parent, parent_variant)

            index = edge == "receiver" ? 0 : 1
            fixed = parent_variant.fetch(:fixed_operands)
            next unless fixed[index] && !fixed[1 - index]

            suggestion = suggestion(entry, site.fetch(:node), parent, index)
            suggestions[entry.fetch("full_id")] = suggestion if suggestion
          end
        end
        return results if suggestions.empty?

        results.map do |entry|
          suggestion = suggestions[entry["full_id"]]
          suggestion ? entry.merge(literal_suggestion: suggestion) : entry
        end
      end

      def self.matches?(record, variant)
        return false unless record && variant && !variant[:accepted] && !variant[:invalid]
        return false if %w[load_reached accepted invalid static].any? { |flag| record[flag] }

        FIELDS.all? { |key| record[key.to_s] == variant[key] } &&
          record["location"] == variant.fetch(:location).transform_keys(&:to_s)
      end

      def self.suggestion(entry, node, parent, index)
        operands = [node.receiver, node.arguments.arguments.first]
        literal = operands[index]
        return unless literal.is_a?(Prism::IntegerNode)

        input = operands[1 - index]
        return unless input.is_a?(Prism::LocalVariableReadNode) || input.is_a?(Prism::InstanceVariableReadNode)

        unless literal.location.start_offset == entry.fetch("start_offset") && literal.location.end_offset == entry.fetch("end_offset")
          return
        end

        samples = parent["observed"]
        return unless samples.is_a?(Array) && !samples.empty? && samples.all? do |pair|
          pair.is_a?(Array) && pair.size == 2 && pair.all? do |value|
            Value::CLASS_OF.bind_call(value) == Integer && Core::Operators.native_operand?(value, node.name.to_s)
          end && pair[index] == literal.value
        end

        native = Integer.instance_method(node.name)
        return unless native.source_location.nil? && native.original_name == node.name

        replacement = Integer(entry.fetch("replacement"), 10)
        values = [literal.value, replacement, literal.value - 1, literal.value + 1, replacement - 1, replacement + 1].uniq
        values.each do |value|
          pair = samples.first.dup
          pair[1 - index] = value
          changed = pair.dup
          changed[index] = replacement
          original_result = native.bind_call(*pair)
          mutant_result = native.bind_call(*changed)
          next if Value::IDENTITY.bind_call(original_result, mutant_result)

          reason = "Make #{input.location.slice} evaluate to #{value} (Integer) in #{parent.fetch('original').inspect}. " \
                   "The original comparison returns #{original_result}; replacing #{entry.fetch('original')} with " \
                   "#{entry.fetch('replacement')} returns #{mutant_result}."
          return { inputs: [pair], reason: reason }
        end
        nil
      end

      private_class_method :matches?, :suggestion
    end
    private_constant :LiteralInputs
  end
end
