# frozen_string_literal: true

require 'fileutils'
require_relative '../diagnostics'

# Owns the filesystem synchronization policy for project publication. Candidate
# construction remains outside this module and runs only while this lock is held.
module SocgenPipelinePublish
  module_function

  # All generator output mutations pass through this module. Resolution and
  # emitters can therefore remain pure Hash/String transformations while the
  # CLI chooses whether the destination is a staging tree or a direct config
  # output. Keeping these small operations here also makes the filesystem
  # boundary mechanically auditable.
  def prepare_candidate(path)
    FileUtils.mkdir_p(path)
  end

  def write_candidate(path, contents, mode: nil)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, contents)
    FileUtils.chmod(mode, path) if mode
    path
  end

  def with_lock(out:, timeout_ms:, stale_age_seconds:, hold_ms: nil, &block)
    validate_range(timeout_ms, 0..60_000, 'publish lock timeout')
    validate_range(stale_age_seconds, 1..604_800, 'stale publish age')
    lock_path = "#{out}.publish.lock"
    File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |file|
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      until file.flock(File::LOCK_EX | File::LOCK_NB)
        elapsed_ms = elapsed(started)
        fail_publish("timed out waiting for generator publishing #{out}") if elapsed_ms >= timeout_ms
        sleep([0.05, (timeout_ms - elapsed_ms) / 1000.0].min)
      end
      lock_wait_ms = elapsed(started)
      if hold_ms
        validate_range(hold_ms, 1..5000, 'atomic test hold')
        sleep(hold_ms / 1000.0)
      end
      block.call(lock_wait_ms, cleanup_stale(out, stale_age_seconds))
    ensure
      file.flock(File::LOCK_UN) rescue nil
    end
  end

  def cleanup_stale(out, age_seconds, now: Time.now)
    parent = File.realpath(File.dirname(out))
    base = Regexp.escape(File.basename(out))
    pattern = /\A\.#{base}\.(?:staging|replay)\.\d+\.[a-f0-9]+\z/
    removed = []
    Dir.children(parent).sort.each do |name|
      next unless name.match?(pattern)
      path = File.join(parent, name)
      stat = File.lstat(path)
      next unless stat.directory? && !stat.symlink? && stat.uid == Process.uid
      next unless now - stat.mtime >= age_seconds
      real = File.realpath(path)
      next unless real.start_with?("#{parent}#{File::SEPARATOR}")
      FileUtils.rm_rf(real)
      removed << name
    rescue Errno::ENOENT
      next
    end
    fsync_directory(parent) unless removed.empty?
    removed.freeze
  end

  def orphan_backups(out)
    parent = File.realpath(File.dirname(out))
    base = Regexp.escape(File.basename(out))
    pattern = /\A\.#{base}\.backup\.\d+\.[a-f0-9]+\z/
    Dir.children(parent).sort.filter_map do |name|
      next unless name.match?(pattern)
      path = File.join(parent, name)
      stat = File.lstat(path)
      next unless stat.directory? && !stat.symlink? && stat.uid == Process.uid
      real = File.realpath(path)
      real if real.start_with?("#{parent}#{File::SEPARATOR}")
    rescue Errno::ENOENT
      nil
    end
  end

  def fsync_directory(path)
    File.open(path, File::RDONLY) { |directory| directory.fsync }
  rescue Errno::EINVAL, Errno::ENOTSUP
    nil
  end

  def elapsed(started)
    ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
  end

  def validate_range(value, range, label)
    fail_publish("#{label} must be #{range.begin}..#{range.end}") unless range.cover?(value)
  end

  def fail_publish(message)
    raise SocgenDiagnostics::Error.new(
      message, code: 'SOCGEN-E424', context: 'project publish pipeline',
      hint: 'retry after the active publisher exits or inspect the preserved publication evidence'
    )
  end
end
