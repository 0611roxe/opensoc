#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'tmpdir'
require 'open3'
require_relative '../../lib/artifacts/compile_cache'

root = File.expand_path('../../../..', __dir__)
cache_root = File.join(root, 'build', 'socgen', 'cache', 'unit')
FileUtils.rm_rf(cache_root)
FileUtils.mkdir_p(cache_root)
Dir.mktmpdir('cache_source_', File.join(root, 'build', 'socgen')) do |source|
  FileUtils.mkdir_p(File.join(source, 'obj'))
  File.write(File.join(source, 'obj', 'model'), "model-v1\n")
  entry = File.join(cache_root, 'verilator', 'abc123')
  SocgenCompileCache.publish(source, entry, { 'tool' => 'unit' })
  abort 'published cache failed verification' unless SocgenCompileCache.verify(entry)
  Dir.mktmpdir('cache_restore_', File.join(root, 'build', 'socgen')) do |destination|
    abort 'cache restore missed' unless SocgenCompileCache.restore(entry, destination).zero?
    abort 'restored payload differs' unless File.read(File.join(destination, 'obj', 'model')) == "model-v1\n"
  end
  File.write(File.join(entry, 'obj', 'model'), "tampered\n")
  abort 'tampered cache verified' if SocgenCompileCache.verify(entry)
  SocgenCompileCache.publish(source, entry, { 'tool' => 'unit' })
  abort 'corrupt cache was not repaired' unless SocgenCompileCache.verify(entry) &&
    File.read(File.join(entry, 'obj/model')) == "model-v1\n"
  File.write(File.join(entry, 'manifest.json'), '[]')
  abort 'invalid manifest type accepted' if SocgenCompileCache.verify(entry)
  SocgenCompileCache.publish(source, entry, { 'tool' => 'unit' })
  abort 'malformed cache was not repaired' unless SocgenCompileCache.verify(entry)
end

Dir.mktmpdir('cache_metadata_', File.join(root, 'build', 'socgen')) do |source|
  File.write(File.join(source, 'payload'), "payload\n")
  entry = File.join(cache_root, 'xsim', 'metadata123')
  SocgenCompileCache.publish(source, entry, { 'tool' => 'xsim', 'threads' => 2 })
  manifest = JSON.parse(File.read(File.join(entry, 'manifest.json')))
  manifest['metadata']['threads'] = 4
  File.write(File.join(entry, 'manifest.json'), JSON.pretty_generate(manifest) + "\n")
  abort 'metadata-tampered cache verified' if SocgenCompileCache.verify(entry)
end
outside = File.join(root, 'build', 'socgen', 'cache_cleanup_sentinel')
File.write(outside, "keep\n")
SocgenCompileCache.cleanup(cache_root, 1)
abort 'cache cleanup escaped its root' unless File.read(outside) == "keep\n"

Dir.mktmpdir('cache_locks_', File.join(root, 'build', 'socgen')) do |work|
  script = <<~'BASH'
    set -euo pipefail
    helper=$1
    work=$2
    source "$helper"
    # Cache payload integrity is tested above; here model its readiness to
    # exercise ownership, timeout, cache arrival and concurrent builders.
    socgen_cache_restore() { [[ -f $1/ready ]]; }
    entry="$work/entry"
    socgen_cache_acquire "$entry" "$work/destination" 1
    [[ $socgen_cache_status == MISS && $socgen_cache_lock == "$entry.lock" ]]
    socgen_cache_release
    [[ ! -d $entry.lock ]]

    mkdir "$entry.lock"
    if socgen_cache_acquire "$entry" "$work/destination" 1; then
      echo 'waiter acquired a foreign lock' >&2; exit 1
    else
      [[ $? == 2 ]]
    fi
    [[ -z $socgen_cache_lock ]]
    socgen_cache_release
    [[ -d $entry.lock ]]
    (
      # Another publisher produces a cache while still holding its lock.
      sleep() { mkdir -p "$entry"; touch "$entry/ready"; }
      socgen_cache_acquire "$entry" "$work/destination" 2
      [[ $socgen_cache_status == HIT && -z $socgen_cache_lock ]]
      socgen_cache_release
      [[ -d $entry.lock ]]
    )
    rmdir "$entry.lock"
    rm "$entry/ready"

    # Two real processes contend for one entry. An independent sentinel detects
    # overlapping critical sections, and EXIT releases the owned lock on failure.
    (
      trap socgen_cache_release EXIT
      socgen_cache_acquire "$entry" "$work/destination" 3
      mkdir "$work/critical"
      touch "$work/owner_ready"
      sleep 0.2
      rmdir "$work/critical"
    ) & owner=$!
    for ((i=0; i<100; i++)); do
      [[ ! -f $work/owner_ready ]] || break
      sleep 0.01
    done
    [[ -f $work/owner_ready ]]
    (
      trap socgen_cache_release EXIT
      socgen_cache_acquire "$entry" "$work/destination" 3
      mkdir "$work/critical"
      rmdir "$work/critical"
    ) & waiter=$!
    wait "$owner"
    wait "$waiter"
    [[ ! -d $entry.lock ]]
    set +e
    (
      trap socgen_cache_release EXIT
      socgen_cache_acquire "$entry" "$work/destination" 1
      exit 7
    )
    status=$?
    set -e
    [[ $status == 7 && ! -d $entry.lock ]]
    echo 'SOCGEN_CACHE_LOCK_PASS ownership=1 timeout=1 foreign_lock_preserved=1 cache_arrival=1 contention=1 failure_cleanup=1'
  BASH
  output, status = Open3.capture2e('bash', '-c', script, 'cache-lock-test',
                                File.join(root, 'tools/socgen/runtime/compile_cache.sh'), work)
  abort output unless status.success?
  puts output
end
puts 'SOCGEN_COMPILE_CACHE_PASS publish=2 restore=1 payload_tamper=1 metadata_tamper=1 cleanup_scope=1 locks=6 corruption_repair=2'
