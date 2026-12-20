# frozen_string_literal: true

require "uri"
require "fileutils"

require "lx"
require "lx/system"
require "lx/config"

module Lx
  class Database
    def initialize(config:, runner: CommandRunner.new)
      @config = config
      @runner = runner
    end

    def server_reachable?
      @runner.capture("pg_isready", "-d", admin_url, env: Config::POSTGRES_TARGET_ENV).success?
    end

    def database_exists?
      @runner.capture("psql", @config.database_url, "-Atqc", "SELECT 1", env: Config::POSTGRES_TARGET_ENV).success?
    end

    def start_managed!(manager:, output: $stdout)
      return unless @config.managed_postgres?

      socket = @config.postgres_socket
      FileUtils.mkdir_p(socket, mode: 0o700)
      socket.chmod(0o700)
      data = @config.runtime_root.join("postgres/data")
      unless data.join("PG_VERSION").file?
        @runner.run!("initdb", "-D", data.to_s, "--auth-local=peer", "--auth-host=reject", output:)
      end
      status = manager.start("postgres")
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @config.health_timeout
      until server_reachable?
        if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline || manager.status("postgres").state != :running
          manager.stop("postgres") if status.detail == "started"
          raise CommandError, "DevKit PostgreSQL did not start; see runtime/logs/postgres.log"
        end
        sleep(0.2)
      end
      status
    end

    def prepare!(output: $stdout)
      raise CommandError, "Local PostgreSQL is not reachable" unless server_reachable?

      ruby = @config.service("ruby")
      @runner.run!(
        "bin/rails", "db:prepare",
        env: @config.process_environment(ruby),
        chdir: ruby.cwd,
        output:
      )
    end

    private

    def admin_url
      uri = URI.parse(@config.database_url)
      uri.path = "/postgres"
      uri.to_s
    end
  end
end
