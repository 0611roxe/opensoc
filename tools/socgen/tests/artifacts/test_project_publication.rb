#!/usr/bin/env ruby
# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'open3'
require 'tmpdir'

# Exercise the real resolver and the compiler whenever a populated workspace
# is selected. Keep both the project copy and all failure injection private.
original = ENV['SOCGEN_PROJECT']
if original.to_s.empty?
  puts 'SOCGEN_PROJECT_PUBLICATION_SKIP reason=no_project_selected'
  exit
end
root = File.expand_path('../../../..', __dir__)
build = File.join(root, 'build', 'socgen')
FileUtils.mkdir_p(build)
Dir.mktmpdir('publication_', build) do |dir|
  input = File.join(dir, 'project.yaml')
  lock = File.join(dir, 'allocation.yaml')
  out = File.join(dir, 'generated')
  FileUtils.cp(File.expand_path(original, root), input)
  generate = lambda do |stage = nil|
    env = { 'SOCGEN_ENABLE_TEST_HOOKS' => '1', 'SOCGEN_ATOMIC_TEST_FAIL_AT' => stage }
    text, status = Open3.capture2e(env, 'ruby', 'tools/socgen/socgen.rb', 'generate',
                                   '--project', input, '--lock', lock, '--out', out,
                                   '--update-lock', '--replace', chdir: root)
    expected = stage ? !status.success? && text.include?("injected atomic generation failure at #{stage}") : status.success?
    abort "unexpected publication result\n#{text}" unless expected
  end
  generate.call('before_lock_commit')
  abort 'failed initial publication left a lock or output' if File.exist?(lock) || File.exist?(out)
  generate.call
  snapshot = lambda do
    [lock, *Dir.glob("#{out}/**/*").select { |file| File.file?(file) }].to_h do |file|
      [file, Digest::SHA256.file(file).hexdigest]
    end
  end
  before = snapshot.call
  File.open(input, 'a') { |file| file.puts "\n# publication rollback test" }
  %w[after_backup after_publish before_lock_commit].each do |stage|
    generate.call(stage)
    abort "#{stage} changed accepted files" unless snapshot.call == before
  end
  generate.call
  abort 'successful publication retained the old allocation' if snapshot.call.fetch(lock) == before.fetch(lock)
  abort 'published input is stale' unless FileUtils.compare_file(input, File.join(out, 'project.yaml'))
end
puts 'SOCGEN_PROJECT_PUBLICATION_PASS'
