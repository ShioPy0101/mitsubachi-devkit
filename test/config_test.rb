# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "lx/config"

class ConfigTest < Minitest::Test
  def setup
    @tmp = Pathname(Dir.mktmpdir)
    @root = @tmp.join("mitsubachi-devkit")
    @root.join("config").mkpath
    FileUtils.cp(File.expand_path("../config/devkit.yml", __dir__), @root.join("config/devkit.yml"))
  end

  def teardown
    FileUtils.remove_entry(@tmp)
  end

  def test_兄弟リポジトリを自動検出する
    config = Lx::Config.new(root: @root, env: {})

    assert_equal @tmp.join("mitsubachi-ruby"), config.repository("ruby")
    assert_equal @tmp.join("mitsubachi-front"), config.repository("front")
    assert_equal @tmp.join("mitsubachi-infra"), config.repository("infra")
  end

  def test_env_localでリポジトリパスを上書きする
    custom = @tmp.join("custom-ruby")
    @root.join(".env.local").write("MITSUBACHI_RUBY_ROOT=#{custom}\n")

    assert_equal custom, Lx::Config.new(root: @root, env: {}).repository("ruby")
  end

  def test_コマンドはargv配列として読み込む
    command = Lx::Config.new(root: @root, env: {}).service("ruby").command

    assert_equal ["bin/rails", "server", "-b", "127.0.0.1", "-p", "3001"], command
  end

  def test_adminerをloopback上の管理サービスとして構成する
    config = Lx::Config.new(root: @root, env: {})
    service = config.service("adminer")

    assert_equal "5.5.1", config.adminer_version
    assert_equal 8081, service.port
    assert_equal ["php", "-S", "127.0.0.1:8081", "-t", @root.join("runtime/adminer").to_s], service.command
  end

  def test_Railsのメール配送をMailpitへ向ける
    config = Lx::Config.new(root: @root, env: {})
    env = config.service("ruby").env

    assert_equal "127.0.0.1", env.fetch("SMTP_ADDRESS")
    assert_equal "1025", env.fetch("SMTP_PORT")
    assert_equal "none", env.fetch("SMTP_AUTHENTICATION")
    assert_equal "false", env.fetch("SMTP_ENABLE_STARTTLS_AUTO")
  end

  def test_production環境を拒否する
    write_override("services" => {"ruby" => {"env" => {"RAILS_ENV" => "production"}}})

    error = assert_raises(Lx::SafetyError) { Lx::Config.new(root: @root, env: {}).ensure_safe! }
    assert_match(/Refusing to start/, error.message)
  end

  def test_shellから渡されたproduction環境を拒否する
    config = Lx::Config.new(root: @root, env: {"RAILS_ENV" => "production"})

    assert_raises(Lx::SafetyError) { config.ensure_safe! }
  end

  def test_productionデータベースを拒否する
    write_override("services" => {"ruby" => {"env" => {"DATABASE_URL" => "postgresql:\/\/db.example\/mitsubachi_production"}}})

    assert_raises(Lx::SafetyError) { Lx::Config.new(root: @root, env: {}).ensure_safe! }
  end

  def test_ローカルsocketのdevelopmentデータベースを許可する
    assert Lx::Config.new(root: @root, env: {}).ensure_safe!
  end

  def test_YAMLで上書きしたdevelopmentデータベースをRailsへ渡す
    write_override("database" => {"name" => "custom_development", "url" => "postgresql:///custom_development"})
    config = Lx::Config.new(root: @root, env: {})

    assert_equal "postgresql:///custom_development", config.local_environment.fetch("DATABASE_URL")
    assert config.ensure_safe!
  end

  def test_runtime外のストレージを拒否する
    write_override("services" => {"ruby" => {"env" => {"FILE_STORAGE_ROOT" => "/srv/mitsubachi/files"}}})

    assert_raises(Lx::SafetyError) { Lx::Config.new(root: @root, env: {}).ensure_safe! }
  end

  def test_外部SMTPの上書きを拒否する
    config = Lx::Config.new(root: @root, env: {"SMTP_ADDRESS" => "smtp.production.example"})

    assert_raises(Lx::SafetyError) { config.ensure_safe! }
  end

  def test_aiサービスは明示した場合だけ追加する
    default = Lx::Config.new(root: @root, env: {})
    refute_includes default.managed_service_names, "gateway"

    ai = Lx::Config.new(root: @root, ai: true, env: {"GEMINI_API_KEY" => "private"})
    assert_equal %w[ruby_internal gateway audio_worker audio_export], ai.managed_service_names.last(4)
    assert_equal @tmp.join("mitsubachi-go"), ai.service("audio_worker").cwd
    assert_nil ai.local_environment.fetch("GEMINI_API_KEY")
    assert ai.ensure_safe!
  end

  def test_AIワーカーは本番トークンを引き継がずLiveで開発トークンだけを使う
    @root.join(".env.local").write("MITSUBACHI_AI_GATEWAY_TOKEN=fixture-from-file\n")
    config = Lx::Config.new(root: @root, ai: true, env: {"MITSUBACHI_AI_GATEWAY_TOKEN" => "fixture-from-shell"})
    worker = config.service("audio_worker")
    gateway = config.service("gateway")
    mock = config.process_environment(worker)
    assert_nil mock.fetch("MITSUBACHI_AI_GATEWAY_TOKEN")
    assert_nil mock.fetch("DEVKIT_GATEWAY_TOKEN")
    assert_equal "http://127.0.0.1:8787", mock.fetch("MITSUBACHI_AI_GATEWAY_URL")

    gateway.cwd.mkpath
    gateway.cwd.join(".dev.vars.live").write("DEVKIT_GATEWAY_TOKEN=devkit-fixture\n")
    live = config.process_environment(worker)
    assert_nil live.fetch("MITSUBACHI_AI_GATEWAY_TOKEN")
    assert_equal "devkit-fixture", live.fetch("DEVKIT_GATEWAY_TOKEN")
    assert_nil config.process_environment(gateway).fetch("MITSUBACHI_AI_GATEWAY_TOKEN")
  end

  def test_管理対象postgresはprivateソケットに限定する
    write_override("database" => {"managed" => true})
    config = Lx::Config.new(root: @root, env: {})
    assert_equal "postgres", config.managed_service_names.first
    assert_equal config.postgres_socket.to_s, URI.decode_www_form(URI(config.database_url).query).to_h.fetch("host")
    assert_includes config.service("postgres").command, "listen_addresses="
    assert config.ensure_safe!
  end

  def test_DBのqueryから外部hostを指定できない
    write_override("database" => {"url" => "postgresql:///mitsubachi_ruby_development?host=example.test"})
    assert_raises(Lx::SafetyError) { Lx::Config.new(root: @root, env: {}).ensure_safe! }
  end

  def test_AIワーカーをローカルDBに固定して外部接続設定を遮断する
    @root.join(".env.local").write("MITSUBACHI_AI_DATABASE_URL=postgresql://external.invalid/file\n")
    write_override("ai_services" => {"audio_worker" => {"env" => {
      "MITSUBACHI_AI_DATABASE_URL" => "postgresql://external.invalid/service",
      "PGHOST" => "external.invalid", "PGSERVICE" => "external"
    }}})
    config = Lx::Config.new(root: @root, ai: true, env: {
      "MITSUBACHI_AI_DATABASE_URL" => "postgresql://external.invalid/shell"
    })
    assert config.ensure_safe!
    env = config.process_environment(config.service("audio_worker"))
    assert_equal config.database_url, env.fetch("MITSUBACHI_AI_DATABASE_URL")
    assert_nil env.fetch("PGHOST")
    assert_nil env.fetch("PGSERVICE")
    assert_nil config.process_environment(config.service("gateway")).fetch("MITSUBACHI_AI_DATABASE_URL")
  end

  def test_AIワーカーの起動環境も外部DBを拒否する
    write_override("database" => {"url" => "postgresql://external.invalid/mitsubachi_ruby_development"})
    config = Lx::Config.new(root: @root, ai: true, env: {})
    assert_raises(Lx::SafetyError) { config.process_environment(config.service("audio_worker")) }
  end

  private

  def write_override(value)
    @root.join("config/local.yml").write(YAML.dump(value))
  end
end
