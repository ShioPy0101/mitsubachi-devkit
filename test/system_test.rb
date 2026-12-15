# frozen_string_literal: true

require "test_helper"
require "lx/system"

class SystemTest < Minitest::Test
  FakeStatus = Data.define(:success?)

  def test_spawnは標準入力をdev_nullへ接続する
    backend = Lx::ProcessBackend.new
    options = nil

    Dir.mktmpdir do |directory|
      replace_singleton_method(Process, :spawn) { |*arguments| options = arguments.last; 12_345 }
      replace_singleton_method(Process, :detach) { |_pid| nil }
      backend.spawn(
        command: ["example"],
        env: {},
        cwd: Pathname(directory),
        log_path: Pathname(directory).join("service.log")
      )
    end

    assert_equal File::NULL, options[:in]
  end

  def test_supervisorが子孫を含むprocess_groupを停止する
    backend = Lx::ProcessBackend.new
    pid = nil

    Dir.mktmpdir do |directory|
      pid = backend.spawn(
        command: [RbConfig.ruby, "-e", 'Process.spawn(RbConfig.ruby, "-e", "sleep 30"); sleep 30'],
        env: {},
        cwd: Pathname(directory),
        log_path: Pathname(directory).join("service.log")
      )
      assert backend.identity(pid)

      backend.signal(pid, "TERM")
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      while backend.group_alive?(pid) && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        sleep(0.05)
      end

      refute backend.group_alive?(pid)
    end
  ensure
    backend&.signal(pid, "KILL") if pid && backend&.group_alive?(pid)
  end

  def test_identityはboot_idとproc開始tickとprocess_groupを使う
    Dir.mktmpdir do |directory|
      proc_root = Pathname(directory).join("proc")
      pid = 12_345
      process = proc_root.join(pid.to_s)
      process.mkpath
      fields = ["S", "1", pid.to_s] + Array.new(16, "0") + ["987654"]
      process.join("stat").write("#{pid} (service with ) in name) #{fields.join(' ')}\n")
      boot_id = proc_root.join("sys/kernel/random/boot_id")
      boot_id.dirname.mkpath
      boot_id.write("test-boot-id\n")

      identity = Lx::ProcessBackend.new(proc_root:, boot_id_path: boot_id).identity(pid)

      assert_equal "proc-v1:test-boot-id:#{pid}:#{pid}:987654", identity
    end
  end

  def test_legacy_identityは古いPID記録との互換性のためpsを使う
    arguments = nil
    capture = lambda do |*values|
      arguments = values
      ["Fri Aug 28 22:32:18 2026\n", FakeStatus.new(true)]
    end

    replace_singleton_method(Open3, :capture2, &capture)
    identity = Lx::ProcessBackend.new.legacy_identity(12_345)

    assert_equal "Fri Aug 28 22:32:18 2026", identity
    assert_equal [{"LC_ALL" => "C"}, "ps", "-p", "12345", "-o", "lstart="], arguments
  end

  private

  def replace_singleton_method(object, name, &replacement)
    @original_methods ||= []
    @original_methods << [object, name, object.method(name)]
    object.define_singleton_method(name, &replacement)
  end

  def teardown
    @original_methods&.reverse_each do |object, name, original|
      object.define_singleton_method(name, original)
    end
  end
end
