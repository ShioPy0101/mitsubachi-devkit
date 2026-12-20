# frozen_string_literal: true

require "test_helper"
require "json"
require "fileutils"
require "lx/config"
require "lx/process_manager"

class ProcessManagerTest < Minitest::Test
  class FakeBackend
    attr_reader :spawns, :signals

    def initialize
      @spawns = []
      @signals = []
      @alive = {}
      @identities = {}
      @next_pid = 10_000
      @now = 0.0
      @started_at_matches = false
    end

    def spawn(**attributes)
      @next_pid += 1
      @spawns << attributes
      @alive[@next_pid] = true
      @identities[@next_pid] = "identity-#{@next_pid}"
      @next_pid
    end

    def alive?(pid)
      @alive.fetch(pid, false)
    end

    def identity(pid)
      @identities[pid]
    end

    def legacy_identity(pid)
      identity(pid)
    end

    def group_id(pid)
      pid
    end

    def group_alive?(group_id)
      alive?(group_id)
    end

    def started_at_matches?(_pid, _recorded_at)
      @started_at_matches
    end

    def signal(pid, name)
      @signals << [pid, name]
      @alive[pid] = false if %w[TERM KILL].include?(name)
    end

    def signal_group(group_id, name)
      signal(group_id, name)
    end

    def monotonic
      @now
    end

    def sleep(seconds)
      @now += seconds
    end

    def make_stale(pid)
      @alive[pid] = false
    end

    def allow_legacy_started_at_match
      @started_at_matches = true
    end
  end

  class FakePortProbe
    attr_accessor :open, :unix_open

    def initialize(open: false)
      @open = open
    end

    def unix_open?(_path)
      unix_open
    end

    def open?(_host, _port)
      open
    end
  end

  class FakeHealthProbe
    def initialize(healthy: true)
      @healthy = healthy
    end

    def healthy?(_url)
      @healthy
    end
  end

  def setup
    @tmp = Pathname(Dir.mktmpdir)
    @root = @tmp.join("mitsubachi-devkit")
    @root.join("config").mkpath
    FileUtils.cp(File.expand_path("../config/devkit.yml", __dir__), @root.join("config/devkit.yml"))
    @config = Lx::Config.new(root: @root, env: {})
    @backend = FakeBackend.new
    @port_probe = FakePortProbe.new
    @manager = build_manager
  end

  def teardown
    FileUtils.remove_entry(@tmp)
  end

  def test_startは起動済みサービスを多重起動しない
    first = @manager.start("ruby")
    second = @manager.start("ruby")

    assert_equal :running, first.state
    assert_equal :running, second.state
    assert_equal 1, @backend.spawns.length
  end

  def test_stale_pidを新しいプロセスの記録で置き換えて起動する
    first = @manager.start("ruby")
    @backend.make_stale(first.pid)

    restarted = @manager.start("ruby")

    assert_equal :running, restarted.state
    refute_equal first.pid, restarted.pid
    assert_equal 2, @backend.spawns.length
    assert_equal restarted.pid, JSON.parse(@config.service("ruby").pid_path.read).fetch("pid")
  end

  def test_stopは記録したプロセスだけへSIGTERMを送る
    started = @manager.start("front")

    result = @manager.stop("front")

    assert_equal :stopped, result.state
    assert_equal [[started.pid, "TERM"]], @backend.signals
    refute @config.service("front").pid_path.exist?
  end

  def test_PIDが別プロセスへ再利用された場合は停止しない
    started = @manager.start("nginx")
    @backend.instance_variable_get(:@identities)[started.pid] = "different-process"

    result = @manager.stop("nginx")

    assert_equal :stale, result.state
    assert_empty @backend.signals
  end

  def test_旧PID記録は開始時刻で照合しprocess_groupを停止する
    started = @manager.start("nginx")
    service = @config.service("nginx")
    record = JSON.parse(service.pid_path.read)
    record.delete("identity_format")
    record.delete("process_group_id")
    record["identity"] = "旧形式のローカル時刻"
    Lx::StateStore.new.write(service.pid_path, record)
    @backend.allow_legacy_started_at_match

    result = @manager.stop("nginx")

    assert_equal :stopped, result.state
    assert_equal [[started.pid, "TERM"]], @backend.signals
  end

  def test_restartは全サービスを停止して再起動する
    @config.managed_service_names.each { |name| @manager.start(name) }
    original_count = @backend.spawns.length

    results = @manager.restart_all

    assert_equal original_count * 2, @backend.spawns.length
    assert results.all? { |status| status.state == :running }
  end

  def test_restartは所有権を確認できないprocess_groupがある場合に再起動しない
    @config.managed_service_names.each { |name| @manager.start(name) }
    original_count = @backend.spawns.length
    record = JSON.parse(@config.service("nginx").pid_path.read)
    @backend.instance_variable_get(:@identities)[record.fetch("pid")] = "reused-pid"

    results = @manager.restart_all

    assert_equal original_count, @backend.spawns.length
    assert_equal :stale, results.find { |status| status.name == "nginx" }.state
  end

  def test_停止済みのstale記録は安全確認後に削除する
    started = @manager.start("mailpit")
    pid_path = @config.service("mailpit").pid_path
    @backend.make_stale(started.pid)
    @port_probe.open = true

    assert_equal :stale, @manager.status("mailpit").state
    assert_equal :stopped, @manager.stop("mailpit").state
    assert_raises(Lx::CommandError) { @manager.start("mailpit") }
    refute pid_path.exist?
    assert_empty @backend.signals
    assert_equal 1, @backend.spawns.length
  end

  def test_statusは停止中を返す
    result = @manager.status("mailpit")

    assert_equal :stopped, result.state
    assert_nil result.pid
  end

  def test_MailpitのSMTP_port競合も拒否する
    @port_probe.open = true

    error = assert_raises(Lx::CommandError) { @manager.start("mailpit") }

    assert_match(/Port 1025 is already in use/, error.message)
  end

  def test_管理外プロセスがportを使用中なら起動を拒否する
    @port_probe.open = true

    error = assert_raises(Lx::CommandError) { @manager.start("ruby") }

    assert_match(/Port 3001 is already in use/, error.message)
    assert_empty @backend.spawns
  end

  def test_起動時のhealthcheck失敗では生成したprocess_groupを停止して記録を消す
    manager = Lx::ProcessManager.new(
      config: @config,
      backend: @backend,
      port_probe: @port_probe,
      health_probe: FakeHealthProbe.new(healthy: false)
    )

    assert_raises(Lx::CommandError) { manager.start("ruby") }

    assert_equal [[10_001, "TERM"]], @backend.signals
    refute @config.service("ruby").pid_path.exist?
  end

  def test_管理外の内部RubyがUnixソケットを使用中なら起動を拒否する
    @config = Lx::Config.new(root: @root, ai: true, env: {})
    @port_probe.unix_open = true
    @manager = build_manager

    error = assert_raises(Lx::CommandError) { @manager.start("ruby_internal") }
    assert_match(/Unix socket .*registry\.sock is already in use/, error.message)
    assert_empty @backend.spawns
  end

  private

  def build_manager
    Lx::ProcessManager.new(
      config: @config,
      backend: @backend,
      port_probe: @port_probe,
      health_probe: FakeHealthProbe.new
    )
  end
end
