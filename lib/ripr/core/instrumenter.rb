# frozen_string_literal: true

require "prism"
require_relative "operators"

module Ripr
  module Core
    class Instrumenter
      WRAP_ORDER = %i[binary literal connector condition removal return switch pattern].freeze
      # The location of these nodes is the whole block.
      IMPLICIT_PARAMETERS = [Prism::ItParametersNode, Prism::NumberedParametersNode].freeze
      private_constant :IMPLICIT_PARAMETERS

      # Entries has the key of each method that records when it runs, by the offset of the definition.
      def self.call(source, path, sites, entries: {})
        new(source, path, sites, entries).call
      end

      def self.mutate(source, mutant)
        source.byteslice(0, mutant.fetch(:start_offset)) + mutant.fetch(:mutated) + source.byteslice(mutant.fetch(:end_offset)..)
      end

      def initialize(source, path, sites, entries)
        @source = source
        @path = path
        @entries = entries
        @sites = sites.reject { |site| site[:variants].all? { |variant| variant[:invalid] || variant[:accepted] } }
        @prefix = "__ripr"
        @prefix += "_" while @source.include?(@prefix)
      end

      def call
        selected = isolate(@sites, [])
        code = render(selected)
        selected = selected.select { |site| @emitted.key?(site[:key]) }
        rejected = @sites - selected
        { code: code, site_table: selected.to_h { |site| [site[:key], site[:variants].map { |variant| variant[:id] }] },
          invalid: rejected.flat_map { |s| s[:variants].map { |v| v[:id] } },
          warnings: rejected.empty? ? [] : ["#{@path}: excluded #{rejected.length} unsupported instrumentation sites"] }
      end

      private

      def render(sites)
        @emitted = {}
        @rendered = {}
        @entered = {}
        @by_node = sites.group_by { |site| [site[:node].location.start_offset, site[:node].location.end_offset, site[:node].type] }
        @root ||= Prism.parse(@source).value
        @detached ||= detached(@root).sort_by { |node| node.location.start_offset }
        # Prism excludes __END__ data and final whitespace from its root location.
        copy(0, @root.location.start_offset) + rewrite(@root) + copy(@root.location.end_offset, @source.bytesize)
      end

      # The location of a heredoc is its opening, so the code in its body is outside of the node.
      def detached(node)
        node.compact_child_nodes.flat_map do |child|
          outside = child.location.start_offset >= node.location.end_offset
          outside && child.is_a?(Prism::EmbeddedStatementsNode) && child.statements ? [child, *detached(child)] : detached(child)
        end
      end

      # Copies a part of the source with the instrumented code of the heredoc bodies in it.
      def copy(start, finish)
        text = +""
        index = @detached.bsearch_index { |node| node.location.start_offset >= start } || @detached.length
        while (location = @detached[index]&.location) && location.end_offset <= finish
          if location.start_offset >= start
            text << @source.byteslice(start, location.start_offset - start) << rewrite(@detached[index])
            start = location.end_offset
          end
          index += 1
        end
        text << @source.byteslice(start, finish - start)
      end

      def isolate(candidates, accepted)
        code = render(accepted + candidates)
        return accepted + candidates if code.count("\n") == @source.count("\n") && Prism.parse_success?(code) && loadable?(code)
        return accepted if candidates.length <= 1

        middle = candidates.length / 2
        isolate(candidates.drop(middle), isolate(candidates.take(middle), accepted))
      end

      # The parser of the running Ruby can reject code that the prism gem accepts.
      def loadable?(code)
        verbose = $VERBOSE
        $VERBOSE = nil
        RubyVM::InstructionSequence.compile(code)
        true
      rescue SyntaxError
        false
      ensure
        $VERBOSE = verbose
      end

      def rewrite(node)
        @rendered[node.node_id] ||= render_node(node)
      end

      def render_node(node)
        location = node.location
        track_entry(node) if node.is_a?(Prism::DefNode)
        cursor = location.start_offset
        rendered = {}
        text = +""
        children = node.compact_child_nodes.reject { |child| IMPLICIT_PARAMETERS.include?(child.class) }
        children.sort_by { |child| child.location.start_offset }.each do |child|
          child_location = child.location
          next if child_location.start_offset < cursor || child_location.end_offset > location.end_offset

          text << copy(cursor, child_location.start_offset)
          rendered[child.node_id] = rewrite(child)
          text << rendered.fetch(child.node_id)
          cursor = child_location.end_offset
        end
        text << copy(cursor, location.end_offset)
        sites = @by_node.fetch([location.start_offset, location.end_offset, node.type], [])
        sites.sort_by { |site| WRAP_ORDER.index(Operators.fetch(site[:operator]).instrument_template) }.each do |site|
          text = wrap(site, node, text, rendered, Operators.fetch(site[:operator]))
        end
        before, after = @entered[node.node_id]
        before ? "#{before}#{text}#{after}" : text
      end

      def track_entry(definition)
        return unless (key = @entries[definition.location.start_offset])

        body = definition.body
        body = body.statements if body.is_a?(Prism::BeginNode)
        call = "::Ripr::R.enter(#{key.dump}.freeze);"
        @entered[body.node_id] = definition.equal_loc ? ["(#{call}", ")"] : [call, ""]
      end

      def wrap(site, node, text, rendered, definition)
        @emitted[site[:key]] = true
        key = literal(site)
        case definition.instrument_template
        when :binary
          binary(site, node, rendered, definition.comparator)
        when :literal
          "::Ripr::R.lit(#{key},(#{text}),#{site[:variants].map { |v| v[:replacement] }.join(',')})"
        when :condition
          "::Ripr::R.cond(#{key},((#{text}) ? true : false))"
        when :return
          "::Ripr::R.ret(#{key},(#{text}))"
        when :removal
          "(::Ripr::R.on?(#{key}) ? nil : (#{text}))"
        when :pattern
          "#{text} if ::Ripr::R.cond(#{key},true)"
        when :connector
          left = rendered.fetch(node.left.node_id)
          right = rendered.fetch(node.right.node_id)
          replacement = site[:variants].first[:replacement]
          "(::Ripr::R.on?(#{key}) ? ((#{left}) #{replacement} (#{right})) : (#{text}))"
        else
          "(::Ripr::R.on?(#{key}) ? (#{site[:variants].first.fetch(:mutated)}) : (#{text}))"
        end
      end

      # Without freeze, a file that lacks the frozen_string_literal comment builds a string at every evaluation.
      def literal(site)
        "#{site[:key].dump}.freeze"
      end

      def binary(site, node, rendered, comparator)
        left = node.receiver
        right = node.arguments.arguments.first
        gap = @source.byteslice(left.location.end_offset, right.location.start_offset - left.location.end_offset).scan("\n").join
        lvar, rvar, kvar = %w[l r k].map { |part| "#{@prefix}_#{part}" }
        expressions = [node.name.to_s, *site[:variants].map { |variant| variant[:replacement] }]
        expression = "#{lvar} #{expressions.last} #{rvar}"
        (expressions.length - 2).downto(0) do |index|
          expression = "#{kvar} == #{index} ? #{lvar} #{expressions[index]} #{rvar} : (#{expression})"
        end
        array_copy = ",true" if comparator == :native_array_copy && expressions.all? { |op| %w[+ -].include?(op) }
        "::Ripr::R.bin(#{literal(site)},(#{rendered.fetch(left.node_id)}),#{gap}(#{rewrite(right)}),#{site[:pure]}#{array_copy}) " \
          "{ |#{lvar},#{rvar},#{kvar}| #{expression} }"
      end
    end
  end
end
