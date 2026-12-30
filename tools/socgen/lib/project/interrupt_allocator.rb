# frozen_string_literal: true

require_relative '../diagnostics'

# Deterministic PLIC source allocation. Source 0 is permanently reserved.
module SocgenInterruptAllocator
  LOCK_VERSION = 1
  STRATEGY = 'lowest_free'
  MODES = %w[fixed auto locked_auto].freeze

  module_function

  def allocate(interrupts: nil, requests: nil, max_source: nil, source_count: nil,
               lock: nil, previous_lock: nil)
    error('specify interrupts or requests, not both') unless interrupts.nil? || requests.nil?
    error('interrupts or requests are required') if interrupts.nil? && requests.nil?
    error('specify lock or previous_lock, not both') unless lock.nil? || previous_lock.nil?
    interrupts ||= requests
    lock ||= previous_lock || {}
    maximum = source_limit(max_source, source_count)
    entries = normalize_interrupts(interrupts)
    ensure_unique_keys(entries)
    lock_entries = normalize_lock(lock)
    active_keys = entries.map { |entry| entry['allocation_key'] }
    fixed_keys = entries.select { |entry| entry['irq_mode'] == 'fixed' }.map { |entry| entry['allocation_key'] }
    retained_lock = lock_entries.reject { |key, _entry| active_keys.include?(key) && fixed_keys.include?(key) }

    occupied = { 0 => 'PLIC source 0 (reserved)' }
    placed = {}
    entries.select { |entry| entry['irq_mode'] == 'fixed' }
           .sort_by { |entry| stable_key(entry) }
           .each do |entry|
      place_required!(entry, entry.fetch('requested_source'), maximum, occupied, placed, 'fixed')
    end

    retained_lock.sort_by { |key, _entry| key.downcase }.each do |key, raw_lock|
      active = entries.find { |entry| entry['allocation_key'] == key }
      entry = active || stale_lock_interrupt(key, raw_lock)
      source = integer(raw_lock.fetch('source'), "IRQ lock #{key}.source")
      place_required!(entry, source, maximum, occupied, placed, active ? 'lock' : 'stale_lock')
    rescue KeyError => exception
      error("IRQ lock #{key} is missing #{exception.key}")
    end

    entries.reject { |entry| placed.key?(entry['allocation_key']) }
           .sort_by { |entry| stable_key(entry) }
           .each do |entry|
      source = (1..maximum).find { |candidate| !occupied.key?(candidate) }
      error("PLIC sources are exhausted while allocating #{entry['allocation_key']}",
            hint: 'increase the PLIC source limit or remove an interrupt source') unless source
      place!(entry, source, occupied, placed, entry['irq_mode'])
    end

    ordered = entries.sort_by { |entry| stable_key(entry) }.map { |entry| placed.fetch(entry['allocation_key']) }
    candidate_lock = retained_lock.each_with_object({}) do |(key, raw), result|
      result[key] = canonical_lock_entry(raw)
    end
    ordered.reject { |entry| entry['irq_mode'] == 'fixed' }.each do |entry|
      candidate_lock[entry['allocation_key']] = lock_entry(entry)
    end
    {
      'interrupts' => ordered,
      'allocations' => ordered.to_h { |entry| [entry['allocation_key'], entry] },
      'lock' => {
        'version' => LOCK_VERSION,
        'strategy' => STRATEGY,
        'interrupts' => candidate_lock.sort.to_h
      }
    }
  rescue KeyError => exception
    error("IRQ allocation input is missing #{exception.key}")
  end

  def source_limit(max_source, source_count)
    if !max_source.nil? && !source_count.nil?
      error('specify max_source or source_count, not both')
    elsif !max_source.nil?
      maximum = integer(max_source, 'max_source')
    elsif !source_count.nil?
      count = integer(source_count, 'source_count')
      error('source_count must include reserved source 0 and at least one usable source') unless count >= 2
      maximum = count - 1
    else
      error('max_source or source_count is required')
    end
    error('max_source must be positive') unless maximum.positive?
    maximum
  end

  def normalize_interrupts(interrupts)
    error('interrupts must be an array') unless interrupts.is_a?(Array)
    interrupts.map do |raw|
      error('interrupt entry must be a map') unless raw.is_a?(Hash)
      entry = stringify_keys(raw)
      name = entry.fetch('name').to_s
      error('interrupt name must not be empty') if name.empty?
      irq_index = integer(entry.fetch('irq_index', 0), "interrupt #{name}.irq_index")
      error("interrupt #{name}.irq_index must be non-negative") if irq_index.negative?
      allocation_key = entry.fetch('allocation_key', irq_index.zero? ? name : "#{name}:#{irq_index}").to_s
      error("interrupt #{name} allocation_key must not be empty") if allocation_key.empty?
      mode, requested = parse_irq(entry, allocation_key)
      entry.merge('name' => name, 'irq_index' => irq_index, 'allocation_key' => allocation_key,
                  'irq_mode' => mode, 'requested_source' => requested)
    rescue KeyError => exception
      error("interrupt entry is missing #{exception.key}")
    end
  end

  def parse_irq(entry, key)
    value = entry.key?('irq') ? entry['irq'] : nil
    value = entry['source'] if value.nil? && entry.key?('source')
    value = 'auto' if value.nil?
    requested = nil
    case value
    when Integer
      mode = 'fixed'
      requested = value
    when Hash
      normalized = stringify_keys(value)
      mode = normalized.fetch('mode').to_s
      requested = normalized['source'] || normalized['value']
    else
      mode, encoded = value.to_s.split(':', 2)
      requested = encoded unless encoded.nil?
    end
    requested = entry['source'] if requested.nil? && mode == 'fixed'
    error("interrupt #{key} has unsupported IRQ mode #{mode.inspect}") unless MODES.include?(mode)
    error("interrupt #{key} fixed mode requires a source") if mode == 'fixed' && requested.nil?
    error("interrupt #{key} #{mode} mode must not specify a source") if mode != 'fixed' && !requested.nil?
    [mode, requested.nil? ? nil : integer(requested, "interrupt #{key}.source")]
  end

  def normalize_lock(lock)
    error('IRQ lock must be a map') unless lock.is_a?(Hash)
    entries = lock['interrupts'] || lock[:interrupts]
    entries = lock if entries.nil? && !lock.key?('version') && !lock.key?(:version)
    entries ||= {}
    error('IRQ lock interrupts must be a map') unless entries.is_a?(Hash)
    entries.each_with_object({}) do |(key, entry), result|
      error("IRQ lock #{key} must be a map") unless entry.is_a?(Hash)
      result[key.to_s] = stringify_keys(entry)
    end
  end

  def stale_lock_interrupt(key, raw)
    name = raw.fetch('name', key).to_s
    irq_index = integer(raw.fetch('irq_index', 0), "IRQ lock #{key}.irq_index")
    { 'name' => name, 'type' => raw.fetch('type', ''), 'irq_index' => irq_index,
      'allocation_key' => key, 'irq_mode' => 'auto' }
  end

  def place_required!(entry, source, maximum, occupied, placed, status)
    error("interrupt #{entry['allocation_key']} cannot use reserved PLIC source 0") if source.zero?
    error("interrupt #{entry['allocation_key']} source #{source} is outside 1..#{maximum}") unless source.between?(1, maximum)
    owner = occupied[source]
    if owner
      error("PLIC source #{source} conflict: #{entry['allocation_key']} conflicts with #{owner}",
            hint: "set #{entry['allocation_key']}.irq to auto or select another source")
    end
    place!(entry, source, occupied, placed, status)
  end

  def place!(entry, source, occupied, placed, status)
    result = entry.merge('source' => source, 'allocation' => status)
    occupied[source] = entry['allocation_key']
    placed[entry['allocation_key']] = result
  end

  def stable_key(entry)
    [entry.fetch('type', '').to_s.downcase, entry['name'].downcase, entry['irq_index'],
     entry['allocation_key'].downcase]
  end

  def ensure_unique_keys(entries)
    keys = entries.map { |entry| entry['allocation_key'] }
    duplicate = keys.group_by(&:itself).find { |_key, values| values.length > 1 }
    error("interrupt allocation keys must be unique: #{duplicate.first}") if duplicate
  end

  def lock_entry(entry)
    { 'source' => entry['source'], 'name' => entry['name'], 'irq_index' => entry['irq_index'],
      'type' => entry.fetch('type', ''), 'mode' => entry['irq_mode'] }
  end

  def canonical_lock_entry(raw)
    result = stringify_keys(raw)
    result['source'] = integer(result['source'], 'IRQ lock.source') if result.key?('source')
    result['irq_index'] = integer(result['irq_index'], 'IRQ lock.irq_index') if result.key?('irq_index')
    result
  end

  def integer(value, label)
    return value if value.is_a?(Integer)
    Integer(value.to_s.delete('_'), 0)
  rescue ArgumentError, TypeError
    error("#{label} must be an integer")
  end

  def stringify_keys(hash)
    hash.each_with_object({}) { |(key, value), result| result[key.to_s] = value }
  end

  def error(message, hint: nil)
    raise SocgenDiagnostics::Error.new(message, code: 'SOCGEN-E421', context: 'interrupt allocation', hint: hint)
  end
end

InterruptAllocator = SocgenInterruptAllocator unless defined?(InterruptAllocator)
