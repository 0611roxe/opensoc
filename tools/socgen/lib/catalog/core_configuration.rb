# frozen_string_literal: true

require 'pathname'
require_relative '../diagnostics'

# Optional implementation configuration. The compiler has no knowledge of a
# particular CPU; its manifest declares the emitter and its complete output set.
module SocgenCoreConfiguration
  ROOT = File.expand_path('../../../..', __dir__)
  module_function

  def validate(value, root: ROOT)
    return nil if value.nil?

    error('configuration must declare emitter, module and files') unless
      value.is_a?(Hash) && value.keys.sort == %w[emitter files module]
    path = value['emitter']
    error('configuration emitter must be a repository Ruby file') unless
      path.is_a?(String) && !Pathname.new(path).absolute? && !path.split('/').include?('..') &&
      path.end_with?('.rb') && File.file?(File.join(root, path)) &&
      File.realpath(File.join(root, path)).start_with?("#{File.realpath(root)}/")
    error('configuration module must be a Ruby constant') unless
      value['module'].is_a?(String) && value['module'].match?(/\A[A-Z]\w*(?:::[A-Z]\w*)*\z/)
    files = value['files']
    error('configuration files must be unique artifact basenames') unless
      files.is_a?(Array) && !files.empty? && files.uniq == files && files.all? do |file|
        file.is_a?(String) && file.match?(/\A[a-zA-Z][a-zA-Z0-9_]*\.(sv|svh|tsv|yaml)\z/)
      end
    Marshal.load(Marshal.dump(value))
  end

  def emit(ir)
    implementations = ir.fetch('source_contract').fetch('master_implementations', [])
    implementations.each_with_object({}) do |implementation, files|
      contract = validate(implementation['configuration'])
      next unless contract

      require File.join(ROOT, contract.fetch('emitter'))
      emitter = contract.fetch('module').split('::').inject(Object) { |scope, name| scope.const_get(name, false) }
      begin
        outputs = emitter.emit(ir)
      rescue StandardError => exception
        error("#{implementation.fetch('provider')} configuration failed: #{exception.message}")
      end
      error('configuration output set differs from its manifest') unless
        outputs.is_a?(Hash) && outputs.keys.sort == contract.fetch('files').sort &&
        outputs.values.all? { |contents| contents.is_a?(String) }
      error('configuration emitters produce duplicate artifact names') unless (files.keys & outputs.keys).empty?
      files.merge!(outputs)
    end
  end

  def error(message)
    raise SocgenDiagnostics::Error.new(message, code: 'SOCGEN-E530', context: 'core configuration',
                                       hint: 'fix the implementation configuration manifest')
  end
end
