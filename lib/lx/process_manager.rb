# frozen_string_literal: true

require "json"
require "pathname"
require "tempfile"
require "time"

require "lx"
require "lx/system"

module Lx
  class StateStore
    def read(path)
      pathname = Pathname(path)
      return nil unless pathname.file?

      JSON.parse(pathname.read)
    rescue JSON::ParserError
      nil
    end

    def write(path, value)
      pathname = Pathname(path)
      pathname.dirname.mkpath
      Tempfile.create([pathname.basename.to_s, ".tmp"], pathname.dirname) do |file|
        file.write(JSON.pretty_generate(value))
        file.flush
        file.fsync
        File.rename(file.path, pathname)
      end
    end

    def delete(path)
      Pathname(path).delete if Pathname(path).exist?
    end
  end

  class ProcessManager
    Status = Data.define(:name, :state, :pid, :detail)

    def initialize(config:, backend: ProcessBackend.new, port_probe: PortProbe.new,
                   health_probe: HealthProbe.new, store: StateStore.new)
      @config = config
      @backend = backend
      @port_probe = port_probe
      @health_probe = health_probe
      @store = store
    end

    def start(name)
      service = @config.service(name)
      current = status(name)
      return current if %i[running unhealthy].include?(current.state)
      if current.state == :stale && !clear_inactive_record(service)
        raise CommandError, "Cannot start #{name}: its recorded process group cannot be verified"
      end

      check_listener!(service)
      pid = @backend.spawn(
        command: service.command,
        env: @config.process_environment(service),
        cwd: service.cwd,
        log_path: service.log_path
      )
      identity = wait_for_identity(pid)
      unless identity
        raise CommandError, "#{name} exited before its process identity could be recorded"
      end

      record = state_record(service, pid, identity)
      @store.write(service.pid_path, record)
      begin
        wait_until_healthy(service, pid)
      rescue Error
        stop(name)
        raise
      end
      Status.new(service.name, :running, pid, "started")
    end

    def start_all
      started_here = []
      @config.managed_service_names.map do |name|
        status = start(name)
        started_here << name if status.detail == "started"
        status
      end
    rescue Error
      started_here&.reverse_each do |name|
        stop(name)
      rescue Error
        nil
      end
      raise
    end

    def stop(name)
      service = @config.service(name)
      record = @store.read(service.pid_path)
      return Status.new(service.name, :stopped, nil, "not running") unless record

      pid = Integer(record["pid"], exception: false)
      unless owned_process?(pid, record)
        if clear_inactive_record(service, pid:)
          return Status.new(service.name, :stopped, nil, "process group is gone; removed stale record")
        end
        return Status.new(service.name, :stale, nil, "could not verify PID; kept the record")
      end

      signal_recorded_process(pid, record, "TERM")
      deadline = @backend.monotonic + @config.stop_timeout
      while @backend.group_alive?(record_group_id(pid, record)) && @backend.monotonic < deadline
        @backend.sleep(0.1)
      end
      if @backend.group_alive?(record_group_id(pid, record))
        signal_recorded_process(pid, record, "KILL")
        kill_deadline = @backend.monotonic + 1
        while @backend.group_alive?(record_group_id(pid, record)) && @backend.monotonic < kill_deadline
          @backend.sleep(0.05)
        end
      end
      raise CommandError, "#{name} process group did not stop" if @backend.group_alive?(record_group_id(pid, record))

      @store.delete(service.pid_path)
      Status.new(service.name, :stopped, nil, "stopped")
    end

    def stop_all
      @config.managed_service_names.reverse.map do |name|
        stop(name)
      rescue Error => error
        Status.new(name, :failed, nil, error.message)
      end
    end

    def restart_all
      stopped = stop_all
      return stopped unless stopped.all? { |status| status.state == :stopped }

      start_all
    end

    def status(name)
      service = @config.service(name)
      record = @store.read(service.pid_path)
      return Status.new(service.name, :stopped, nil, "not running") unless record

      pid = Integer(record["pid"], exception: false)
      unless owned_process?(pid, record)
        return Status.new(service.name, :stale, nil, "could not verify PID; kept the record")
      end

      if service.healthcheck && !@health_probe.healthy?(service.healthcheck)
        return Status.new(service.name, :unhealthy, pid, "healthcheck failed")
      end

      Status.new(service.name, :running, pid, "healthy")
    end

    def statuses
      @config.managed_service_names.map { |name| status(name) }
    end

    private

    def owned_process?(pid, record)
      return false unless pid&.positive? && @backend.alive?(pid)
      return false unless @backend.group_id(pid) == record_group_id(pid, record)

      if record["identity_format"] == "proc-v1"
        @backend.identity(pid) == record["identity"]
      elsif record["started_at"]
        @backend.started_at_matches?(pid, record["started_at"])
      else
        @backend.legacy_identity(pid) == record["identity"]
      end
    end

    def record_group_id(pid, record)
      Integer(record["process_group_id"] || pid, exception: false)
    end

    def signal_recorded_process(pid, record, name)
      if record["identity_format"] == "proc-v1"
        @backend.signal(pid, name)
      else
        @backend.signal_group(record_group_id(pid, record), name)
      end
    end

    def clear_inactive_record(service, pid: nil)
      record = @store.read(service.pid_path)
      return true unless record

      pid ||= Integer(record["pid"], exception: false)
      return false unless pid&.positive?
      group_id = record_group_id(pid, record)
      return false unless group_id&.positive?
      return false if @backend.group_alive?(group_id)

      @store.delete(service.pid_path)
      true
    end

    def wait_for_identity(pid)
      20.times do
        return nil unless @backend.alive?(pid)

        identity = @backend.identity(pid)
        return identity unless identity.to_s.empty?

        @backend.sleep(0.05)
      end
      nil
    end

    def check_listener!(service)
      if service.unix_socket && @port_probe.unix_open?(service.unix_socket)
        raise CommandError, "Unix socket #{service.unix_socket} is already in use; refusing to start #{service.name}"
      end

      conflict = service.ports.find { |port| @port_probe.open?("127.0.0.1", port) }
      return unless conflict

      raise CommandError, "Port #{conflict} is already in use; refusing to start #{service.name}"
    end

    def wait_until_healthy(service, pid)
      return unless service.healthcheck || service.unix_socket

      deadline = @backend.monotonic + @config.health_timeout
      loop do
        raise CommandError, "#{service.name} exited during startup; see #{service.log_path}" unless @backend.alive?(pid)
        ready = if service.unix_socket
                  @port_probe.unix_open?(service.unix_socket)
                else
                  @health_probe.healthy?(service.healthcheck)
                end
        return if ready && @backend.alive?(pid)
        break if @backend.monotonic >= deadline

        @backend.sleep(0.2)
      end

      raise CommandError, "#{service.name} healthcheck timed out: #{service.healthcheck || service.unix_socket}"
    end

    def state_record(service, pid, identity)
      {
        "name" => service.name,
        "pid" => pid,
        "identity" => identity,
        "identity_format" => "proc-v1",
        "process_group_id" => pid,
        "command" => service.command,
        "cwd" => service.cwd.to_s,
        "stdout" => service.log_path.to_s,
        "stderr" => service.log_path.to_s,
        "healthcheck" => service.healthcheck,
        "started_at" => Time.now.utc.iso8601
      }
    end
  end
end
