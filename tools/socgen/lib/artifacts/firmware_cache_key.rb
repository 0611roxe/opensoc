#!/usr/bin/env ruby
# frozen_string_literal: true

require 'digest'
require 'json'
require 'pathname'
require 'yaml'
require_relative 'software_dependencies'

# Produces a path-independent key for the generated bare-metal image.  Only
# inputs consumed by the firmware builder participate; RTL and runtime seed
# changes therefore do not invalidate the firmware cache.
module SocgenFirmwareCacheKey
  module_function

  def calculate(generated:, root:, compiler_version:, code_model: ENV.fetch('SOCGEN_FW_CODE_MODEL', 'medany'))
    code_model = 'medany' if code_model == ''
    fail_key('SOCGEN_FW_CODE_MODEL must be medlow or medany') unless %w[medlow medany].include?(code_model)
    generated = File.realpath(generated)
    root = File.realpath(root)
    contract_path = File.join(generated, 'generated', 'build_contract.yaml')
    contract = YAML.safe_load(File.read(contract_path), permitted_classes: [], aliases: false)
    fail_key('invalid schema-2 build contract') unless
      contract.is_a?(Hash) && contract['schema'] == 1 && contract['project_schema'] == 2

    generated_inputs = %w[
      build_contract.yaml socgen_platform.h socgen_irqs.h socgen_linker.ld
    ].map { |name| File.join(generated, 'generated', name) }
    generated_inputs.concat(contract.fetch('generated_sources', []).map do |relative|
      fail_key("unsafe generated firmware source #{relative}") if
        Pathname.new(relative).absolute? || relative.split('/').include?('..') || relative.include?('/')
      File.join(generated, 'generated', relative)
    end)
    generated_inputs.concat(contract.fetch('generated_headers', []).map do |relative|
      fail_key("unsafe generated firmware header #{relative}") if
        Pathname.new(relative).absolute? || relative.split('/').include?('..') || relative.include?('/')
      File.join(generated, 'generated', relative)
    end)
    source_inputs = SocgenSoftwareDependencies.contract_inputs(root: root, contract: contract)
                                               .map { |relative| File.join(root, relative) }
    tool_inputs = %w[
      tools/socgen/runtime/build_project_firmware.sh
      tools/socgen/runtime/build_riscv_firmware.sh
      tools/socgen/lib/artifacts/firmware_cache_key.rb
      tools/socgen/lib/artifacts/software_dependencies.rb
      tools/socgen/artifacts/verify_firmware_elf.rb
      tools/socgen/lib/contracts/firmware_elf_contract.rb
    ].map { |relative| File.join(root, relative) }
    files = (generated_inputs + source_inputs + tool_inputs).map do |path|
      fail_key("firmware input is missing: #{path}") unless File.file?(path)
      [logical_path(path, generated, root), Digest::SHA256.file(path).hexdigest]
    end.sort
    payload = {
      'schema' => 2,
      'compiler_version' => compiler_version,
      'code_model' => code_model,
      'contract' => contract,
      'files' => files
    }
    Digest::SHA256.hexdigest(JSON.generate(payload))
  rescue KeyError, Psych::Exception => error
    fail_key("cannot read firmware contract: #{error.message.lines.first.to_s.strip}")
  end

  def logical_path(path, generated, root)
    real = File.realpath(path)
    if real.start_with?("#{generated}/")
      "generated/#{Pathname.new(real).relative_path_from(Pathname.new(generated))}"
    elsif real.start_with?("#{root}/")
      "root/#{Pathname.new(real).relative_path_from(Pathname.new(root))}"
    else
      fail_key("firmware input escapes allowed roots: #{path}")
    end
  end

  def fail_key(message)
    abort "SOCGEN_CACHE_ERROR #{message}"
  end
end

if $PROGRAM_NAME == __FILE__
  abort 'usage: firmware_cache_key.rb GENERATED ROOT COMPILER_VERSION' unless ARGV.length == 3
  puts SocgenFirmwareCacheKey.calculate(
    generated: ARGV.fetch(0), root: ARGV.fetch(1), compiler_version: ARGV.fetch(2)
  )
end
