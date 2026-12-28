# frozen_string_literal: true

require "prism"
require_relative "unused_returns"

module Ripr
  module Core
    # Finds the methods that never return a value: every method with this name in the project ends with raise, or with a call of
    # such a method. A method that raises NotImplementedError does not count, because a subclass outside the project can define it.
    module RaisingMethods
      BUILT_IN = %i[exit exit! abort throw].freeze
      private_constant :BUILT_IN

      module_function

      def call(sources)
        endings = Hash.new { |methods, name| methods[name] = [] }
        sources.each_value { |source| collect(source, endings) }
        used = BUILT_IN.select { |name| sources.each_value.any? { |source| source.b.match?(/\b#{name}/n) } }
        names = raising(endings, used)
        return names if names.empty?

        pattern = /\bdef\s+(?:\w+\.)?(?:#{Regexp.union(names.keys.map { |name| name.to_s.b })})(?![\w?!])/n
        (UnusedReturns.project_files.grep(UnusedReturns::RUBY_FILES) - sources.keys).each do |path|
          source = File.binread(path) if File.file?(path)
          collect(source, endings) if source&.match?(pattern)
        end
        raising(endings, used)
      end

      def raises?(node, names)
        node.is_a?(Prism::CallNode) && (node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode)) && names.key?(node.name)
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
      private_class_method :collect, :ending, :raising
    end
  end
end
