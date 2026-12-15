# frozen_string_literal: true

require "fileutils"
require "etc"
require "net/http"
require "open3"
require "pathname"
require "rbconfig"
require "socket"
require "time"
require "uri"

require "lx"

module Lx
  Result = Data.define(:stdout, :stderr, :status) do
    def success?
      status.success?
    end
  end

  class CommandRunner
    def available?(command, cwd: nil)
      if command.include?(File::SEPARATOR)
        path = Pathname(command)
        path = Pathname(cwd).join(path) unless path.absolute?
        return path.file? && path.executable?
      end

      ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).any? do |directory|
        path = Pathname(directory).join(command)
        path.file? && path.executable?
      end
    end

    def capture(*command, env: {}, chdir: nil)
      options = {}
      options[:chdir] = chdir.to_s if chdir
      stdout, stderr, status = Open3.capture3(env, *command, **options)
      Result.new(stdout, stderr, status)
    end

    def run!(*command, env: {}, chdir: nil, output: $stdout)
      result = capture(*command, env:, chdir:)
      output.print(result.stdout)
      output.print(result.stderr)
      return result if result.success?

      raise CommandError, "Command failed (#{result.status.exitstatus}): #{command.join(' ')}"
    end
  end

  class ProcessBackend
    ProcessInfo = Data.define(:group_id, :start_ticks, :state)

    def initialize(proc_root: Pathname("/proc"), boot_id_path: Pathname("/proc/sys/kernel/random/boot_id"))
      @proc_root = Pathname(proc_root)
      @boot_id_path = Pathname(boot_id_path)
    end

    def spawn(command:, env:, cwd:, log_path:)
      FileUtils.mkdir_p(log_path.dirname)
      log = File.open(log_path, "a")
      log.sync = true
      log.puts("\n==> #{Time.now}: #{command.join(' ')}")
      supervisor = Pathname(__dir__).join("process_supervisor.rb")
      pid = Process.spawn(env, RbConfig.ruby, supervisor.to_s, "--", *command,
                          chdir: cwd.to_s, in: File::NULL, out: log, err: log, pgroup: true)
      Process.detach(pid)
      pid
    ensure
      log&.close
    end

    def alive?(pid)
      Process.kill(0, pid)
      true
    rescue Errno::ESRCH
      false
    rescue Errno::EPERM
      true
    end

    def identity(pid)
      info = process_info(pid)
      return nil unless info

      "proc-v1:#{@boot_id_path.read.strip}:#{pid}:#{info.group_id}:#{info.start_ticks}"
    rescue Errno::ENOENT, Errno::EACCES, Errno::EIO
      nil
    end

    def legacy_identity(pid)
      output, status = Open3.capture2({ "LC_ALL" => "C" }, "ps", "-p", pid.to_s, "-o", "lstart=")
      status.success? ? output.strip : nil
    end

    def started_at_matches?(pid, recorded_at)
      info = process_info(pid)
      return false unless info && recorded_at

      ticks_per_second = Etc.sysconf(Etc::SC_CLK_TCK)
      uptime = Float(@proc_root.join("uptime").read.split.first)
      process_started_at = Time.now.to_f - uptime + info.start_ticks.to_f / ticks_per_second
      (Time.parse(recorded_at).to_f - process_started_at).between?(-0.1, 2.5)
    rescue ArgumentError, TypeError, SystemCallError
      false
    end

    def group_id(pid)
      process_info(pid)&.group_id
    end

    def group_alive?(group_id)
      return false unless group_id&.positive?

      Process.kill(0, -group_id)
      true
    rescue Errno::ESRCH
      false
    rescue Errno::EPERM
      true
    end

    def signal(pid, name)
      # The supervisor relays signals while it still owns the process group ID.
      Process.kill(name == "KILL" ? "USR1" : name, pid)
    rescue Errno::ESRCH
      nil
    end

    def signal_group(group_id, name)
      return unless group_id&.positive?

      Process.kill(name, -group_id)
    rescue Errno::ESRCH
      nil
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def sleep(seconds)
      Kernel.sleep(seconds)
    end

    private

    def process_info(pid)
      stat = @proc_root.join(pid.to_s, "stat").read
      closing_paren = stat.rindex(")")
      return nil unless closing_paren

      fields = stat[(closing_paren + 1)..].split
      ProcessInfo.new(Integer(fields.fetch(2)), fields.fetch(19), fields.fetch(0))
    rescue Errno::ENOENT, Errno::EACCES, Errno::EIO, ArgumentError, IndexError
      nil
    end
  end

  class PortProbe
    def unix_open?(path)
      Addrinfo.unix(path).connect(timeout: 0.2) { true }
    rescue Errno::ENOENT, Errno::ECONNREFUSED
      false
    end

    def open?(host, port)
      Socket.tcp(host, port, connect_timeout: 0.2) { true }
    rescue SystemCallError, IOError
      false
    end
  end

  class HealthProbe
    def healthy?(url)
      uri = URI.parse(url)
      response = Net::HTTP.start(
        uri.host,
        uri.port,
        use_ssl: uri.scheme == "https",
        open_timeout: 0.5,
        read_timeout: 1
      ) { |http| http.get(uri.request_uri) }
      response.code.to_i.between?(200, 399)
    rescue URI::InvalidURIError, SystemCallError, IOError, Timeout::Error
      false
    end
  end
end
