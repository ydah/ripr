# frozen_string_literal: true

require_relative "../core/analyzer"
require_relative "../literal_products"

module Ripr
  module Reporters
    module LiteralInputs
      FIELDS = %i[id full_id site subject operator replacement mode original mutated method_hash start_offset end_offset
                  original_operator fixed_operands].freeze
      ARITHMETIC = %i[* / %].freeze
      STATUSES = %w[not_propagated not_detected].freeze
      private_constant :FIELDS, :ARITHMETIC, :STATUSES

      def self.enrich(results, sources)
        candidates = results.select do |entry|
          STATUSES.include?(entry["status"]) && entry["operator"] == "integer_literal" && entry["location"].is_a?(Hash)
        end
        return results if candidates.empty?

        records = results.to_h { |entry| [entry["full_id"], entry] }
        suggestions = {}
        LiteralProducts.targets(candidates, sources).each do |id, target|
          entry = records.fetch(id)
          next unless entry.key?("literal_product") && LiteralProducts.valid_proof?(entry)
          next unless entry.fetch("literal_product").fetch("parent") == target.parent

          suggestion = product_suggestion(entry, target)
          suggestions[id] = suggestion if suggestion
        end
        candidates.group_by { |entry| entry.dig("location", "file") }.each do |path, entries|
          source = sources[path]
          next unless source

          analysis = Core::Analyzer.call(source, path, operators: %w[arithmetic comparison integer_literal], arid_callees: [])
          variants = analysis.fetch(:mutants).to_h { |variant| [variant.fetch(:full_id), variant] }
          sites = analysis.fetch(:sites).to_h { |site| [site.fetch(:key), site] }
          entries.each do |entry|
            variant = variants[entry["full_id"]]
            next unless matches?(entry, variant)

            edge = %w[receiver arguments.arguments.0].find { |field| entry.fetch("site").end_with?(".#{field}::integer_literal") }
            next unless edge

            key = entry.fetch("site").delete_suffix(".#{edge}::integer_literal")
            site = sites["#{key}::comparison"] || sites["#{key}::arithmetic"]
            next unless site&.fetch(:pure)
            next if site.fetch(:operator) == "arithmetic" && !ARITHMETIC.include?(site.fetch(:node).name)

            parent_variant = site.fetch(:variants).first
            parent = records[parent_variant.fetch(:full_id)]
            next unless matches?(parent, parent_variant)

            index = edge == "receiver" ? 0 : 1
            fixed = parent_variant.fetch(:fixed_operands)
            next unless fixed[index] && !fixed[1 - index]

            suggestion = suggestion(entry, site.fetch(:node), parent, index)
            suggestions[entry.fetch("full_id")] ||= suggestion if suggestion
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
        call = input.is_a?(Prism::CallNode) && !input.arguments && !input.block
        return unless call || input.is_a?(Prism::LocalVariableReadNode) || input.is_a?(Prism::InstanceVariableReadNode)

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
        # The results of the original code and of the mutation, or nil for a division by zero.
        results = lambda do |pair|
          pairs = [pair, pair.dup.tap { |changed| changed[index] = replacement }]
          next if %i[/ %].include?(node.name) && pairs.any? { |_, right| right.zero? }

          pairs.map { |operands| native.bind_call(*operands) }
        end
        # If the results of an observed pair already differ, another input does not help. ripr keeps only the first pairs, so without a
        # comparison of the method exits, a full list can lack such a pair.
        return if entry["status"] == "not_detected" && samples.size >= Probe::MAX_SAMPLES
        return unless samples.all? { |pair| results.call(pair)&.uniq&.size == 1 }

        kind = ARITHMETIC.include?(node.name) ? "calculation" : "comparison"
        # A value next to the original literal can detect several replacements.
        values = [literal.value, literal.value - 1, literal.value + 1, replacement, replacement - 1, replacement + 1].uniq
        # Methods such as size and abs never return a negative number.
        values = values.reject(&:negative?) if call && samples.none? { |pair| pair[1 - index].negative? }
        values.each do |value|
          pair = samples.first.dup
          pair[1 - index] = value
          original_result, mutant_result = results.call(pair)
          next if Value::IDENTITY.bind_call(original_result, mutant_result)

          reason = "Make #{input.location.slice} evaluate to #{value} (Integer) in #{parent.fetch('original').inspect}. " \
                   "The original #{kind} returns #{original_result}; replacing #{entry.fetch('original')} with " \
                   "#{entry.fetch('replacement')} returns #{mutant_result}."
          return { inputs: [pair], reason: reason }
        end
        nil
      end

      def self.product_suggestion(entry, target)
        native = LiteralProducts::MULTIPLY
        return unless Integer.instance_method(:*) == native && native.source_location.nil? && native.original_name == :*
        return unless Value.scalar?(target.value)

        replacement = Integer(entry.fetch("replacement"), 10)
        return unless Value.scalar?(replacement)

        pair = [3, target.value]
        original = native.bind_call(*pair)
        mutated = native.bind_call(3, replacement)
        return if Value::IDENTITY.bind_call(original, mutated)

        reason = "The changed literal fed native Integer multiplication with a zero left operand in the matched diagnostic trials; " \
                 "the parent product stayed zero in every covering test. " \
                 "Make #{target.input} evaluate to 3 (Integer) in #{target.expression.inspect}. " \
                 "The original product returns #{original}; replacing #{entry.fetch('original')} with " \
                 "#{entry.fetch('replacement')} returns #{mutated}."
        { inputs: [pair], reason: reason }
      end

      private_class_method :matches?, :suggestion, :product_suggestion
    end
    private_constant :LiteralInputs
  end
end
