# frozen_string_literal: true

require "open3"

module Ripr
  module Engine
    module WorkerMemory
      module_function

      def limit
        available, rss = case RUBY_PLATFORM
                         when /linux/ then linux_memory
                         when /darwin/ then mac_memory
                         end
        [available / rss, 1].max if available && rss&.positive?
      end

      def linux_memory
        available = number(read("/proc/meminfo"), /^MemAvailable:\s+(\d+) kB$/)
        rss = number(read("/proc/self/status"), /^VmRSS:\s+(\d+) kB$/)
        [[available && (available * 1024), cgroup_available].compact.min, rss && (rss * 1024)]
      end

      def cgroup_available
        path = read("/proc/self/cgroup")&.[](%r{^0::(/.*)$}, 1)
        return unless path && !path.split("/").include?("..")

        mounts = cgroup_mounts(path)
        mounts = [["/sys/fs/cgroup", path.delete_prefix("/")]] if mounts.empty?
        directories = mounts.flat_map do |mount, suffix|
          ancestors = [mount]
          suffix.split("/").each { |component| ancestors << File.join(ancestors.last, component) }
          ancestors
        end

        directories.uniq.filter_map do |directory|
          maximum = Integer(read(File.join(directory, "memory.max")).to_s, 10, exception: false)
          next unless maximum

          current = Integer(read(File.join(directory, "memory.current")).to_s, 10, exception: false)
          maximum - current if current
        end.min
      end

      def cgroup_mounts(path)
        read("/proc/self/mountinfo").to_s.lines.filter_map do |line|
          entry, filesystem = line.split(" - ", 2)
          next unless filesystem&.split&.first == "cgroup2"

          root, mount = entry.split[3, 2]
          next unless root&.start_with?("/") && mount&.start_with?("/")

          root = unescape_mountinfo(root)
          prefix = "#{root.delete_suffix('/')}/"
          next unless path == root || path.start_with?(prefix)

          [unescape_mountinfo(mount), path == root ? "" : path.delete_prefix(prefix)]
        end
      end

      def unescape_mountinfo(field)
        field.gsub(/\\(040|011|012|134)/) { Regexp.last_match(1).to_i(8).chr }
      end

      def mac_memory
        stats = command("/usr/bin/vm_stat")
        size = number(stats, /page size of (\d+) bytes/)
        free = number(stats, /^Pages free:\s+(\d+)\./)
        reclaimable = %w[inactive speculative].sum { |kind| number(stats, /^Pages #{kind}:\s+(\d+)\./).to_i }
        rss = Integer(command("/bin/ps", "-o", "rss=", "-p", Process.pid.to_s).to_s, 10, exception: false)
        [size && free && (size * (free + reclaimable)), rss && (rss * 1024)]
      end

      def number(output, pattern)
        output&.[](pattern, 1)&.to_i
      end

      def command(*)
        output, status = Open3.capture2(*, err: File::NULL)
        output if status.success?
      rescue SystemCallError
        nil
      end

      def read(path)
        File.binread(path)
      rescue SystemCallError
        nil
      end
    end
  end
end
