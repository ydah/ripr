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
        editable_methods(parsed.value).sort_by { |node, _| node.location.start_offset }.each_with_index do |(node, kind), index|
          location = node.body.location
          definition = node.location
          sections << source.byteslice(cursor...location.start_offset)
          sections << [definition.start_line, location.start_line, location.end_line] if @line_sensitive
          cursor = location.end_offset
          key = "#{path.bytesize}:#{path}:#{index}:#{node.name}".freeze
          @hashes[key] = Digest::SHA256.hexdigest(location.slice).freeze
          @entries[path][definition.start_offset] = key
          @deferred_methods << key if kind == :deferred
          (definition.start_line..definition.end_line).each { |line| (@lines[path][line] ||= []) << key }
        end
        sections << source.byteslice(cursor..)
      end

      def editable_methods(root)
        methods = []
        pending = [root]
        until pending.empty?
          node = pending.pop
          if node.is_a?(Prism::DefNode)
            kind = method_body_kind(node)
            methods << [node, kind] if kind
          else
            pending.concat(node.compact_child_nodes)
          end
        end
        methods
      end

      def method_body_kind(definition)
        body = definition.body
        return if body.is_a?(Prism::BeginNode) && body.statements.nil?
        return unless body && (definition.receiver.nil? || definition.receiver.is_a?(Prism::SelfNode))

        location = body.location
        kind = :inline
        pending = [body]
        until pending.empty?
          node = pending.pop
          return if STRUCTURAL_NODES.include?(node.type) || node.location.start_offset < location.start_offset ||
                    node.location.end_offset > location.end_offset ||
                    (node.respond_to?(:opening_loc) && node.opening_loc&.slice&.start_with?("<<"))

          kind = :deferred if DEFERRED_NODES.include?(node.type)
          pending.concat(node.compact_child_nodes)
        end
        kind
      end
    end
  end
end
