# frozen_string_literal: true

require "prism"

module Ripr
  module Engine
    module TestDeclarations
      GROUP_DECLARATIONS = %i[it example specify let let! subject subject! before after around].freeze
      CLASS_DECLARATIONS = %i[setup teardown private].freeze
      LITERALS = [Prism::ArrayNode, Prism::AssocNode, Prism::ConstantPathNode, Prism::ConstantReadNode, Prism::FalseNode, Prism::FloatNode,
                  Prism::HashNode, Prism::IntegerNode, Prism::KeywordHashNode, Prism::NilNode, Prism::RangeNode,
                  Prism::RegularExpressionNode, Prism::StringNode, Prism::SymbolNode, Prism::TrueNode].freeze
      private_constant :GROUP_DECLARATIONS, :CLASS_DECLARATIONS, :LITERALS

      # The part of a test file that runs when Ruby loads it, and the helpers of its tests. Tests in other files depend only on
      # this part, because the body of a test runs only with that test.
      def self.setup_source(source)
        source = source.b
        parsed = Prism.parse(source)
        return source if parsed.failure?

        magic = parsed.magic_comments.map { |comment| comment.key_loc.start_offset }
        comments = parsed.comments.map(&:location).reject do |location|
          magic.any? { |offset| offset.between?(location.start_offset, location.end_offset) }
        end
        tests = test_locations(parsed.value.statements)
        kept = +"".b
        position = 0
        (tests + comments).sort_by(&:start_offset).each do |location|
          next if location.start_offset < position

          kept << source.byteslice(position...location.start_offset)
          position = location.end_offset
          # A comment on its own line goes with its line. Everything else goes with the space before it.
          if comments.include?(location) && kept.sub!(/(\A|\n)[ \t]*\z/, '\1')
            position += 1 if source.getbyte(position) == 10
          else
            kept.rstrip!
          end
        end
        kept << source.byteslice(position..)
      end

      # The files, modules, and shared groups that a test file loads, if it has no other effect on tests in other files. That is
      # the case when it only declares test classes that no other file names, or example groups.
      def self.contained_loads(source, path:, uses:)
        parsed = Prism.parse(source)
        return if parsed.failure?

        nodes = parsed.value.statements.body
        declarations = nodes.drop_while { |node| import(node, path) }
        return if declarations.empty?

        loads = nodes.take(nodes.size - declarations.size).map { |node| import(node, path) }
        declarations.each do |node|
          added = node.is_a?(Prism::ClassNode) ? class_loads(node, uses) : group_loads(node, top: true)
          return nil unless added

          loads.concat(added)
        end
        loads
      end

      def self.constant_names(source)
        source.b.scan(/\b[A-Z]\w*/n).uniq
      end

      # Whether only Ruby and gems, and no code of the project, act when a file declares a test class, group, or test.
      def self.unobserved?(framework, root: Dir.pwd)
        outside = ->(callable) { !callable.source_location&.first.to_s.start_with?("#{root}/", "#{File.realpath(root)}/") }
        if framework == "rspec"
          return false unless defined?(::RSpec) && ::RSpec.respond_to?(:configuration)

          config = ::RSpec.configuration
          repository = config.instance_variable_get(:@derived_metadata_blocks)
          return false unless config.respond_to?(:on_example_group_definition_callbacks) && repository.respond_to?(:items_and_filters)

          return (config.on_example_group_definition_callbacks + repository.items_and_filters.map(&:first)).all?(&outside)
        end
        return false unless defined?(::Minitest::Runnable)

        hooks = ::Minitest::Runnable.runnables.flat_map { |klass| [klass.method(:inherited), klass.method(:method_added)] }
        [Object.method(:const_added), *hooks].all? do |hook|
          hook = hook.super_method while hook && outside.call(hook)
          hook.nil?
        end
      end

      def self.import(node, path)
        return unless node.is_a?(Prism::CallNode) && !node.receiver && !node.block && (name = literal_argument(node))

        case node.name
        when :require then name
        when :require_relative then File.expand_path(name, File.dirname(path))
        end
      end

      def self.class_loads(node, uses)
        name = node.constant_path.location.slice.split("::").last
        return unless test_class?(node) && literal?(node.superclass) && uses.fetch(name, 0) == 1

        contained_statements(node.body) do |child|
          case child
          when Prism::DefNode then child.receiver ? nil : []
          when Prism::ConstantWriteNode then [] if literal?(child.value)
          when Prism::CallNode
            next [child.location.slice] if child.name == :include && !child.receiver

            [] if class_declaration?(child)
          end
        end
      end

      def self.class_declaration?(node)
        return node.name == :use_transactional_tests= && node.receiver.is_a?(Prism::SelfNode) if node.receiver
        return false if node.block.is_a?(Prism::BlockArgumentNode)

        node.name == :test ? !literal_argument(node).nil? : CLASS_DECLARATIONS.include?(node.name) && literals?(node)
      end

      def self.group_loads(node, top: false)
        return unless example_group?(node) && (!top || node.receiver) && literals?(node)

        contained_statements(node.block.body) do |child|
          next [] if child.is_a?(Prism::DefNode) && !child.receiver
          next unless child.is_a?(Prism::CallNode) && !child.receiver && literals?(child)

          case child.name
          when *GROUP_DECLARATIONS then child.block.is_a?(Prism::BlockNode) ? [] : nil
          when :describe, :context then group_loads(child)
          when :include, :include_context, :include_examples, :it_behaves_like, :it_should_behave_like
            child.block ? nil : [child.location.slice]
          end
        end
      end

      def self.contained_statements(statements, &)
        return [] unless statements
        return unless statements.is_a?(Prism::StatementsNode)

        loads = statements.body.map(&)
        loads.flatten unless loads.include?(nil)
      end

      def self.literals?(node)
        node.arguments.nil? || node.arguments.arguments.all? { |argument| literal?(argument) }
      end

      # Whether Ruby runs no method of the project to evaluate the expression.
      def self.literal?(node)
        node = node.receiver if node.is_a?(Prism::CallNode) && node.name == :freeze && !node.arguments && !node.block
        LITERALS.include?(node.class) && node.compact_child_nodes.all? { |child| literal?(child) }
      end

      def self.test_locations(statements)
        return [] unless statements.is_a?(Prism::StatementsNode)

        statements.body.flat_map do |node|
          case node
          when Prism::ModuleNode then test_locations(node.body)
          when Prism::ClassNode
            test_class?(node) ? tests(node.body) { |child| minitest_method?(child, examples_only: true) } : []
          when Prism::CallNode
            example_group?(node) ? tests(node.block.body) { |child| example?(child) } + test_locations(node.block.body) : []
          else []
          end
        end
      end

      def self.tests(statements, &)
        statements.is_a?(Prism::StatementsNode) ? statements.body.select(&).map(&:location) : []
      end

      # Other classes can have a method with the name of a test that code in another file calls.
      def self.test_class?(node)
        !node.superclass.nil? && [node.constant_path, node.superclass].any? { |name| name.location.slice.match?(/Test(?:s|Case)?\z/) }
      end

      def self.example_group?(node)
        node.is_a?(Prism::CallNode) && [nil, "RSpec"].include?(node.receiver&.location&.slice) &&
          %i[describe context].include?(node.name) && node.block.is_a?(Prism::BlockNode)
      end

      def self.example?(node)
        node.is_a?(Prism::CallNode) && !node.receiver && %i[it example specify].include?(node.name) &&
          (node.arguments.nil? || literal_argument(node)) && node.block.is_a?(Prism::BlockNode)
      end

      def self.literal_require(node)
        literal_argument(node) if node.is_a?(Prism::CallNode) && !node.receiver && !node.block && node.name == :require
      end

      def self.minitest_class?(node)
        node.is_a?(Prism::ClassNode) && node.constant_path.is_a?(Prism::ConstantReadNode) &&
          %w[Minitest::Test ActiveSupport::TestCase].include?(node.superclass&.location&.slice) &&
          node.body.is_a?(Prism::StatementsNode) && node.body.body.all? { |child| minitest_method?(child, examples_only: false) }
      end

      def self.rspec_group?(node, receiver: nil)
        return false unless node.is_a?(Prism::CallNode) && node.receiver&.location&.slice == receiver &&
                            %i[describe context].include?(node.name) && literal_argument(node) &&
                            node.block.is_a?(Prism::BlockNode) && !node.block.parameters && node.block.body.is_a?(Prism::StatementsNode)

        node.block.body.body.all? do |child|
          rspec_group?(child) ||
            (child.is_a?(Prism::CallNode) && !child.receiver && %i[it example specify].include?(child.name) &&
             literal_argument(child) && child.block.is_a?(Prism::BlockNode))
        end
      end

      def self.safe_registration?(framework, superclasses)
        if framework == "rspec"
          config = ::RSpec.configuration
          return false unless config.respond_to?(:on_example_group_definition_callbacks)

          callbacks = config.on_example_group_definition_callbacks
          return false unless callbacks.is_a?(Array) && callbacks.empty?

          repository = config.instance_variable_get(:@derived_metadata_blocks)
          return false unless repository.respond_to?(:items_and_filters)

          filters = repository.items_and_filters
          return filters.is_a?(Array) && filters.empty?
        end

        paths = %w[minitest activesupport].flat_map { |name| Gem.loaded_specs[name]&.full_require_paths || [] }
        roots = paths.filter_map { |path| "#{File.realpath(path)}/" if File.directory?(path) }
        return false unless standard_hook?(Object, :const_added, Module, [])

        superclasses.all? do |superclass|
          namespace, name = superclass.split("::")
          namespace = loaded_constant(Object, namespace)
          next false unless namespace.is_a?(Module)

          base = loaded_constant(namespace, name)
          next false unless base.is_a?(Class)

          standard_hook?(base, :inherited, Class, roots) && standard_hook?(base, :method_added, Module, roots)
        end
      rescue NameError, TypeError, SystemCallError
        false
      end

      def self.standard_hook?(receiver, name, native_owner, roots)
        hook = receiver.method(name)
        while (source = hook.source_location&.first)
          return false unless File.realpath(source).start_with?(*roots)

          hook = hook.super_method
          return false unless hook
        end
        hook.owner == native_owner && hook.original_name == name && hook.super_method.nil?
      end

      def self.loaded_constant(namespace, name)
        return if namespace.autoload?(name, false) || !namespace.const_defined?(name, false)

        namespace.const_get(name, false)
      end

      def self.minitest_method?(node, examples_only:)
        return !node.receiver && (!examples_only || node.name.start_with?("test_")) if node.is_a?(Prism::DefNode)
        return false unless node.is_a?(Prism::CallNode) && !node.receiver && node.block.is_a?(Prism::BlockNode)
        return true if node.name == :test && literal_argument(node)

        !examples_only && %i[setup teardown].include?(node.name) && !node.arguments
      end

      def self.literal_argument(node)
        args = node.arguments&.arguments
        args.first.unescaped if args&.size == 1 && args.first.is_a?(Prism::StringNode)
      end
      private_class_method :import, :class_loads, :class_declaration?, :group_loads, :contained_statements, :literals?, :literal?,
                           :test_locations, :tests, :test_class?, :example_group?, :example?, :minitest_method?, :literal_argument,
                           :standard_hook?, :loaded_constant
    end
  end
end
