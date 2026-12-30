# frozen_string_literal: true

require 'digest'
require 'yaml'
require_relative '../diagnostics'

# Pure archive-contract verification apart from reading the candidate tree.
# Inner generated-output verification and live source checks remain separate.
module SocgenPipelineArchiveVerifier
  module_function

  REQUIRED = %w[
    lock.yaml project.yaml allocation_lock.yaml resolved_config.yaml
    project_resolution.yaml project_manifest.sha256 publish_report.yaml
  ].freeze

  def verify(out)
    REQUIRED.each do |name|
      fail_verify("project output is missing #{name}") unless File.file?(File.join(out, name))
    end
    metadata_path = File.join(out, 'project_resolution.yaml')
    metadata = load_yaml(metadata_path)
    expected = {
      'project.yaml' => metadata.fetch('project_sha256'),
      'allocation_lock.yaml' => metadata.fetch('allocation_lock_sha256'),
      'resolved_config.yaml' => metadata.fetch('resolved_config_sha256'),
      'publish_report.yaml' => metadata.fetch('publish_report_sha256'),
      'project_resolution.yaml' => sha256(metadata_path)
    }

    actual = File.read(File.join(out, 'project_manifest.sha256')).lines(chomp: true)
    lines = expected.map { |name, digest| "#{digest}  #{name}" }
    fail_verify('project manifest checksum list mismatch') unless actual == lines
    expected.each do |name, digest|
      fail_verify("project archive checksum mismatch: #{name}") unless sha256(File.join(out, name)) == digest
    end
    metadata.freeze
  rescue KeyError => error
    fail_verify("project archive metadata is missing #{error.key}")
  end

  def load_yaml(path)
    YAML.safe_load(File.read(path), permitted_classes: [], aliases: false)
  rescue Psych::Exception => error
    fail_verify("cannot parse #{File.basename(path)}: #{error.message}")
  end

  def sha256(path)
    Digest::SHA256.file(path).hexdigest
  end

  def fail_verify(message)
    raise SocgenDiagnostics::Error.new(
      message, code: 'SOCGEN-E424', context: 'project archive verification',
      hint: 'regenerate the project from its accepted project and allocation lock'
    )
  end
end
