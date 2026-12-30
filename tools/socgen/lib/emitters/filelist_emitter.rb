# frozen_string_literal: true

# Replays already-resolved source closures. Source selection and ordering are
# planner responsibilities; this emitter only materializes the IR contract.
module SocgenFilelistEmitter
  class Error < StandardError; end

  module_function

  def emit(resolved_ir)
    filelists = resolved_ir.fetch('filelists')
    raise Error, 'resolved IR filelists must be a non-empty map' unless filelists.is_a?(Hash) && !filelists.empty?
    filelists.to_h do |name, contents|
      raise Error, "invalid filelist path #{name.inspect}" unless
        name.to_s.match?(%r{\A(?:generated/)?[a-zA-Z0-9_.-]+\.f\z})
      raise Error, "filelist #{name} contents must be a string" unless contents.is_a?(String)
      [name, contents]
    end
  rescue KeyError => error
    raise Error, "resolved IR missing #{error.key}"
  end
end
