# frozen_string_literal: true

require 'securerandom'
require 'tempfile'
require 'time'
require_relative '../artifacts/archive_verifier'
require_relative '../artifacts/publish'

# Project publishing commands share the CLI's path and resolution helpers.
# The plain CLI verifies an accepted lock. Make stages a candidate alongside
# the lock and commits it only after publication and replay have succeeded.
module SocgenProjectPublication
  def generate(argv)
    options = resolution_options(
      argv, 'socgen.rb generate --project FILE --out DIR [--lock FILE] [--replace] [--update-lock]',
      out: true, replace: true
    )
    out = inside_new_path(options.fetch(:out))
    lock = options.fetch(:lock)
    project = options.fetch(:project)
    if lock == project || [lock, project].any? { |path| path == out || path.start_with?("#{out}/") }
      error('output, project and allocation lock must be separate', 'SOCGEN-E424')
    end
    FileUtils.mkdir_p(File.dirname(out))
    with_publish_lock(out) do |wait, cleanup|
      if options[:update_lock]
        FileUtils.mkdir_p(File.dirname(lock))
        with_publish_lock(lock) do
          result = resolve_project(options)
          # Stage the lock on its own filesystem. Its rename is the final
          # commit point while the old output is still available for rollback.
          Tempfile.create(['.allocation-', '.yaml'], File.dirname(lock)) do |candidate|
            candidate.write(YAML.dump(result.fetch('allocation_lock')).sub(/\A---\s*\n/, ''))
            candidate.flush
            candidate.fsync
            generate_locked(out, options, result, candidate.path, wait, cleanup) do
              atomic_test_fail!('before_lock_commit')
              unless File.file?(lock) && FileUtils.compare_file(candidate.path, lock)
                File.rename(candidate.path, lock)
              end
            end
          end
        end
      else
        generate_locked(out, options, resolve_project(options), lock, wait, cleanup) {}
      end
    end
  end

  def generate_locked(out, options, result, lock_path, lock_wait_ms, cleanup_actions, &commit_lock)
    error("allocation lock does not exist: #{lock_path}; run config lock", 'SOCGEN-E424') unless File.file?(lock_path)
    accepted = load_yaml(lock_path)
    accepted_canonical = canonical_allocation_lock(accepted, options.fetch(:project))
    candidate_canonical = canonical_allocation_lock(result.fetch('allocation_lock'), options.fetch(:project))
    unless accepted_canonical == candidate_canonical
      error('allocation or project inputs changed; run config diff and config lock before generate', 'SOCGEN-E424')
    end
    orphan_backups = SocgenPipelinePublish.orphan_backups(out)
    if !File.exist?(out) && !orphan_backups.empty?
      error("final is missing while backup exists: #{relative(orphan_backups.first)}", 'SOCGEN-E424')
    end
    if File.directory?(out) && !Dir.empty?(out)
      reusable = begin
        verify(out)
        metadata = load_yaml(File.join(out, 'project_resolution.yaml'))
        accepted_archive_digest = yaml_digest(
          canonical_allocation_lock(accepted, options.fetch(:project))
        )
        metadata['allocation_lock_sha256'] == accepted_archive_digest &&
          load_yaml(File.join(out, 'lock.yaml'))['config_path'] == relative(options.fetch(:project))
      rescue SocgenDiagnostics::Error
        raise unless options[:replace]
        false
      end
      if reusable
        commit_lock.call
        puts "SOCGEN_CONFIG_GENERATE_PASS project=#{relative(options[:project])} out=#{relative(out)} reused=1"
        return
      end
      error('existing output differs; use --replace to publish a new verified result', 'SOCGEN-E424') unless
        options[:replace]
    end
    publish_candidate(
      out, options, result, lock_path,
      lock_wait_ms: lock_wait_ms, cleanup_actions: cleanup_actions, &commit_lock
    )
    puts "SOCGEN_CONFIG_GENERATE_PASS project=#{relative(options[:project])} out=#{relative(out)} reused=0"
  end

  def publish_candidate(out, options, result, lock_path, lock_wait_ms:, cleanup_actions:)
    parent = File.dirname(out)
    base = File.basename(out)
    staging = File.join(parent, ".#{base}.staging.#{$$}.#{SecureRandom.hex(6)}")
    backup = File.join(parent, ".#{base}.backup.#{$$}.#{SecureRandom.hex(6)}")
    published = false
    new_visible = false
    transaction_started_at = Time.now.utc.iso8601(6)
    begin
      FileUtils.mkdir_p(staging)
      atomic_test_fail!('before_check')
      compiler_args = [
        'ruby', SOCGEN, '--project', options.fetch(:project),
        '--allocation-lock', lock_path
      ]
      run_inner(compiler_args + ['--check'])
      atomic_test_fail!('after_check')
      run_inner(compiler_args + ['--out', staging])
      atomic_test_fail!('after_inner')
      archive_project_inputs(
        staging, lock_path, result,
        replace_requested: options.fetch(:replace), replaced_existing: File.exist?(out),
        lock_wait_ms: lock_wait_ms, cleanup_actions: cleanup_actions,
        transaction_started_at: transaction_started_at
      )
      atomic_test_fail!('after_archive')
      verify(staging)
      atomic_test_fail!('after_verify')
      verify_replay(staging, parent, base) if result.dig('project', 'schema') == 2
      atomic_test_fail!('after_replay')
      atomic_test_fail!('before_fsync')
      fsync_tree(staging)
      atomic_test_fail!('after_fsync')
      FileUtils.rm_rf(out) if File.directory?(out) && Dir.empty?(out)
      if File.exist?(out)
        error('existing output differs and --replace was not supplied', 'SOCGEN-E424') unless options[:replace]
        File.rename(out, backup)
        fsync_directory(parent)
        atomic_test_fail!('after_backup')
      end
      atomic_test_fail!('before_publish')
      File.rename(staging, out)
      new_visible = true
      atomic_test_fail!('after_publish')
      fsync_directory(parent)
      yield
      published = true
      new_visible = false
      # Once the allocation is committed, never roll back just the RTL.
      FileUtils.rm_rf(backup) if File.exist?(backup)
    rescue StandardError
      raise if published
      if new_visible && File.exist?(out)
        FileUtils.rm_rf(out)
        fsync_directory(parent)
      end
      if File.exist?(backup) && !File.exist?(out)
        File.rename(backup, out)
        fsync_directory(parent)
      end
      raise
    ensure
      FileUtils.rm_rf(staging) if File.exist?(staging) &&
                                  (published || ENV['SOCGEN_KEEP_FAILED_STAGING'] != '1')
      FileUtils.rm_rf(backup) if published && File.exist?(backup)
    end
  end

  def with_publish_lock(out)
    hold_ms = if ENV['SOCGEN_ENABLE_TEST_HOOKS'] == '1' && ENV['SOCGEN_ATOMIC_TEST_HOLD_MS']
                Integer(ENV.fetch('SOCGEN_ATOMIC_TEST_HOLD_MS'), 10)
              end
    SocgenPipelinePublish.with_lock(
      out: out,
      timeout_ms: Integer(ENV.fetch('SOCGEN_PUBLISH_LOCK_TIMEOUT_MS', '10000'), 10),
      stale_age_seconds: Integer(ENV.fetch('SOCGEN_STALE_PUBLISH_AGE_SECONDS', '3600'), 10),
      hold_ms: hold_ms
    ) { |lock_wait_ms, cleanup| yield(lock_wait_ms, cleanup) }
  end

  def verify_replay(out, parent, base)
    replay = File.join(parent, ".#{base}.replay.#{$$}.#{SecureRandom.hex(6)}")
    begin
      env = { 'SOCGEN_REPLAY_OUT' => replay }
      output, status = Open3.capture2e(env, File.join(out, 'replay.sh'), chdir: ROOT)
      $stdout.write(output)
      error('saved configuration replay failed', 'SOCGEN-E424') unless status.success?
      run_inner(['ruby', SOCGEN, '--verify', replay])
      source_lock = load_yaml(File.join(out, 'lock.yaml')).fetch('outputs')
      replay_lock = load_yaml(File.join(replay, 'lock.yaml')).fetch('outputs')
      stable_paths = (source_lock.keys | replay_lock.keys).grep(%r{\Agenerated/})
      error('saved configuration replay has no generated artifacts to compare', 'SOCGEN-E424') if stable_paths.empty?
      missing = stable_paths.find { |path| !source_lock.key?(path) || !replay_lock.key?(path) }
      error("saved configuration replay omitted #{missing}", 'SOCGEN-E424') if missing
      mismatch = stable_paths.find { |path| source_lock.fetch(path) != replay_lock.fetch(path) }
      error("saved configuration replay changed #{mismatch}", 'SOCGEN-E424') if mismatch
    ensure
      FileUtils.rm_rf(replay) if replay && File.exist?(replay)
    end
  end

  def atomic_test_fail!(stage)
    return unless ENV['SOCGEN_ENABLE_TEST_HOOKS'] == '1' && ENV['SOCGEN_ATOMIC_TEST_FAIL_AT'] == stage
    error("injected atomic generation failure at #{stage}", 'SOCGEN-E424')
  end

  def verify(out)
    metadata = SocgenPipelineArchiveVerifier.verify(out)
    verify_publish_report(out, metadata)
    allocation = load_yaml(File.join(out, 'allocation_lock.yaml'))
    verify_source_hashes(allocation, out: out)
    run_inner(['ruby', SOCGEN, '--verify', out])
    puts "SOCGEN_CONFIG_VERIFY_PASS project=#{metadata.fetch('name')} out=#{out}"
  end

  def verify_publish_report(out, metadata)
    report = load_yaml(File.join(out, 'publish_report.yaml'))
    required = %w[
      schema policy replace_requested replaced_existing reused project inner_lock_sha256
      candidate_content_sha256 published_content_sha256 lock_wait_ms cleanup_actions
      transaction_started_at candidate_completed_at
    ]
    error('publish report is not a strict schema-2 map', 'SOCGEN-E424') unless
      report.is_a?(Hash) && report.keys.sort == required.sort && report['schema'] == 2
    error('publish report policy mismatch', 'SOCGEN-E424') unless
      report['policy'] == 'verified_fsynced_sibling_atomic_rename'
    %w[replace_requested replaced_existing reused].each do |name|
      error("publish report #{name} is not boolean", 'SOCGEN-E424') unless [true, false].include?(report[name])
    end
    error('published output cannot describe a reused publication event', 'SOCGEN-E424') if report['reused']
    error('publish report project mismatch', 'SOCGEN-E424') unless report['project'] == metadata['name']
    error('publish report inner lock mismatch', 'SOCGEN-E424') unless
      report['inner_lock_sha256'] == metadata['inner_lock_sha256'] &&
      report['inner_lock_sha256'] == sha256(File.join(out, 'lock.yaml'))
    digests = %w[inner_lock_sha256 candidate_content_sha256 published_content_sha256]
    error('publish report contains an invalid digest', 'SOCGEN-E424') unless
      digests.all? { |name| report[name].is_a?(String) && report[name].match?(/\A[0-9a-f]{64}\z/) }
    error('publish report candidate and published hashes differ', 'SOCGEN-E424') unless
      report['candidate_content_sha256'] == report['published_content_sha256']
    error('published content hash mismatch', 'SOCGEN-E424') unless
      report['published_content_sha256'] == publish_content_sha256(out)
    error('publish report lock_wait_ms is invalid', 'SOCGEN-E424') unless
      report['lock_wait_ms'].is_a?(Integer) && report['lock_wait_ms'] >= 0
    error('publish report cleanup_actions is invalid', 'SOCGEN-E424') unless
      report['cleanup_actions'].is_a?(Array) && report['cleanup_actions'].all? { |name| name.is_a?(String) }
    %w[transaction_started_at candidate_completed_at].each do |name|
      Time.iso8601(report[name])
    rescue ArgumentError, TypeError
      error("publish report #{name} is invalid", 'SOCGEN-E424')
    end
  end

  def archive_project_inputs(out, lock, result,
                             replace_requested:, replaced_existing:, lock_wait_ms:, cleanup_actions:,
                             transaction_started_at:)
    project_path = File.join(out, 'project.yaml')
    archived_lock = load_yaml(lock)
    archived_lock['project'] = 'project.yaml'
    archived_lock['project_sha256'] = sha256(File.join(out, 'project.yaml'))
    allocation_path = File.join(out, 'allocation_lock.yaml')
    atomic_yaml(allocation_path, archived_lock)
    inner_lock_path = File.join(out, 'lock.yaml')
    inner_lock = load_yaml(inner_lock_path)
    inner_sources = inner_lock.fetch('sources', {})
    inner_sources['project.yaml'] = sha256(project_path) if inner_sources.key?('project.yaml')
    inner_sources['allocation_lock.yaml'] = sha256(allocation_path) if
      inner_sources.key?('allocation_lock.yaml')
    atomic_yaml(inner_lock_path, inner_lock)
    atomic_yaml(File.join(out, 'resolved_config.yaml'), result.fetch('config'))
    content_sha256 = publish_content_sha256(out)
    publish_report = {
      'schema' => 2, 'policy' => 'verified_fsynced_sibling_atomic_rename',
      'replace_requested' => replace_requested,
      'replaced_existing' => replaced_existing,
      'reused' => false,
      'project' => result.dig('config', 'name'),
      'inner_lock_sha256' => sha256(File.join(out, 'lock.yaml')),
      'candidate_content_sha256' => content_sha256,
      'published_content_sha256' => content_sha256,
      'lock_wait_ms' => lock_wait_ms,
      'cleanup_actions' => cleanup_actions,
      'transaction_started_at' => transaction_started_at,
      'candidate_completed_at' => Time.now.utc.iso8601(6)
    }
    atomic_yaml(File.join(out, 'publish_report.yaml'), publish_report)
    metadata = {
      'schema' => 1, 'name' => result.dig('config', 'name'),
      'project_sha256' => sha256(File.join(out, 'project.yaml')),
      'allocation_lock_sha256' => sha256(File.join(out, 'allocation_lock.yaml')),
      'resolved_config_sha256' => sha256(File.join(out, 'resolved_config.yaml')),
      'inner_lock_sha256' => sha256(File.join(out, 'lock.yaml')),
      'publish_report_sha256' => sha256(File.join(out, 'publish_report.yaml'))
    }

    metadata_path = File.join(out, 'project_resolution.yaml')
    atomic_yaml(metadata_path, metadata)
    manifest = [
      "#{metadata['project_sha256']}  project.yaml",
      "#{metadata['allocation_lock_sha256']}  allocation_lock.yaml",
      "#{metadata['resolved_config_sha256']}  resolved_config.yaml",
      "#{metadata['publish_report_sha256']}  publish_report.yaml",
      "#{sha256(metadata_path)}  project_resolution.yaml"
    ]

    manifest = manifest.join("\n") + "\n"
    File.write(File.join(out, 'project_manifest.sha256'), manifest)
  end

  def publish_content_sha256(root)
    # Frontend metadata is appended after the generator publisher has
    # committed its report; its own kconfig_manifest.sha256 protects it.
    excluded = %w[
      publish_report.yaml project_resolution.yaml project_manifest.sha256
      socgen.config kconfig_project.json kconfig_manifest.sha256
    ]
    files = Dir.glob(File.join(root, '**', '*'), File::FNM_DOTMATCH).select { |path| File.file?(path) }
    records = files.filter_map do |path|
      relative_path = Pathname.new(path).relative_path_from(Pathname.new(root)).to_s
      # Build/run diagnostics are deliberately outside the published content
      # contract.  Simulation and verification commands may append logs after
      # generation; those files must not invalidate the generated artifact.
      top_level = relative_path.split(File::SEPARATOR, 2).first
      runtime_tree = top_level == 'obj' || top_level.start_with?('obj_') ||
                     %w[xsim work].include?(top_level)
      next if excluded.include?(relative_path) || relative_path.end_with?('.log', '.jou') || runtime_tree
      "#{relative_path}\0#{sha256(path)}\n"
    end
    Digest::SHA256.hexdigest(records.sort.join)
  end

  def fsync_tree(root)
    entries = Dir.glob(File.join(root, '**', '*'), File::FNM_DOTMATCH).reject do |path|
      %w[. ..].include?(File.basename(path))
    end
    entries.each do |path|
      stat = File.lstat(path)
      error("publish tree contains symlink #{relative(path)}", 'SOCGEN-E424') if stat.symlink?
      fsync_file(path) if stat.file?
    end
    directories = entries.select { |path| File.directory?(path) }
    directories.sort_by { |path| -path.count(File::SEPARATOR) }.each { |path| fsync_directory(path) }
    fsync_directory(root)
  rescue Errno::ENOENT => exception
    error("publish tree changed during fsync: #{exception.message}", 'SOCGEN-E424')
  end

  def fsync_file(path)
    File.open(path, File::RDONLY) { |file| file.fsync }
  rescue SystemCallError => exception
    error("cannot fsync file #{relative(path)}: #{exception.message}", 'SOCGEN-E424')
  end

  def fsync_directory(path)
    File.open(path, File::RDONLY) { |directory| directory.fsync }
  rescue SystemCallError => exception
    error("cannot fsync directory #{relative(path)}: #{exception.message}", 'SOCGEN-E424')
  end

  def verify_source_hashes(allocation, out:)
    root_sources = {
      allocation.fetch('project') => allocation.fetch('project_sha256'),
      **allocation.fetch('base_sources'), **allocation.fetch('catalog_sources')
    }
    if allocation['platform_profile']
      profile = allocation.fetch('platform_profile')
      root_sources["soc/platform_profiles/#{profile.fetch('name')}.yaml"] = profile.fetch('sha256')
      root_sources['soc/platform_profiles/profile_schema.yaml'] = profile.fetch('schema_sha256')
    end
    if allocation['source_bundle_catalog']
      bundle = allocation.fetch('source_bundle_catalog')
      root_sources[bundle.fetch('source')] = bundle.fetch('sha256')
    end
    root_sources.each do |path, expected|
      source = path == 'project.yaml' ? File.join(out, path) : File.join(ROOT, path)
      error("project source is missing: #{path}", 'SOCGEN-E424') unless File.file?(source)
      error("project source checksum mismatch: #{path}", 'SOCGEN-E424') unless sha256(source) == expected
    end
  end

  def canonical_allocation_lock(lock, project)
    value = Marshal.load(Marshal.dump(lock))
    value['project'] = 'project.yaml'
    value['project_sha256'] = sha256(project)
    value
  end

  def yaml_digest(value)
    Digest::SHA256.hexdigest(YAML.dump(value).sub(/\A---\s*\n/, ''))
  end
end
