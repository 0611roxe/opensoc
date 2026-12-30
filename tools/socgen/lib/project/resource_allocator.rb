# frozen_string_literal: true

require_relative '../diagnostics'

module SocgenResourceAllocator
  module_function

  def array(entries, label:, name_key: 'name')
    error("#{label} must be an array") unless entries.is_a?(Array)
    names = entries.map { |entry| entry.fetch(name_key).to_s }
    error("#{label} names must be unique") unless names.uniq.length == names.length
    ordered = order(entries, label: label) { |entry| entry.fetch(name_key).to_s }
    ordered.map.with_index do |entry, index|
      entry.merge('index' => index)
    end
  rescue KeyError
    error("#{label} entry is missing #{name_key}")
  end

  def map(entries, label:)
    error("#{label} must be a map") unless entries.is_a?(Hash)
    pairs = entries.map { |name, entry| [name.to_s, entry] }
    ordered = order(pairs, label: label, index_value: ->(pair) { pair.last['index'] }) { |pair| pair.first }
    ordered.map.with_index.to_h do |(name, entry), index|
      [name, entry.merge('index' => index)]
    end
  end

  def order(entries, label:, index_value: ->(entry) { entry['index'] })
    indexed = entries.count { |entry| !index_value.call(entry).nil? }
    return entries.sort_by { |entry| yield(entry).downcase } if indexed.zero?
    error("#{label} must specify index for every entry or none") unless indexed == entries.length
    indices = entries.map { |entry| parse_index(index_value.call(entry), label) }
    expected = (0...entries.length).to_a
    error("#{label} indices must be unique and contiguous 0..#{entries.length - 1}") unless indices.sort == expected
    entries.sort_by { |entry| parse_index(index_value.call(entry), label) }
  end

  def parse_index(value, label)
    Integer(value.to_s, 0)
  rescue ArgumentError, TypeError
    error("#{label} index must be an integer")
  end

  def error(message)
    raise SocgenDiagnostics::Error.new(message, code: 'SOCGEN-E410', context: 'resource allocation')
  end
end
