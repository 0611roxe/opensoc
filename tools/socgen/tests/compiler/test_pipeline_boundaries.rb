#!/usr/bin/env ruby
# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'tmpdir'
require 'yaml'
require_relative '../../lib/artifacts/archive_verifier'
require_relative '../../lib/artifacts/publish'

ROOT = File.expand_path('../../../..', __dir__)
BUILD = File.join(ROOT, 'build', 'socgen')
FileUtils.mkdir_p(BUILD)

launcher_source = File.read(File.join(ROOT, 'tools', 'socgen', 'socgen.rb'))
generator_source = File.read(File.join(ROOT, 'tools/socgen/lib/compiler/generator_application.rb'))
emission_service_source = %w[lib/compiler/artifact_emission_service.rb lib/compiler/structural_emission_service.rb].map do |name|
  File.read(File.join(ROOT, 'tools', 'socgen', name))
end.join("\n")
orchestration_source = generator_source + emission_service_source
abort 'CLI launcher does not delegate to generator application' unless
  launcher_source.include?("require_relative 'lib/compiler/generator_application'")
abort 'CLI launcher does not delegate project commands to the unified frontend' unless
  launcher_source.include?("require_relative 'lib/cli/project'")
abort 'CLI launcher contains generation implementation' if launcher_source.lines.length > 24
abort 'generator orchestration bypasses the publish filesystem boundary' if
  generator_source.match?(/\bFile\.write\b|\bFileUtils\.(?:mkdir_p|chmod|mv|rm_rf)\b/)
abort 'generator orchestration bypasses the compiler PublishStage' if
  generator_source.include?('SocgenPipelinePublish.write_candidate') ||
  generator_source.include?('SocgenPipelinePublish.prepare_candidate')
abort 'generator orchestration bypasses the artifact emission service' unless
  generator_source.include?('SocgenArtifactEmissionService.call(resolved_ir)')
abort 'generator orchestration bypasses the structural emission service' unless
  generator_source.include?('SocgenStructuralEmissionService.call(')
