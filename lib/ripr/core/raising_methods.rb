# frozen_string_literal: true

require "prism"
require_relative "unused_returns"

module Ripr
  module Core
    # Finds the methods that never return a value: every method with this name in the project ends with raise, or with a call of
    # such a method. A method that raises NotImplementedError does not count, because a subclass outside the project can define it.
    # The result also has the output methods of Ruby that the project uses and does not define. They return nil.
    module RaisingMethods
      BUILT_IN = %i[exit exit! abort throw].freeze
      ITERATION = %i[next peek next_values peek_values].freeze
      RETURN_NIL = %i[puts print warn].freeze
      OUTPUTS = %w[Kernel $stdout $stderr STDOUT STDERR].freeze
      private_constant :BUILT_IN, :ITERATION, :RETURN_NIL, :OUTPUTS

      module_function

      def call(sources)
        endings = Hash.new { |methods, name| methods[name] = [] }
        sources.each_value { |source| collect(source, endings) }
        used, output = [BUILT_IN, RETURN_NIL].map do |names|
          names.select { |name| sources.each_value.any? { |source| source.b.match?(/\b#{name}/n) } }
        end
        names = raising(endings, used)
        return names if names.empty? && output.empty?

        pattern = /\bdef\s+(?:\w+\.)?(?:#{Regexp.union((names.keys + output).map { |name| name.to_s.b })})(?![\w?!])/n
        (UnusedReturns.project_files.grep(UnusedReturns::RUBY_FILES) - sources.keys).each do |path|
          source = File.binread(path) if File.file?(path)
          collect(source, endings) if source&.match?(pattern)
        end
        raising(endings, used).merge((output - endings.keys).to_h { |name| [name, :nil] })
      end

      def raises?(node, names)
        own_call?(node) && names[node.name] == true
      end

      # Whether each branch ends with nil, output, or an exception.
      def nil_value?(node, names)
        case node
        when nil, Prism::NilNode then true
        when Prism::StatementsNode then nil_value?(node.body.last, names)
        when Prism::ElseNode then nil_value?(node.statements, names)
        when Prism::IfNode, Prism::UnlessNode
          node.compact_child_nodes.all? { |child| child.equal?(node.predicate) || nil_value?(child, names) }
        when Prism::CallNode
          return RETURN_NIL.include?(node.name) && OUTPUTS.include?(node.receiver.location.slice) unless own_call?(node)

          %i[raise fail].include?(node.name) || names.key?(node.name)
        else false
        end
      end

      def own_call?(node)
        node.is_a?(Prism::CallNode) && (node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode))
      end

      # A loop without break ends only with return or an exception. Kernel#loop also returns after StopIteration, which external
      # enumerators raise.
      def endless_loop?(node)
        body = case node
               when Prism::WhileNode then node.statements if node.predicate.is_a?(Prism::TrueNode)
               when Prism::UntilNode then node.statements if node.predicate.is_a?(Prism::FalseNode)
               when Prism::CallNode then node.block.body if node.name == :loop && !node.receiver && node.block.is_a?(Prism::BlockNode)
               end
        return false unless body

        body.breadth_first_search do |child|
          child.is_a?(Prism::BreakNode) || (node.is_a?(Prism::CallNode) && stops_iteration?(child))
        end.nil?
      end

      def stops_iteration?(node)
        (node.is_a?(Prism::CallNode) && ITERATION.include?(node.name)) ||
          (node.is_a?(Prism::ConstantReadNode) && node.name == :StopIteration)
      end

      def collect(source, endings)
        Prism.parse(source).value.breadth_first_search do |node|
          endings[node.name] << ending(node) if node.is_a?(Prism::DefNode)
          false
        end
      end

      def ending(definition)
        last = definition.body.body.last if definition.body.is_a?(Prism::StatementsNode)
        return unless last.is_a?(Prism::CallNode) && (last.receiver.nil? || last.receiver.is_a?(Prism::SelfNode))
        return if last.arguments&.slice.to_s.match?(/\A(?:::)?NotImplementedError\b/)

        last unless definition.body.breadth_first_search { |node| node.is_a?(Prism::ReturnNode) }
      end

      def raising(endings, built_in)
        names = (built_in - endings.keys).to_h { |name| [name, true] }
        loop do
          known = names.merge(raise: true, fail: true)
          found = endings.select { |_name, calls| calls.all? { |call| call && raises?(call, known) } }.keys - names.keys
          return names if found.empty?

          found.each { |name| names[name] = true }
        end
      end
      private_class_method :own_call?, :stops_iteration?, :collect, :ending, :raising
    end
  end
end
