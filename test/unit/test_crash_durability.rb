# frozen_string_literal: true

require_relative "../test_helper"

# Issue #811 step 6: the FIRST real crash test in the suite. A simulated
# exception cannot prove a rename/fsync guarantee; only killing a real process
# at the write seam can. The on-disk invariant for atomic_write is that the
# target is always exactly the old or the new content — never truncated to the
# inode's new length with none of the new bytes, never a torn mix.
class TestCrashDurability < Minitest::Test
  def setup
    @root = Dir.mktmpdir("rubik_crash_durability")
  end

  def teardown
    remove_temp_dir(@root) if @root
  end

  def test_atomic_write_target_is_never_torn_after_sigkill
    skip "fork is unavailable on this platform" unless Process.respond_to?(:fork)

    target = File.join(@root, "victim.bin")
    old_content = "OLD-" * 5_000
    new_content = "NEW-" * 200_000 # large enough that the data write/fsync is slow
    File.binwrite(target, old_content)

    pid = Process.fork do
      # Child: hammer atomic_write until the parent SIGKILLs it mid-flight.
      loop do
        Rubik::Platform.atomic_write(target, new_content)
      end
    end

    sleep 0.2
    begin
      Process.kill("KILL", pid)
    rescue Errno::ESRCH
      nil # already exited
    end
    Process.wait(pid)

    content = File.binread(target)
    refute_empty content, "the target must never be truncated to zero after a crash"
    assert(content == old_content || content == new_content,
           "after SIGKILL mid-write the target is exactly the old or the new content " \
           "(rename atomicity), got #{content.bytesize} bytes")
  ensure
    if @root
      Dir.glob(File.join(@root, "*.tmp.*")).each do |f|
        File.delete(f)
      rescue
        nil
      end
    end
  end
end
