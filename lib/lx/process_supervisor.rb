# frozen_string_literal: true

Signal.trap("TERM") do
  @terminate_signal = "TERM"
  Signal.trap("TERM", "IGNORE")
  Process.kill("TERM", -Process.getpgrp)
end
Signal.trap("INT") do
  @terminate_signal = "INT"
  Signal.trap("INT", "IGNORE")
  Process.kill("INT", -Process.getpgrp)
end
Signal.trap("USR1") do
  Signal.trap("USR1", "IGNORE")
  Process.kill("KILL", -Process.getpgrp)
end

command = ARGV
command.shift if command.first == "--"
exit 127 if command.empty?

begin
  child = Process.spawn(*command, pgroup: false)
rescue SystemCallError => error
  warn("Could not start service command: #{error.message}")
  exit 127
end

Process.kill(@terminate_signal, -Process.getpgrp) if @terminate_signal
_, status = Process.wait2(child)

# Keep the recorded process-group leader alive until descendants have exited.
loop do
  members = Dir.glob("/proc/[0-9]*/stat").any? do |path|
    stat = File.read(path)
    closing_paren = stat.rindex(")")
    next false unless closing_paren

    fields = stat[(closing_paren + 1)..].split
    pid = File.basename(File.dirname(path)).to_i
    pid != Process.pid && fields.fetch(2).to_i == Process.getpgrp && !%w[Z X].include?(fields.fetch(0))
  rescue Errno::ENOENT, Errno::EACCES, Errno::EIO, IndexError
    false
  end
  break unless members

  sleep(0.05)
end

exit(status.exitstatus || (128 + status.termsig))
