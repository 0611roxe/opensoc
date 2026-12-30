# frozen_string_literal: true

require 'pathname'

# Converts a locked generated filelist into a relocatable absolute-path view
# for simulator build directories. Defines remain byte-for-byte unchanged.
module SocgenFilelistMaterializer
  class Error < StandardError; end

  module_function

  def materialize(contents, base_dir:)
    base = File.realpath(base_dir)
    lines = contents.lines(chomp: true).filter_map do |raw|
      line = raw.strip
      next if line.empty?

      if line.start_with?('+incdir+')
        "+incdir+#{resolve(line.delete_prefix('+incdir+'), base, directory: true)}"
      elsif line.start_with?('-i ')
        "-i #{resolve(line.delete_prefix('-i ').strip, base, directory: true)}"
      elsif line.start_with?('+define+', '-d ')
        line
      elsif line.start_with?('-')
        raise Error, "unsupported filelist option #{line}"
      else
        resolve(line, base, directory: false)
      end
    end
    lines.join("\n") + "\n"
  end

  def resolve(path, base, directory:)
    expanded = Pathname.new(path).absolute? ? File.expand_path(path) : File.expand_path(path, base)
    valid = directory ? File.directory?(expanded) : File.file?(expanded)
    raise Error, "filelist path does not exist: #{path}" unless valid
    File.realpath(expanded)
  end
end
