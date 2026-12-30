# frozen_string_literal: true

require 'yaml'
require_relative '../diagnostics'

module SocgenConfigLoader
  module_function

  def load(path, root:, stack: [])
    real_path = File.realpath(path)
    if stack.include?(real_path)
      raise SocgenDiagnostics::Error.new(
        "configuration inheritance cycle: #{(stack + [real_path]).join(' -> ')}",
        code: 'SOCGEN-E102', context: real_path, hint: 'remove the cyclic base_config reference'
      )
    end
    raw = YAML.safe_load(File.read(real_path), permitted_classes: [], aliases: false)
    unless raw.is_a?(Hash)
      raise SocgenDiagnostics::Error.new("configuration #{real_path} must be a map", code: 'SOCGEN-E101')
    end
    base_ref = raw['base_config']
    return [raw, [real_path]] if base_ref.to_s.empty?

    base_path = File.expand_path(base_ref.to_s, File.dirname(real_path))
    unless inside_root?(base_path, root)
      raise SocgenDiagnostics::Error.new(
        "base_config must stay inside repository: #{base_ref}", code: 'SOCGEN-E102', context: real_path
      )
    end
    unless File.file?(base_path)
      raise SocgenDiagnostics::Error.new(
        "base_config not found: #{base_path}", code: 'SOCGEN-E102', context: real_path
      )
    end
    base_config, base_sources = load(base_path, root: root, stack: stack + [real_path])
    [deep_merge(base_config, raw), base_sources + [real_path]]
  rescue Psych::Exception => error
    raise SocgenDiagnostics::Error.new(
      "invalid YAML in #{path}: #{error.message}", code: 'SOCGEN-E101', context: path,
      hint: 'fix YAML syntax; aliases and arbitrary Ruby objects are not allowed'
    )
  rescue Errno::ENOENT
    raise SocgenDiagnostics::Error.new("configuration not found: #{path}", code: 'SOCGEN-E101', context: path)
  end

  def deep_merge(base, override)
    base.merge(override) do |_key, left, right|
      left.is_a?(Hash) && right.is_a?(Hash) ? deep_merge(left, right) : right
    end
  end

  def inside_root?(path, root)
    expanded_root = File.expand_path(root)
    path == expanded_root || path.start_with?("#{expanded_root}#{File::SEPARATOR}")
  end
end
