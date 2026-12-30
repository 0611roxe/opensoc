#!/usr/bin/env ruby
# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'
require 'pathname'
require 'securerandom'
require 'time'

module SocgenCompileCache
  module_function

  def inside(path, root, label)
    expanded = File.expand_path(path)
    root = File.expand_path(root)
    parent = File.exist?(expanded) ? File.realpath(expanded) : File.realpath(existing_parent(expanded))
    abort "SOCGEN_CACHE_ERROR #{label} escapes #{root}" unless parent == root || parent.start_with?("#{root}/")
    expanded
  end

  def existing_parent(path)
    cursor = File.dirname(path)
    cursor = File.dirname(cursor) until File.exist?(cursor)
    cursor
  end

  def digest_file(path)
    Digest::SHA256.file(path).hexdigest
  end

  def records(root)
    Dir.glob(File.join(root, '**', '*'), File::FNM_DOTMATCH).filter_map do |path|
      next unless File.file?(path)
      relative = Pathname.new(path).relative_path_from(Pathname.new(root)).to_s
      next if relative == 'manifest.json'
      [relative, digest_file(path), File.size(path)]
    end.sort
  end

  def verify(entry)
    manifest_path = File.join(entry, 'manifest.json')
    return false unless File.file?(manifest_path)
    manifest = JSON.parse(File.read(manifest_path))
    return false unless manifest.is_a?(Hash)
    files = records(entry)
    manifest.fetch('schema') == 2 && manifest.fetch('files') == files &&
      manifest.fetch('content_sha256') == content_sha256(manifest.fetch('metadata'), files)
  rescue JSON::ParserError, KeyError, Errno::ENOENT, Errno::ENOTDIR
    false
  end

  def content_sha256(metadata, files)
    Digest::SHA256.hexdigest(JSON.generate({ 'metadata' => metadata, 'files' => files }))
  end

  def restore(entry, destination)
    return 1 unless File.directory?(entry) && verify(entry)
    FileUtils.mkdir_p(destination)
    Dir.children(entry).sort.each do |name|
      next if name == 'manifest.json'
      FileUtils.cp_r(File.join(entry, name), destination, preserve: true)
    end
    puts "SOCGEN_CACHE_HIT entry=#{entry}"
    0
  end

  def publish(source, entry, metadata)
    abort 'SOCGEN_CACHE_ERROR source is missing' unless File.directory?(source)
    parent = File.dirname(entry)
    FileUtils.mkdir_p(parent)
    # Serialize direct publishers as well as runtime builders. Readers only see
    # a complete entry, or a miss while a corrupt entry is replaced.
    File.open("#{entry}.publish.lock", File::RDWR | File::CREAT, 0o600) do |lock|
      lock.flock(File::LOCK_EX)
      return publish_locked(source, entry, metadata)
    end
  end

  def publish_locked(source, entry, metadata)
    return 0 if File.directory?(entry) && verify(entry)
    parent = File.dirname(entry)
    staging = File.join(parent, ".#{File.basename(entry)}.staging.#{$$}.#{SecureRandom.hex(4)}")
    FileUtils.mkdir_p(staging)
    Dir.children(source).sort.each { |name| FileUtils.cp_r(File.join(source, name), staging, preserve: true) }
    files = records(staging)
    manifest = {
      'schema' => 2, 'created_at' => Time.now.utc.iso8601,
      'metadata' => metadata, 'files' => files,
      'content_sha256' => content_sha256(metadata, files)
    }
    File.write(File.join(staging, 'manifest.json'), JSON.pretty_generate(manifest) + "\n")
    abort 'SOCGEN_CACHE_ERROR staged entry failed integrity verification' unless verify(staging)
    begin
      FileUtils.rm_rf(entry) if File.exist?(entry) || File.symlink?(entry)
      File.rename(staging, entry)
    ensure
      FileUtils.rm_rf(staging) if File.exist?(staging)
    end
    puts "SOCGEN_CACHE_PUBLISH entry=#{entry}"
    0
  end

  def cleanup(root, retention_days)
    cutoff = Time.now - retention_days * 86_400
    removed = 0
    Dir.glob(File.join(root, '**', 'manifest.json')).sort.each do |manifest_path|
      entry = File.dirname(manifest_path)
      next unless File.directory?(entry)
      next if File.exist?("#{entry}.lock") || File.mtime(File.join(entry, 'manifest.json')) >= cutoff
      next unless verify(entry)
      FileUtils.rm_rf(entry)
      removed += 1
    end
    puts "SOCGEN_CACHE_CLEAN_PASS removed=#{removed} retention_days=#{retention_days}"
  end
end

if $PROGRAM_NAME == __FILE__
  command = ARGV.shift.to_s
  repo_root = File.expand_path('../../../..', __dir__)
  cache_root = File.join(repo_root, 'build', 'socgen', 'cache')
  FileUtils.mkdir_p(cache_root)
  case command
  when 'restore'
    entry = SocgenCompileCache.inside(ARGV.fetch(0), cache_root, 'cache entry')
    destination = SocgenCompileCache.inside(ARGV.fetch(1), repo_root, 'destination')
    exit SocgenCompileCache.restore(entry, destination)
  when 'publish'
    source = SocgenCompileCache.inside(ARGV.fetch(0), repo_root, 'source')
    entry = SocgenCompileCache.inside(ARGV.fetch(1), cache_root, 'cache entry')
    metadata = JSON.parse(ARGV.fetch(2))
    exit SocgenCompileCache.publish(source, entry, metadata)
  when 'verify'
    entry = SocgenCompileCache.inside(ARGV.fetch(0), cache_root, 'cache entry')
    abort 'SOCGEN_CACHE_ERROR integrity verification failed' unless SocgenCompileCache.verify(entry)
    puts "SOCGEN_CACHE_VERIFY_PASS entry=#{entry}"
  when 'cleanup'
    days = Integer(ARGV.fetch(0, '14'), 10)
    abort 'SOCGEN_CACHE_ERROR retention must be 1..3650 days' unless days.between?(1, 3650)
    SocgenCompileCache.cleanup(cache_root, days)
  else
    abort 'usage: compile_cache.rb restore ENTRY DEST | publish SOURCE ENTRY METADATA_JSON | verify ENTRY | cleanup DAYS'
  end
end
