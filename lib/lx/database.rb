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

    def ensure_user_role_schema!(preparing: false)
      user_model = @config.repository("ruby").join("app/models/user.rb")
      return unless user_model.file? && user_model.read.match?(/^\s*enum\s+:role\b/)

      query = <<~SQL
        SELECT CASE WHEN to_regclass('users') IS NULL THEN 'missing'
        WHEN EXISTS (
          SELECT 1 FROM pg_attribute
          WHERE attrelid = to_regclass('users') AND attname = 'system_admin' AND NOT attisdropped
        ) AND NOT EXISTS (
          SELECT 1 FROM pg_attribute
          WHERE attrelid = to_regclass('users') AND attname = 'role' AND NOT attisdropped
        ) THEN 'incompatible' ELSE 'compatible' END
      SQL
      result = @runner.capture("psql", @config.database_url, "-Atqc", query, env: Config::POSTGRES_TARGET_ENV)
      state = result.stdout.strip if result.success?
      if state == "incompatible"
        raise CommandError, "This Ruby checkout requires users.role, but the DevKit database uses users.system_admin. " \
          "Use a separate development database (see README) before switching between these branches."
      end
      return unless preparing && (state.nil? || state == "missing")

      schema = @config.repository("ruby").join("db/schema.rb")
      users = schema.read[/^  create_table "users"[^\n]*\n(.*?)^  end$/m, 1] if schema.file?
      return unless users&.match?(/t\.boolean "system_admin"/) && !users.match?(/t\.integer "role"/)

      raise CommandError, "db/schema.rb has users.system_admin but this checkout requires users.role. " \
        "Restore the schema from the selected Ruby branch before creating a new development database."
    end

    def prepare!(output: $stdout)
      raise CommandError, "Local PostgreSQL is not reachable" unless server_reachable?

      ensure_user_role_schema!(preparing: true)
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
