# frozen_string_literal: true

require "prism"

module Ripr
  module Engine
    module TestDeclarations
      def self.standalone?(source, path:, test_files:)
        parsed = Prism.parse(source)
        return false if parsed.failure?

        nodes = parsed.value.statements&.body || []
        declarations = nodes.drop_while { |node| ordinary_import?(node, path, test_files) }
        !declarations.empty? && declarations.all? do |node|
          minitest_class?(node, examples_only: true) || rspec_group?(node, receiver: "RSpec")
        end
      end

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

      # Whether Ruby and the framework do nothing else when a class or group declares one more test.
      def self.separate_tests?(framework)
        return safe_registration?(framework, []) if framework == "rspec"

        defined?(::Minitest::Runnable) && ::Minitest::Runnable.runnables.all? { |klass| klass.method(:method_added).owner == Module }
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
        [nil, "RSpec"].include?(node.receiver&.location&.slice) && %i[describe context].include?(node.name) &&
          node.block.is_a?(Prism::BlockNode)
      end

      def self.example?(node)
        node.is_a?(Prism::CallNode) && !node.receiver && %i[it example specify].include?(node.name) &&
          (node.arguments.nil? || literal_argument(node)) && node.block.is_a?(Prism::BlockNode)
      end

      def self.literal_require(node)
        literal_argument(node) if node.is_a?(Prism::CallNode) && !node.receiver && !node.block && node.name == :require
      end

      def self.minitest_class?(node, examples_only: false)
        node.is_a?(Prism::ClassNode) && node.constant_path.is_a?(Prism::ConstantReadNode) &&
          %w[Minitest::Test ActiveSupport::TestCase].include?(node.superclass&.location&.slice) &&
          node.body.is_a?(Prism::StatementsNode) && node.body.body.all? { |child| minitest_method?(child, examples_only:) }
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

      def self.ordinary_import?(node, path, test_files)
        return true if %w[minitest minitest/autorun rspec rspec/autorun].include?(literal_require(node))
        return false unless node.is_a?(Prism::CallNode) && !node.receiver && !node.block && node.name == :require_relative

        name = literal_argument(node)
        return false unless name

        feature = File.expand_path(name, File.dirname(path))
        feature = "#{feature}.rb" if File.extname(feature).empty?
        File.file?(feature) && !test_files.include?(File.realpath(feature))
      rescue SystemCallError, ArgumentError
        false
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
      private_class_method :test_locations, :tests, :test_class?, :example_group?, :example?, :ordinary_import?, :minitest_method?,
                           :literal_argument, :standard_hook?, :loaded_constant
    end
  end
end
