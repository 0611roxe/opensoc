# frozen_string_literal: true

require 'pathname'
require_relative '../diagnostics'

# Conservative source closure without requiring a cross compiler for generation.
# Literal includes in every conditional branch are tracked; macro includes are
# rejected rather than silently omitted from the archive/cache contract.
module SocgenSoftwareDependencies
  GENERATED_HEADERS = %w[
    socgen_platform.h socgen_irqs.h socgen_devices.h socgen_info.h socgen_test_registry.h
  ].freeze
  module_function

  def generated_headers(config)
    GENERATED_HEADERS + ["#{config}.h", "#{config}_irq.h", "#{config}_ocn_cfg.h", "#{config}_memory.ldh"]
  end

  def collect(root:, sources:, headers: [], include_dirs: [], generated_headers: GENERATED_HEADERS)
    root = File.realpath(root)
    directories = include_dirs.map do |path|
      resolved = inside(root, path, allow_root: true)
      fail_dependency("include directory is missing: #{path}") unless File.directory?(resolved)
      resolved
    end
    pending = sources.map { |path| [inside(root, path), path.match?(/\.(?:s|inc)\z/i), false] } +
              headers.map { |path| [inside(root, path), path.match?(/\.(?:s|inc)\z/i), true] }
    visited = {}
    dependencies = {}
    until pending.empty?
      path, assembly, explicit = pending.shift
      next if explicit && dependencies[path]
      next if visited[[path, assembly]]
      fail_dependency("software input is missing: #{path}") unless File.file?(path)
      visited[[path, assembly]] = true
      dependencies[path] = true
      # Join continuations before removing comments, while preserving strings.
      source = File.binread(path).gsub(/\\\r?\n/, '')
      source = source.gsub(%r{"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|/\*.*?\*/|//[^\n]*}m) do |token|
        token.start_with?('/*', '//') ? token.gsub(/[^\n]/, ' ') : token
      end
      source.scan(/^[ \t]*#[ \t]*(include_next|include|import)\b[ \t]*([^\n]+)/).each do |directive, operand|
        match = operand.strip.match(/\A(?:"([^"]+)"|<([^>]+)>)\s*\z/)
        fail_dependency("use literal #include paths in #{path}: #{operand.strip}") unless
          directive == 'include' && match
        name = match[1] || match[2]
        search = match[1] ? [File.dirname(path), *directories] : directories
        # Generated headers precede configured -I directories in the builder,
        # but a quoted include searches the including file's directory first.
        local = match[1] && File.join(File.dirname(path), name)
        next if generated_headers.include?(name) && !(local && File.file?(local))
        found = search.map { |directory| File.expand_path(name, File.realpath(directory)) }.find { |candidate| File.file?(candidate) }
        if found
          pending.unshift([inside(root, found), assembly, false])
        elsif match[1]
          fail_dependency("included file #{name} not found from #{path}")
        end
        # Unresolved angle includes belong to the compiler's system headers.
      end
      next unless assembly

      # GNU as resolves .include/.incbin against its working directory, then -I.
      # Keep binary payloads in the inventory without interpreting them as text.
      source.scan(/(?:^|;)[ \t]*\.(include|incbin)\b([^\n;]*)/).each do |directive, operand|
        match = operand.strip.match(/\A"([^"\\]+)"\s*((?:,\s*(?:0[xX][0-9a-fA-F]+|[0-9]+)\s*){0,2})(?:#.*)?\z/)
        fail_dependency("use literal .#{directive} paths in #{path}: #{operand.strip}") unless
          match && (directive == 'incbin' || match[2].empty?)
        name = match[1]
        found = [root, *directories].map { |directory| File.expand_path(name, File.realpath(directory)) }
                                    .find { |candidate| File.file?(candidate) }
        fail_dependency("assembly input #{name} not found from #{path}") unless found
        dependency = inside(root, found)
        if directive == 'include'
          pending.unshift([dependency, true, false])
        else
          dependencies[dependency] = true
        end
      end
    end
    dependencies.keys.map { |path| Pathname.new(path).relative_path_from(Pathname.new(root)).to_s }.sort
  rescue Errno::ENOENT => error
    fail_dependency(error.message)
  end

  def contract_inputs(root:, contract:)
    collect(root: root, sources: [contract.fetch('startup'), *contract.fetch('sources')],
            headers: contract.fetch('headers', []), include_dirs: contract.fetch('include_dirs', []),
            generated_headers: contract.fetch('generated_headers', GENERATED_HEADERS))
  end

  def verify_contract!(root:, contract:)
    expected = [contract.fetch('startup'), *contract.fetch('sources'), *contract.fetch('headers', [])]
               .map { |path| Pathname.new(File.expand_path(path, root)).relative_path_from(Pathname.new(root)).to_s }
               .uniq.sort
    actual = contract_inputs(root: root, contract: contract)
    fail_dependency('software include resolution changed; regenerate the project') unless actual == expected
  end

  def inside(root, path, allow_root: false)
    expanded = File.expand_path(path, root)
    fail_dependency("software input escapes repository: #{path}") unless expanded.start_with?("#{root}/") || (allow_root && expanded == root)
    real = File.realpath(expanded)
    fail_dependency("software input escapes repository: #{path}") unless real.start_with?("#{root}/") || (allow_root && real == root)
    # Preserve the compiler's spelling: relative includes in symlinked headers
    # are resolved beside the symlink, not beside its final target.
    expanded
  end

  def fail_dependency(message)
    raise SocgenDiagnostics::Error.new(message, code: 'SOCGEN-E610', context: 'software dependencies')
  end
end
