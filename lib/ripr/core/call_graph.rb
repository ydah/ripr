# frozen_string_literal: true

require "digest"
require "prism"

module Ripr
  module Core
    class CallGraph
      STRUCTURAL_NODES = %i[def_node class_node module_node singleton_class_node pre_execution_node post_execution_node].freeze
      DEFERRED_NODES = %i[block_node lambda_node].freeze

      # Code that can observe its own line numbers, so that moving a method may change its behavior.
      LINE_READS = /\b(?:__LINE__|caller|caller_locations|source_location|backtrace|backtrace_locations|lineno)\b/n

      # Comments that Ruby or ripr read.
      DIRECTIVES = /\A#!|ripr:|coding|frozen[_-]string[_-]literal|warn[_-]|shareable[_-]constant/ni
      private_constant :DIRECTIVES

      attr_reader :structure_hash

      def initialize(sources, settings = {})
        @files = {}
        @hashes = {}
        @lines = {}
        @entries = {}
        @deferred_methods = []
        tests = Dir.glob(settings.fetch(:tests, [])).select { |path| path.end_with?(".rb") && File.file?(path) }
        @line_sensitive = (sources.values + tests.map { |path| File.binread(path) }).any? { |source| source.b.match?(LINE_READS) }
        layouts = sources.sort.map { |path, source| inventory(path, source) }
        @structure_hash = Digest::SHA256.hexdigest(Marshal.dump(layouts)) unless layouts.include?(nil)
      end

      def signature(dependencies)
        return unless structure_hash && dependencies.is_a?(Array) &&
                      dependencies.all? { |key| key.is_a?(String) && @hashes.key?(key) }

        @hashes.slice(*dependencies)
      end

      def method_hashes
        @hashes.dup.freeze
      end

      def deferred_methods
        @deferred_methods.dup.freeze
      end

      def source_path(path)
        @files[path]
      end

      def methods_at(path, line, name)
        @lines.fetch(path).fetch(line, []).select { |key| key.end_with?(":#{name}") }
      end

      # The methods whose bodies can change without a change of the structure, by the offset of the definition.
      def entries(path)
        @entries.fetch(path, {})
      end

      private

      def inventory(path, source)
        parsed = Prism.parse(source, filepath: path)
        return if parsed.failure?

        path = path.dup.freeze
        @files[path] = @files[File.expand_path(path)] = path
        @files[File.realpath(path)] = path if File.file?(path)
        @lines[path] = {}
        @entries[path] = {}
        sections = [path]
        cursor = 0
        comments = @line_sensitive ? [] : comment_lines(parsed, source)
        methods = editable_methods(parsed.value, source).sort_by { |node, _| node.location.start_offset }
        methods.each_with_index do |(node, kind, finish), index|
          location = node.body.location
          definition = node.location
          sections << without_comments(source, comments, cursor, location.start_offset)
          sections << [definition.start_line, location.start_line, location.end_line] if @line_sensitive
          cursor = finish
          key = "#{path.bytesize}:#{path}:#{index}:#{node.name}".freeze
          @hashes[key] = Digest::SHA256.hexdigest(source.byteslice(location.start_offset...finish)).freeze
          @entries[path][definition.start_offset] = key
          @deferred_methods << key if kind == :deferred
          (definition.start_line..definition.end_line).each { |line| (@lines[path][line] ||= []) << key }
        end
        sections << without_comments(source, comments, cursor, source.bytesize)
      end

      # The ranges of the comments that have their own lines. After a line that ends with a backslash, a comment ends the statement.
      def comment_lines(parsed, source)
        parsed.comments.filter_map do |comment|
          location = comment.location
          indentation = location.start_line_slice
          next if !comment.is_a?(Prism::InlineComment) || !indentation.strip.empty? || location.slice.b.match?(DIRECTIVES)

          start = location.start_offset - indentation.bytesize
          start..location.end_offset unless source.byteslice([start - 3, 0].max...start).b.match?(/\\\r?\n\z/n)
        end
      end

      def without_comments(source, comments, start, finish)
        text = +"".b
        index = comments.bsearch_index { |range| range.begin >= start } || comments.length
        while (range = comments[index]) && range.end < finish
          text << source.byteslice(start...range.begin).b
          start = range.end + 1
          index += 1
        end
        text << source.byteslice(start...finish).b
      end

      def editable_methods(root, source)
        methods = []
        pending = [root]
        until pending.empty?
          node = pending.pop
          if node.is_a?(Prism::DefNode)
            finish = body_end(node, source)
            kind = finish && method_body_kind(node, finish)
            methods << [node, kind, finish] if kind
          else
            pending.concat(node.compact_child_nodes)
          end
        end
        methods
      end

      # The text of a heredoc follows the location of the body. If the definition ends in the line of the opening, it even follows the
      # definition. Then the rest of the line must be empty, because other code there can have a heredoc too.
      def body_end(definition, source)
        return unless definition.body

        finish = definition.body.location.end_offset
        return finish unless definition.location.slice.b.include?("<<")

        definition.body.breadth_first_search do |node|
          heredoc = node.respond_to?(:opening_loc) && node.opening_loc&.slice&.start_with?("<<")
          finish = [finish, node.closing_loc.end_offset].max if heredoc
          false
        end
        limit = definition.location.end_offset
        return finish if finish <= limit

        alone = source.byteslice(limit...finish).lines.first.strip.empty? && !definition.location.start_line_slice.include?("<<")
        finish if alone
      end

      def method_body_kind(definition, finish)
        body = definition.body
        return if body.is_a?(Prism::BeginNode) && body.statements.nil?
        return unless definition.receiver.nil? || definition.receiver.is_a?(Prism::SelfNode)

        location = body.location
        kind = :inline
        pending = [body]
        until pending.empty?
          node = pending.pop
          return if STRUCTURAL_NODES.include?(node.type) || node.location.start_offset < location.start_offset ||
                    node.location.end_offset > finish

          kind = :deferred if DEFERRED_NODES.include?(node.type)
          pending.concat(node.compact_child_nodes)
        end
        kind
      end
    end
  end
end
