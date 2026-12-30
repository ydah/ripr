# frozen_string_literal: true

require "digest"
require "prism"
require_relative "instrumenter"
require_relative "operators"
require_relative "raising_methods"

module Ripr
  module Core
    class Analyzer
      OPERATORS = Operators::NAMES
      CASE_LITERAL_NODES = [Prism::StringNode, Prism::SymbolNode, Prism::IntegerNode, Prism::TrueNode, Prism::FalseNode,
                            Prism::NilNode].freeze
      CLASS_CONSTRUCTORS = { "Class" => :new, "Module" => :new, "Struct" => :new, "Data" => :define }.freeze
      private_constant :CASE_LITERAL_NODES, :CLASS_CONSTRUCTORS

      def self.call(source, path, operators: OPERATORS, arid_callees: %w[logger.* puts pp warn], static: false, skipped: nil,
                    unused_returns: {}, raising_methods: {})
        new(source, path, operators, arid_callees, static, skipped, unused_returns, raising_methods).call
      end

      def initialize(source, path, operators, arid_callees, static, skipped, unused_returns, raising_methods)
        @source = source
        @path = path
        @operators = operators
        @extended = @operators.intersect?(Operators::EXTRA_NAMES)
        @include_static = static
        @file_hash = Digest::SHA256.hexdigest(source) if static
        @arid_callees = arid_callees
        @sites = {}
        @mutants = []
        @warnings = []
        @skipped = skipped
        @unused_returns = unused_returns
        @raising_methods = raising_methods
        @subjects = Hash.new(0)
        @static = 0
        @disabled = {}
        @rewrites = {}
      end

      def call
        parsed = Prism.parse(@source)
        @source = parsed.source.source
        if parsed.failure?
          error = parsed.errors.first
          @warnings << "#{@path}:#{error.location.start_line}: skipped a file with a syntax error: #{error.message}"
          parsed.errors.each { |error| skip(error.location, "parse error: #{error.message}") } if @skipped
        else
          code = @source.b
          parsed.comments.each do |comment|
            disable(comment)
            location = comment.location
            code[location.start_offset, location.length] = " " * location.length
          end
          @pure = !code.force_encoding(@source.encoding).match?(/\b(using|refine)\b/)
          @patterns = pattern_nodes(parsed.value)
          discover(parsed.value, [], false, @include_static ? "root" : nil)
        end
        { source: @source, sites: @sites.values, mutants: @mutants, warnings: @warnings, static: @static }
      end

      private

      def children(node)
        node.deconstruct_keys(nil).flat_map do |field, value|
          if value.is_a?(Prism::Node)
            [[field.to_s, value]]
          elsif value.is_a?(Array)
            value.each_with_index.filter_map { |child, index| ["#{field}.#{index}", child] if child.is_a?(Prism::Node) }
          else
            []
          end
        end
      end

      def discover(node, namespace, singleton, ast_path = nil, parent = nil)
        return if excluded?(node, namespace)

        case node
        when Prism::ClassNode, Prism::ModuleNode
          name = node.constant_path.location.slice
          namespace = name.start_with?("::") ? [name.delete_prefix("::")] : [*namespace, name]
          discover(node.body, namespace, false, ast_path && "#{ast_path}.body", node) if node.body
        when Prism::SingletonClassNode
          discover(node.body, namespace, true, ast_path && "#{ast_path}.body", node) if node.body
        when Prism::DefNode
          check_syntax_within(node) { discover_body(node, node.body, namespace, node.receiver || singleton, node.name) }
        when Prism::LambdaNode
          discover_body(node, node.body, namespace, singleton, "<lambda>")
        else
          discover_static(node, namespace, singleton, ast_path, parent)
          deferred = deferred_name(node)
          block_namespace = constant_namespace(node, parent, namespace)
          children(node).each do |field, child|
            if deferred && field == "block"
              discover_body(node, child.body, namespace, singleton, deferred)
            elsif block_namespace && field == "block"
              discover(child, block_namespace, false, ast_path && "#{ast_path}.#{field}", node)
            else
              discover(child, namespace, singleton, ast_path && "#{ast_path}.#{field}", node)
            end
          end
        end
      end

      def discover_body(node, body, namespace, singleton, name)
        owner = namespace.empty? ? "Object" : namespace.join("::")
        subject = "#{owner}#{singleton ? '.' : '#'}#{name}"
        @subjects[subject] += 1
        return unless body

        subject += "[#{@subjects[subject]}]" if @subjects[subject] > 1
        outer = @method
        @method = node
        location = node.location
        # The text of a heredoc can continue after the end of the definition.
        text_end = heredocs(node).map(&:closing_loc).select { |closing| closing.end_offset > location.end_offset }.max_by(&:end_offset)
        source = text_end ? location.slice + @source.byteslice(location.end_offset...text_end.end_offset) : location.slice
        context = { subject: subject, method_hash: Digest::SHA256.hexdigest(source),
                    method_start: location.start_line, method_end: text_end&.start_line || location.end_line }
        walk(body, "body", context, 0)
        @method = outer
        last = body.body.last if body.is_a?(Prism::StatementsNode)
        return unless last

        reason = if (discarded = discarded_return(name, singleton)) then "#{discarded} return value is discarded"
                 elsif node.is_a?(Prism::DefNode) && @unused_returns.key?(name) then "no caller uses the return value"
                 elsif RaisingMethods.raises?(last, @raising_methods) then "#{last.name} never returns"
                 elsif RaisingMethods.endless_loop?(last) then "the loop ends only with return or an exception"
                 elsif RaisingMethods.nil_value?(last, @raising_methods) then "the value is always nil"
                 end
        return contextual_variants("return_nil", last, "body.return", context) unless reason

        skip(last.location, reason) if @operators.include?("return_nil")
      end

      def discarded_return(name, singleton)
        return "initialize" if name == :initialize && !singleton

        "assignment method" if name.is_a?(Symbol) && name.end_with?("=") && !%i[== != <= >= ===].include?(name)
      end

      def constant_namespace(node, parent, namespace)
        return unless node.is_a?(Prism::CallNode) && node.block.is_a?(Prism::BlockNode) && node.receiver &&
                      CLASS_CONSTRUCTORS[node.receiver.location.slice.delete_prefix("::")] == node.name &&
                      (parent.is_a?(Prism::ConstantWriteNode) || parent.is_a?(Prism::ConstantPathWriteNode))

        name = parent.is_a?(Prism::ConstantWriteNode) ? parent.name.to_s : parent.target.location.slice
        name.start_with?("::") ? [name.delete_prefix("::")] : [*namespace, name]
      end

      def define_method_block?(node)
        node.is_a?(Prism::CallNode) && node.name == :define_method && node.block.is_a?(Prism::BlockNode)
      end

      def deferred_name(node)
        return unless node.is_a?(Prism::CallNode) && node.block.is_a?(Prism::BlockNode)

        case node.name
        when :define_method
          argument = node.arguments&.arguments&.first
          name = argument.unescaped if argument.is_a?(Prism::SymbolNode) || argument.is_a?(Prism::StringNode)
          "#{name}<define_method>"
        when :lambda, :proc
          receiver = node.receiver
          "<#{node.name}>" if receiver.nil? || receiver.is_a?(Prism::SelfNode) || %w[Kernel ::Kernel].include?(receiver.location.slice)
        when :new
          "<proc>" if %w[Proc ::Proc].include?(node.receiver&.location&.slice)
        end
      end

      def discover_static(node, namespace, singleton, ast_path, parent)
        variants = operator_variants(node, parent)
        unless @include_static
          @static += variants.length
          skip_static(node, variants) if @skipped
          return
        end

        owner = namespace.empty? ? "Object" : namespace.join("::")
        suffix = singleton ? "<singleton-body>" : "<load>"
        context = { subject: "#{owner}::#{suffix}", method_hash: @file_hash, method_start: node.location.start_line,
                    method_end: node.location.end_line, static: true }
        variants.each do |operator, replacement, _, location|
          if @operators.include?(operator)
            add(node, ast_path, operator, replacement, location, context)
          else
            @static += 1
          end
        end
        contextual_variants("condition_negation", node, ast_path, context)
        contextual_variants("case_when", node, ast_path, context)
        contextual_variants("case_in", node, ast_path, context)
      end

      def walk(node, ast_path, context, depth, parent = nil)
        return discover(node, context[:subject].split(/[.#]/).first.split("::"), false) if node.is_a?(Prism::DefNode)
        return if excluded?(node)

        operator_variants(node, parent).each do |operator, replacement, _, location|
          if operator == "boolean_connector" && depth >= 3
            skip(location, "boolean connector exceeds the mutation depth limit") if @operators.include?(operator)
            next
          end

          add(node, ast_path, operator, replacement, location, context)
        end
        contextual_variants("case_when", node, ast_path, context)
        contextual_variants("case_in", node, ast_path, context)
        contextual_variants("condition_negation", node, ast_path, context)
        if node.is_a?(Prism::StatementsNode) && @operators.include?("statement_removal")
          definition = Operators.fetch("statement_removal")
          node.body[0...-1].each_with_index do |statement, index|
            variants = definition.variants_for(statement)
            next if variants.empty?

            if arid?(statement)
              skip(statement.location, "statement removal suppressed by arid_callees")
              next
            end

            if declares_nil?(statement)
              skip(statement.location, "the first assignment of nil only declares the variable")
              next
            end

            emit_variants("statement_removal", variants, "#{ast_path}.body.#{index}", context)
          end
        end
        next_depth = depth + (node.is_a?(Prism::AndNode) || node.is_a?(Prism::OrNode) ? 1 : 0)
        condition = case_branch_condition(node, parent) if node.is_a?(Prism::WhenNode) && parent.is_a?(Prism::CaseNode)
        children(node).each do |field, child|
          if field == "block" && define_method_block?(node)
            discover_body(node, child.body, context[:subject].split(/[.#]/).first.split("::"), false, deferred_name(node))
          else
            child_context = condition && field == "statements" ? context.merge(branch_condition: condition) : context
            walk(child, "#{ast_path}.#{field}", child_context, next_depth, node)
          end
        end
      end

      # Ruby sets a variable to nil before its first assignment, also if that assignment does not run.
      def declares_nil?(statement)
        names = []
        while statement.is_a?(Prism::LocalVariableWriteNode)
          names << statement.name
          first ||= statement.location.start_offset
          statement = statement.value
        end
        return false unless names.any? && statement.is_a?(Prism::NilNode)

        start = @method.location.start_offset
        before = @source.byteslice(start, first - start)
        !@method.location.slice.b.match?(/\b(?:while|until|for|retry|redo)\b/n) &&
          names.none? { |name| before.b.match?(/(?<!\w)#{Regexp.escape(name.to_s.b)}(?!\w)/n) }
      end

      def case_branch_condition(branch, parent)
        return unless (1..8).cover?(branch.conditions.size)

        expression = case_fragment(parent.predicate)
        return unless expression

        patterns = branch.conditions.filter_map { |node| case_fragment(node) if CASE_LITERAL_NODES.include?(node.class) }
        return unless patterns.size == branch.conditions.size

        { "expression" => expression, "patterns" => patterns.freeze }.freeze
      end

      def case_fragment(node)
        return unless node

        slice = node.location.slice
        return unless slice.bytesize <= 120 && slice.valid_encoding? && !slice.match?(/[[:cntrl:]]/)

        return if heredocs(node).any?

        slice.encode(Encoding::UTF_8).freeze
      rescue EncodingError
        nil
      end

      def heredocs(node)
        return [] unless node.location.slice.b.include?("<<")

        found = []
        node.breadth_first_search do |part|
          found << part if part.respond_to?(:opening_loc) && part.opening_loc&.slice&.start_with?("<<")
          false
        end
        found
      end

      # The body of a heredoc can follow the statement, where it needs its opening.
      def removed_statement(node)
        range = node.location.start_offset...node.location.end_offset
        openings = heredocs(node).filter_map do |heredoc|
          heredoc.opening_loc if range.cover?(heredoc.opening_loc.start_offset) && !range.cover?(heredoc.closing_loc.start_offset)
        end
        openings.empty? ? "nil" : "(#{openings.sort_by(&:start_offset).map(&:slice).join('; ')}; nil)"
      end

      def operator_variants(node, parent)
        variants = Operators.for(node, extended: @extended, parent: parent)
        return variants unless @patterns.key?(node.node_id)

        skip(node.location, "pattern requires its original syntax") if variants.any? { |operator, *| @operators.include?(operator) }
        []
      end

      def pattern_nodes(root)
        nodes = {}
        pending = [[root, false]]
        until pending.empty?
          node, pattern = pending.pop
          nodes[node.node_id] = true if pattern
          children(node).each do |field, child|
            child_pattern = case node
                            when Prism::InNode, Prism::MatchPredicateNode, Prism::MatchRequiredNode then field == "pattern"
                            when Prism::PinnedExpressionNode then false
                            when Prism::IfNode, Prism::UnlessNode then pattern && field != "predicate"
                            else pattern
                            end
            pending << [child, child_pattern]
          end
        end
        nodes
      end

      def contextual_variants(operator, node, ast_path, context)
        return unless @operators.include?(operator)
        return if operator == "condition_negation" && equality_condition?(node)

        emit_variants(operator, Operators.fetch(operator).variants_for(node), ast_path, context)
      end

      def equality_condition?(node)
        return false unless @operators.include?("comparison") && Operators.fetch("condition_negation").matcher.call(node, nil)

        predicate = node.predicate
        predicate.is_a?(Prism::CallNode) && %i[== !=].include?(predicate.name) &&
          !Operators.fetch("comparison").variants_for(predicate).empty?
      end

      def emit_variants(operator, variants, ast_path, context)
        variants.each do |node, suffix, replacement, location|
          path = suffix ? "#{ast_path}.#{suffix}" : ast_path
          add(node, path, operator, replacement, location, context)
        end
      end

      def excluded?(node, namespace = [])
        if node.is_a?(Prism::DefinedNode)
          skip(node.value.location, "defined? operand requires its original syntax")
          return true
        end

        receiver = case node
                   when Prism::DefNode then node.receiver
                   when Prism::SingletonClassNode then node.expression
                   end
        return false if receiver.nil? || receiver.is_a?(Prism::SelfNode)
        return false if receiver.is_a?(Prism::ConstantReadNode) && namespace.last&.split("::")&.last == receiver.name.to_s

        @warnings << "#{@path}:#{node.location.start_line}: skipped unsupported singleton receiver"
        skip(node.location, "unsupported singleton receiver")
        true
      end

      def skip_static(node, variants)
        reason = "load-time expression requires --static"
        skip(node.location, reason) if variants.any? { |operator, *| @operators.include?(operator) }
        %w[condition_negation case_when].each do |operator|
          next unless @operators.include?(operator)

          Operators.fetch(operator).variants_for(node).each { |variant| skip(variant.first.location, reason) }
        end
      end

      def skip(location, reason)
        @skipped&.push([@path, location.start_line, location.start_character_column + 1, reason])
      end

      def arid?(node)
        if node.is_a?(Prism::CallNode)
          receiver = node.receiver&.location&.slice
          callees = receiver ? ["#{receiver}.#{node.name}", "#{receiver[/[^.:@$]+\z/]}.#{node.name}"] : [node.name.to_s]
          return true if @arid_callees.any? { |pattern| callees.any? { |callee| File.fnmatch?(pattern, callee) } }
        end

        node.compact_child_nodes.any? { |child| arid?(child) }
      end

      def disable(comment)
        match = comment.location.slice.match(/#\s*ripr:disable-(line|next-line)\s*(.*?)\s*(?:--\s*(.*))?$/)
        return unless match

        line = comment.location.start_line + (match[1] == "next-line" ? 1 : 0)
        @disabled[line] = [match[2].split(/[\s,]+/), match[3] || "inline disable"]
      end

      def add(node, ast_path, operator, replacement, location, context)
        return unless @operators.include?(operator)

        definition = Operators.fetch(operator)
        key = "#{@path}::#{context.fetch(:subject)}::#{ast_path}::#{operator}"
        full_id = "#{key}::#{replacement}"
        original = node.location.slice
        offset = location.start_offset - node.location.start_offset
        mutated = if definition.instrument_template == :removal then removed_statement(node)
                  else definition.rewrite(original, Operators.same_base(node, replacement), offset, location.length)
                  end
        rewrite = [node.location.start_offset, node.location.end_offset, mutated]
        return if @rewrites.key?(rewrite)

        @rewrites[rewrite] = true
        reason = @disabled[node.location.start_line]
        accepted = reason && (reason[0].empty? || reason[0].include?(operator)) ? reason[1] : nil
        mutant = context.merge(id: Digest::SHA256.hexdigest(full_id)[0, 10], full_id: full_id, site: key,
                               operator: operator, replacement: replacement, mode: definition.mode,
                               original: original, mutated: mutated,
                               accepted: accepted, start_offset: node.location.start_offset, end_offset: node.location.end_offset,
                               location: { file: @path, line: node.location.start_line,
                                           column: node.location.start_character_column + 1, end_line: node.location.end_line,
                                           end_column: node.location.end_character_column + 1 })
        if definition.instrument_template == :binary
          mutant[:original_operator] = node.name.to_s
          mutant[:fixed_operands] = [node.receiver, node.arguments.arguments.first].map { |operand| fixed_operand?(operand) }
        end
        if invalid_syntax?(mutant)
          return if definition.instrument_template == :pattern

          mutant[:invalid] = true
        end
        @mutants << mutant
        site = @sites[key] ||= { key: key, node: node, operator: operator, variants: [], pure: @pure }
        site[:variants] << mutant
      end

      # Parsing the whole file for each mutant takes most of the analysis time in a large file.
      def check_syntax_within(definition)
        outer = @definition
        source = definition.location.slice
        # A heredoc body can continue after the end of the definition.
        if definition.end_keyword_loc && !Prism.parse_failure?(source, encoding: @source.encoding)
          @definition = [source, definition.location.start_offset]
        end
        yield
      ensure
        @definition = outer
      end

      def invalid_syntax?(mutant)
        source, offset = @definition || [@source, 0]
        range = mutant.slice(:start_offset, :end_offset).transform_values { |position| position - offset }
        Prism.parse_failure?(Instrumenter.mutate(source, mutant.merge(range)), encoding: @source.encoding)
      end

      def fixed_operand?(node)
        node = node.body&.body&.last while node.is_a?(Prism::ParenthesesNode)
        node.nil? || node.static_literal? || node.is_a?(Prism::StringNode) || node.is_a?(Prism::SourceFileNode)
      end
    end
  end
end
