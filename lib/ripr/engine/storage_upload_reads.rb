# frozen_string_literal: true

require "rbconfig"

module Ripr
  module Engine
    class StorageUploadReads
      MAX_BYTES = 2 * 1024 * 1024
      FILE_PATH = File.instance_method(:path)
      FILE_STAT = File.instance_method(:stat)
      INSTANCE_OF = Object.instance_method(:instance_of?)
      Upload = Struct.new(:test, :bytes, :file, :offset, :complete)
      private_constant :Upload

      def self.start(root, sources, &opaque)
        return unless defined?(::ActiveStorage::Service::DiskService) && defined?(::StringIO)

        service = ::ActiveStorage::Service::DiskService
        upload = service.instance_method(:upload)
        spec = Gem.loaded_specs["activestorage"]
        path = File.join(spec.full_gem_path, "lib/active_storage/service/disk_service.rb") if spec
        return unless path && upload.owner == service && upload.source_location&.first == path

        reader = Digest::Instance.instance_method(:file).source_location&.first
        roots = [RbConfig::CONFIG.fetch("rubylibdir")]
        digest = Gem.loaded_specs["digest"]
        roots << File.join(digest.full_gem_path, "lib") if digest
        return unless roots.any? { |root| reader == File.join(root, "digest.rb") }

        new(root, sources, service, upload, reader, opaque)
      rescue ArgumentError, NameError
        nil
      end

      def initialize(root, sources, service, upload, reader, opaque)
        @root = root
        @sources = sources
        @service = service
        @opaque = opaque
        @digest_path = reader
        @string = ::StringIO.instance_method(:string)
        @position = ::StringIO.instance_method(:pos)
        @uploads = {}
        @trace = TracePoint.new(:call, :return) { |event| observe_upload(event) }
        @trace.enable(target: upload)
      end

      def close
        @trace.disable
      end

      def checksum_read?(event)
        state = @uploads[Fiber.current]&.last
        return false unless state && state.test == R.current_test && event.path == @digest_path &&
                            event.method_id == :read && event.defined_class == IO && INSTANCE_OF.bind_call(event.self, File)

        if event.event == :c_call
          return false unless state.file ? state.file.equal?(event.self) : generated_file?(event.self)

          state.file = event.self
        elsif event.event == :c_return && state.file.equal?(event.self)
          verify_read(state, event.return_value)
        else
          return false
        end
        true
      end

      private

      def observe_upload(event)
        fiber = Fiber.current
        if event.event == :call
          (@uploads[fiber] ||= []) << upload_input(event)
        else
          stack = @uploads[fiber]
          return unless stack

          state = stack.pop
          @opaque.call if state&.file && !state.complete
          @uploads.delete(fiber) if stack.empty?
        end
      end

      def upload_input(event)
        test = R.current_test
        return unless test && INSTANCE_OF.bind_call(event.self, @service) &&
                      !@string.source_location && !@position.source_location

        io = event.binding.local_variable_get(:io)
        return unless INSTANCE_OF.bind_call(io, ::StringIO)

        data = @string.bind_call(io)
        bytes = data.b.byteslice(@position.bind_call(io)..) if data.bytesize <= MAX_BYTES
        Upload.new(test, bytes, nil, 0, false) if bytes
      rescue ArgumentError, NameError, IOError
        nil
      end

      def generated_file?(file)
        path = FILE_PATH.bind_call(file)
        return false unless path.is_a?(String) && path.start_with?("#{@root}/tmp/") && !@sources.key?(path.delete_prefix("#{@root}/"))

        path == File.realpath(path) && FILE_STAT.bind_call(file).nlink == 1
      rescue SystemCallError, IOError, TypeError
        false
      end

      def verify_read(state, value)
        if value.nil? && state.offset == state.bytes.bytesize
          state.complete = true
        elsif value.is_a?(String) && value.b == state.bytes.byteslice(state.offset, value.bytesize)
          state.offset += value.bytesize
        else
          @opaque.call
        end
      end
    end
  end
end
