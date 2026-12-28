# frozen_string_literal: true

require "prism"

module Ripr
  module Core
    # Finds the methods whose return value no code uses: the project calls them, and each call discards the value or returns it
    # from another such method. A name counts for all methods with this name.
    class UnusedReturns
      RUBY_FILES = /(?:\.(?:rb|rake|ru|gemspec)|Rakefile)\z/
      # Any appearance of the name in these files counts as a use.
      OTHER_FILES = %r{\.(?:erb|haml|slim|jbuilder|builder|c|cc|cpp|rs|java)\z|\A(?:bin|exe)/[^/]+\z}
      EXCLUDED = %w[vendor node_modules tmp log coverage pkg storage public].freeze
      TEST_FILES = %r{(?:\A|/)(?:test|spec)/}
      ITERATORS = %i[each each_with_index each_value each_key each_pair each_slice each_entry reverse_each find_each find_in_batches
                     in_batches times upto downto step loop tap].freeze
      TRANSPARENT = %i[transaction with_lock synchronize].freeze
      HOOKS = /\A(?:(?:after|before)_\w+|validate|private|protected|public|module_function|private_class_method)\z/
      TEST_BLOCKS = /\A(?:test|it|specify|setup|teardown|before|after|should|context|describe|expect|travel\w*|freeze_time|
                          assert\w*|refute\w*|perform_enqueued\w*)\z/x
      private_constant(*(constants(false) - [:RUBY_FILES]))

      def self.call(sources)
        names = sources.flat_map { |source| source.b.scan(/\bdef\s+(?:self\.)?([a-z_]\w*[?!]?)/n).flatten }.uniq
        new.call(names.map(&:to_sym))
      end

      def self.project_files
        Dir.children(".").reject { |entry| entry.start_with?(".") || EXCLUDED.include?(entry) }.flat_map do |entry|
          File.directory?(entry) ? Dir.glob("**/*", base: entry).map { |path| "#{entry}/#{path}" } : [entry]
        end
      end

      def call(names)
        return {} if names.empty?

        files = self.class.project_files
        ruby, other = [RUBY_FILES, OTHER_FILES].map do |pattern|
          files.grep(pattern).select { |path| File.file?(path) }.to_h { |path| [path, File.binread(path)] }
        end
        other = other.except(*ruby.keys)
        @uses = {}
        until names.empty?
          @names = names.to_h { |name| [name, true] }
          names.each { |name| @uses[name] = [] }
          pattern = Regexp.union(names.map { |name| name.to_s.b })
          ruby.each { |path, source| visit(Prism.parse(source).value, [], path.match?(TEST_FILES)) if source.match?(pattern) }
          other.each_value { |source| source.scan(/[a-z_]\w*[?!]?/n) { |word| use(word, :used) } if source.match?(pattern) }
          names = names.select { |name| unused?(name) }.flat_map { |name| callers(name) }.uniq - @uses.keys
        end
        unused = @uses.keys.select { |name| unused?(name) }.to_h { |name| [name, true] }
        while (used = unused.keys.select { |name| callers(name).any? { |method| !unused.key?(method) } }).any?
          unused = unused.except(*used)
        end
        unused
      end

      private

      def unused?(name)
        @uses.fetch(name).any? { |_context, test| !test } && @uses.fetch(name).none? { |context, _test| context == :used }
      end

      def callers(name)
        @uses.fetch(name).filter_map { |context, _test| context.last if context.is_a?(Array) }
      end

      def use(name, context, test: false)
        name = name.to_sym
        @uses.fetch(name) << [context, test] if @names.key?(name)
      end

      def visit(node, parents, test)
        case node
        when Prism::CallNode then use(node.name, context(node, parents, test), test:) if @names.key?(node.name)
        when Prism::SuperNode, Prism::ForwardingSuperNode
          method = enclosing(parents, Prism::DefNode)
          use(method.name, context(node, parents, test), test:) if method
        when Prism::CallOperatorWriteNode, Prism::CallAndWriteNode, Prism::CallOrWriteNode then use(node.read_name, :used)
        when Prism::SymbolNode then use(node.unescaped, symbol_context(parents), test:) unless node.unescaped.empty?
        when Prism::StringNode then use(node.unescaped, :used) if node.unescaped.b.match?(/\A[a-z_]\w*[?!]?\z/n)
        end
        parents.push(node)
        node.compact_child_nodes.each { |child| visit(child, parents, test) }
        parents.pop
      end

      def enclosing(parents, type)
        parents.reverse_each.find { |parent| parent.is_a?(type) }
      end

      def symbol_context(parents)
        call = parents[-2]
        return :used unless call.is_a?(Prism::CallNode)
        return ITERATORS.include?(call.name) ? :discarded : :used if parents.last.is_a?(Prism::BlockArgumentNode)

        parents.last.is_a?(Prism::ArgumentsNode) && call.name.match?(HOOKS) ? :discarded : :used
      end

      # :discarded, :used, or the method that returns the value.
      def context(node, parents, test)
        (parents.size - 1).downto(0) do |index|
          parent = parents[index]
          case parent
          when Prism::StatementsNode then return :discarded unless parent.body.last.equal?(node)
          when Prism::IfNode, Prism::UnlessNode, Prism::CaseNode then return :used if parent.predicate.equal?(node)
          when Prism::WhenNode then return :used unless parent.statements.equal?(node)
          when Prism::AndNode, Prism::OrNode then return :used if parent.left.equal?(node)
          when Prism::WhileNode, Prism::UntilNode then return parent.predicate.equal?(node) ? :used : :discarded
          when Prism::ElseNode, Prism::ParenthesesNode, Prism::BeginNode then nil
          when Prism::RescueNode then return :used if parent.exceptions.any? { |exception| exception.equal?(node) }
          when Prism::EnsureNode, Prism::ProgramNode, Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode then return :discarded
          when Prism::ArgumentsNode then return :used unless parents[index - 1].is_a?(Prism::ReturnNode)
          when Prism::ReturnNode
            method = enclosing(parents.take(index), Prism::DefNode)
            return method ? returned(method, parents) : :used
          when Prism::DefNode then return returned(parent, parents)
          when Prism::BlockNode
            call = parents[index - 1]
            return :used unless call.is_a?(Prism::CallNode)
            return :discarded if discards_block?(call, test)
            return :used unless TRANSPARENT.include?(call.name)
          when Prism::CallNode then return :used unless parent.block.equal?(node)
          else return :used
          end
          node = parent
        end
        :discarded
      end

      def discards_block?(call, test)
        ITERATORS.include?(call.name) || call.name.match?(/\A(?:after|before)_/) || (test && call.name.match?(TEST_BLOCKS))
      end

      def returned(method, parents)
        type = enclosing(parents.take_while { |parent| !parent.equal?(method) }, Prism::ClassNode)
        return :discarded if method.name == :perform && type&.superclass && type.superclass.location.slice.end_with?("Job")

        [:method, method.name]
      end
    end
  end
end