%w[SocgenSoftwareEmitter SocgenUnifiedManifestEmitter SocgenReportEmitter SocgenFpgaPlatformEmitter].each do |emitter|
  abort "generator orchestration directly schedules #{emitter}" if
    generator_source.match?(/#{emitter}\.(?:emit|emit_files)\b/)
end
%w[SocgenTypedChainEmitter SocgenProjectCompositionEmitter
   SocgenGenericFabricEmitter SocgenContractEmitter SocgenIntegrationArtifactEmitter
   SocgenIntegrationEmitter SocgenCompositionEmitter].each do |emitter|
  abort "generator orchestration directly schedules #{emitter}" if
    generator_source.match?(/#{emitter}\.(?:emit|emit_resolved)\b/)
end
%w[ResolveStage PlanStage IrBuildStage BindStage EmitStage PublishStage VerifyStage].each do |stage|
  abort "generator orchestration does not use compiler #{stage}" unless
    orchestration_source.include?("SocgenCompiler::#{stage}")
end
compiler_source = File.read(File.join(ROOT, 'tools/socgen/lib/compiler/compiler.rb'))
%w[FabricConfigAdapter ProjectSpecAdapter].each do |adapter|
  abort "compiler lacks #{adapter}" unless compiler_source.include?("module #{adapter}")
end
abort 'project adapter still consumes the schema-1 compatibility projection' if
  compiler_source.include?("resolution.fetch('config')")
abort 'project adapter does not consume the authoritative schema-2 model' unless
  compiler_source.include?("resolution.fetch('model')")
abort 'project IR path does not use the native ProjectResolution builder' unless
  compiler_source.include?('SocgenIR.build_from_project_resolution(')
abort 'BindStage does not enforce the ResolvedIR input boundary' unless
  compiler_source.match?(/module BindStage.*?require_resolved_ir!\(ir, stage: 'BindStage'\)/m)
abort 'EmitStage does not enforce the ResolvedIR input boundary' unless
  compiler_source.match?(/module EmitStage.*?require_resolved_ir!\(ir, stage: \"EmitStage\(#\{name\}\)\"\)/m)
abort 'compiler ResolvedIR boundary does not use the canonical validator' unless
  compiler_source.include?('SocgenResolvedIR.validate!(ir)')

catalog_consumers = %w[
  lib/project/project_resolver.rb lib/catalog/source_bundle_loader.rb lib/catalog/software_provider_registry.rb
  lib/catalog/capabilities.rb
]
legacy_catalog_reads = [
  /entry\.dig\('binding'/, /entry\.fetch\('binding'/,
  /entry\.dig\('providers'/, /entry\.fetch\('providers'/,
  /entry\.dig\('implementation'/, /entry\.fetch\('implementation'/,
  /entry\[['\"]implementations['\"]\]/
]
catalog_consumers.each do |relative|
  source = File.read(File.join(ROOT, 'tools', 'socgen', relative))
  abort "#{relative} bypasses canonical Catalog implementation contract" if
    legacy_catalog_reads.any? { |pattern| source.match?(pattern) }
end

Dir.mktmpdir('pipeline_boundaries_', BUILD) do |work|
  out = File.join(work, 'product')
  candidate = File.join(work, 'candidate', 'nested')
  payload = File.join(candidate, 'payload.txt')
  SocgenPipelinePublish.prepare_candidate(candidate)
  SocgenPipelinePublish.write_candidate(payload, "payload\n", mode: 0o640)
  abort 'candidate writer did not preserve payload or mode' unless
    File.read(payload) == "payload\n" && (File.stat(payload).mode & 0o777) == 0o640
  stale = File.join(work, '.product.staging.1234.deadbeef')
  fresh = File.join(work, '.product.replay.1234.cafebabe')
  unrelated = File.join(work, '.product.staging.bad')
  [stale, fresh, unrelated].each { |path| FileUtils.mkdir_p(path) }
  old = Time.now - 7200
  File.utime(old, old, stale)
  removed = nil
  SocgenPipelinePublish.with_lock(out: out, timeout_ms: 1000, stale_age_seconds: 3600) do |wait, cleanup|
    abort 'fresh publish lock waited unexpectedly' unless wait < 1000
    removed = cleanup
  end
  abort 'stale publication cleanup contract mismatch' unless
    removed == [File.basename(stale)] && !File.exist?(stale) && File.directory?(fresh) && File.directory?(unrelated)

  held = Queue.new
  release = Queue.new
  holder = Thread.new do
    SocgenPipelinePublish.with_lock(out: out, timeout_ms: 1000, stale_age_seconds: 3600) do
      held << true
      release.pop
    end
  end
  held.pop
  begin
    SocgenPipelinePublish.with_lock(out: out, timeout_ms: 20, stale_age_seconds: 3600) {}
    abort 'concurrent publisher unexpectedly acquired an active lock'
  rescue SocgenDiagnostics::Error => error
    abort "publish timeout diagnostic mismatch: #{error.formatted}" unless error.code == 'SOCGEN-E424'
  ensure
    release << true
    holder.join
  end

  archive = File.join(work, 'archive')
  FileUtils.mkdir_p(archive)
  payloads = {
    'project.yaml' => "schema: 2\n",
    'allocation_lock.yaml' => "allocation_schema: 1\n",
    'resolved_config.yaml' => "schema: 1\n",
    'publish_report.yaml' => "schema: 2\n",
    'lock.yaml' => "lock_schema: 1\n"
  }
  payloads.each { |name, contents| File.write(File.join(archive, name), contents) }
  digest = ->(name) { Digest::SHA256.file(File.join(archive, name)).hexdigest }
  metadata = {
    'name' => 'unit', 'project_sha256' => digest.call('project.yaml'),
    'allocation_lock_sha256' => digest.call('allocation_lock.yaml'),
    'resolved_config_sha256' => digest.call('resolved_config.yaml'),
    'publish_report_sha256' => digest.call('publish_report.yaml')
  }
  File.write(File.join(archive, 'project_resolution.yaml'), YAML.dump(metadata))
  expected = {
    'project.yaml' => metadata.fetch('project_sha256'),
    'allocation_lock.yaml' => metadata.fetch('allocation_lock_sha256'),
    'resolved_config.yaml' => metadata.fetch('resolved_config_sha256'),
    'publish_report.yaml' => metadata.fetch('publish_report_sha256'),
    'project_resolution.yaml' => digest.call('project_resolution.yaml')
  }
  File.write(File.join(archive, 'project_manifest.sha256'),
             expected.map { |name, hash| "#{hash}  #{name}" }.join("\n") + "\n")
  verified = SocgenPipelineArchiveVerifier.verify(archive)
  abort 'archive verifier did not return frozen metadata' unless verified.frozen? && verified['name'] == 'unit'
  File.open(File.join(archive, 'project.yaml'), 'a') { |file| file.puts '# tampered' }
  begin
    SocgenPipelineArchiveVerifier.verify(archive)
    abort 'archive tamper unexpectedly verified'
  rescue SocgenDiagnostics::Error => error
    abort "archive tamper diagnostic mismatch: #{error.formatted}" unless error.code == 'SOCGEN-E424'
  end
end

puts 'SOCGEN_PIPELINE_BOUNDARIES_PASS pure_orchestrator=1 catalog_contract=4 candidate_write=1 publish_lock=2 stale=1 preserved=2 archive=1 tamper=1'
