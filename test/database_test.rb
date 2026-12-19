# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "lx/database"

class DatabaseTest < Minitest::Test
  Config = Data.define(:root, :database_url) do
    def repository(_name) = root
  end

  Result = Data.define(:stdout, :success?)

  def setup
    @directory = Dir.mktmpdir
    @root = Pathname(@directory)
    FileUtils.mkdir_p(@root.join("app/models"))
    FileUtils.mkdir_p(@root.join("db"))
    @model = @root.join("app/models/user.rb")
    @model.write("class User\n  enum :role, { system_admin: 2 }\nend\n")
    @config = Config.new(@root, "postgresql:///mitsubachi_ruby_development")
  end

  def teardown
    FileUtils.remove_entry(@directory)
  end

  def test_enum_checkout_rejects_database_from_boolean_branch
    error = assert_raises(Lx::CommandError) { database("incompatible").ensure_user_role_schema! }
    assert_includes error.message, "database uses users.system_admin"
  end

  def test_allows_compatible_database_and_new_checkout
    assert_nil database("compatible").ensure_user_role_schema!
    @model.write("class User\nend\n")
    assert_nil database("incompatible").ensure_user_role_schema!
  end

  def test_fresh_database_rejects_a_dump_from_boolean_branch
    @root.join("db/schema.rb").write(<<~SCHEMA)
      ActiveRecord::Schema.define do
        create_table "users", force: :cascade do |t|
          t.boolean "system_admin", default: false
        end
      end
    SCHEMA
    error = assert_raises(Lx::CommandError) { database("missing").ensure_user_role_schema!(preparing: true) }
    assert_includes error.message, "db/schema.rb has users.system_admin"
    assert_nil database("compatible").ensure_user_role_schema!(preparing: true)
  end

  private

  def database(value)
    runner = Object.new
    runner.define_singleton_method(:capture) do |*command, env:|
      raise "Unexpected database probe" unless command.first == "psql" && env == Lx::Config::POSTGRES_TARGET_ENV

      Result.new(value, true)
    end
    Lx::Database.new(config: @config, runner:)
  end
end
