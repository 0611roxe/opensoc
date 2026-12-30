# frozen_string_literal: true

require_relative '../diagnostics'

# Deterministic, first-fit address allocation for constrained SocGen projects.
# Pools and ranges use half-open intervals: [base, end).
module SocgenAddressAllocator
  LOCK_VERSION = 1
  STRATEGY = 'first_fit'
  MODES = %w[fixed auto preferred locked_auto].freeze

  module_function

  def allocate(pools:, address_width:, windows: nil, requests: nil, lock: nil, previous_lock: nil, reserved: [])
    error('specify windows or requests, not both') unless windows.nil? || requests.nil?
    error('address windows or requests are required') if windows.nil? && requests.nil?
    error('specify lock or previous_lock, not both') unless lock.nil? || previous_lock.nil?
    windows ||= requests
    lock ||= previous_lock || {}
    width = integer(address_width, 'address_width')
    error('address_width must be in 1..64') unless width.between?(1, 64)
    limit = 1 << width
    normalized_pools = normalize_pools(pools, limit)
    normalized_windows = normalize_windows(windows, normalized_pools, limit)
    ensure_unique_names(normalized_windows, 'window')

    occupied = normalize_reserved(reserved, limit)
    validate_no_overlap!(occupied)
    placed = {}

    normalized_windows.select { |entry| entry['address_mode'] == 'fixed' }
                      .sort_by { |entry| entry['name'].downcase }
                      .each do |entry|
      place_required!(entry, entry.fetch('requested_base'), occupied, placed, 'fixed')
    end

    lock_entries = normalize_lock(lock)
    active_names = normalized_windows.map { |entry| entry['name'] }
    locked_names = normalized_windows.select { |entry| entry['address_mode'] == 'locked_auto' }
                                     .map { |entry| entry['name'] }
    retained_lock = lock_entries.select do |name, _entry|
      !active_names.include?(name) || locked_names.include?(name)
    end

    retained_lock.sort_by { |name, _entry| name.downcase }.each do |name, raw_lock|
      active = normalized_windows.find { |entry| entry['name'] == name }
      entry = active || stale_lock_window(name, raw_lock, normalized_pools, limit)
      validate_lock_contract!(entry, raw_lock)
      base = integer(lock_base(raw_lock, name), "address lock #{name}.base")
      validate_base!(entry, base, normalized_pools.fetch(entry['pool']), limit, 'locked address')
      place_required!(entry, base, occupied, placed, active ? 'lock' : 'stale_lock')
    rescue KeyError => exception
      error("address lock #{name} is missing #{exception.key}")
    end

    normalized_windows.select { |entry| entry['address_mode'] == 'preferred' }
                      .sort_by { |entry| stable_key(entry) }
                      .each do |entry|
      base = entry.fetch('requested_base')
      next if overlaps?(base, base + entry['size'], occupied)

      place!(entry, base, occupied, placed, 'preferred')
    end

    normalized_windows.reject { |entry| placed.key?(entry['name']) }
                      .sort_by { |entry| stable_key(entry) }
                      .each do |entry|
      base = first_fit(entry, normalized_pools.fetch(entry['pool']), occupied)
      error("address pool #{entry['pool']} is exhausted while allocating #{entry['name']}",
            hint: "increase pool #{entry['pool']} or set #{entry['name']}.address to a legal fixed address") unless base
      status = entry['address_mode'] == 'preferred' ? 'preferred_fallback' : 'auto'
      status = 'locked_auto' if entry['address_mode'] == 'locked_auto'
      place!(entry, base, occupied, placed, status)
    end

    ordered = normalized_windows.sort_by { |entry| stable_key(entry) }.map { |entry| placed.fetch(entry['name']) }
    validate_no_overlap!(ordered.map { |entry| range_record(entry['name'], entry['base'], entry['size']) })
    candidate_lock = retained_lock.each_with_object({}) do |(name, raw), result|
      result[name] = canonical_lock_entry(raw)
    end
    ordered.select { |entry| entry['address_mode'] == 'locked_auto' }.each do |entry|
      candidate_lock[entry['name']] = lock_entry(entry)
    end

    {
      'windows' => ordered,
      'allocations' => ordered.to_h { |entry| [entry['name'], entry] },
      'lock' => {
        'version' => LOCK_VERSION,
        'strategy' => STRATEGY,
        'addresses' => candidate_lock.sort.to_h
      },
      'changes' => ordered.filter_map do |entry|
        next unless entry['address_mode'] == 'preferred' && entry['base'] != entry['requested_base']
        {
          'name' => entry['name'], 'kind' => 'preferred_relocated',
          'requested_base' => entry['requested_base'], 'allocated_base' => entry['base']
        }
      end
    }
  rescue KeyError => exception
    error("address allocation input is missing #{exception.key}")
  end

  def normalize_pools(pools, limit)
    error('address_pools must be a non-empty map') unless pools.is_a?(Hash) && !pools.empty?
    result = pools.each_with_object({}) do |(raw_name, raw), normalized|
      name = raw_name.to_s
      error('address pool name must not be empty') if name.empty?
      error("address pool #{name} must be a map") unless raw.is_a?(Hash)
      start_address = integer(fetch_key(raw, 'start'), "address pool #{name}.start")
      end_address = integer(fetch_key(raw, 'end'), "address pool #{name}.end")
      alignment = integer(raw.fetch('alignment', raw.fetch(:alignment, 1)), "address pool #{name}.alignment")
      error("address pool #{name} alignment must be a positive power of two") unless power_of_two?(alignment)
      error("address pool #{name} must have start < end") unless start_address >= 0 && end_address > start_address
      error("address pool #{name} exceeds the fabric address width") if end_address > limit
      error("address pool #{name} start is not aligned to #{hex(alignment)}") unless aligned?(start_address, alignment)
      normalized[name] = { 'name' => name, 'start' => start_address, 'end' => end_address,
                           'alignment' => alignment }
    rescue KeyError => exception
      error("address pool #{name} is missing #{exception.key}")
    end
    result
  end

  def normalize_windows(windows, pools, limit)
    error('address windows must be an array') unless windows.is_a?(Array)
    windows.map do |raw|
      error('address window entry must be a map') unless raw.is_a?(Hash)
      name = fetch_key(raw, 'name').to_s
      pool_name = fetch_key(raw, 'pool').to_s
      error('address window name must not be empty') if name.empty?
      error("address window #{name} references unknown pool #{pool_name}") unless pools.key?(pool_name)
      size = size_integer(fetch_key(raw, 'size'), "address window #{name}.size")
      error("address window #{name} size must be positive") unless size.positive?
      min_size = size_integer(raw.fetch('min_size', raw.fetch(:min_size, 1)), "address window #{name}.min_size")
      error("address window #{name} size #{hex(size)} is below minimum #{hex(min_size)}") if size < min_size
      implemented = size_integer(raw.fetch('implemented_size', raw.fetch(:implemented_size, size)),
                                 "address window #{name}.implemented_size")
      error("address window #{name} implemented size exceeds decode window") if implemented > size
      pool = pools.fetch(pool_name)
      ip_alignment = size_integer(raw.fetch('alignment', raw.fetch(:alignment, 1)),
                                  "address window #{name}.alignment")
      size_alignment = size_integer(raw.fetch('size_alignment', raw.fetch(:size_alignment, 1)),
                                    "address window #{name}.size_alignment")
      [ip_alignment, size_alignment].each do |alignment|
        error("address window #{name} alignment must be a positive power of two") unless power_of_two?(alignment)
      end
      alignment = [pool['alignment'], ip_alignment, size_alignment].max
      mode, requested = parse_address(raw, name)
      entry = stringify_keys(raw).merge(
        'name' => name, 'pool' => pool_name, 'size' => size, 'alignment' => alignment,
        'implemented_size' => implemented, 'address_mode' => mode
      )
      if requested
        validate_base!(entry, requested, pool, limit, "#{mode} address")
        entry['requested_base'] = requested
      end
      entry
    rescue KeyError => exception
      error("address window is missing #{exception.key}")
    end
  end

  def parse_address(raw, name)
    value = raw.key?('address') ? raw['address'] : raw[:address]
    value = raw['address_mode'] || raw[:address_mode] || 'auto' if value.nil?
    base = raw['base'] || raw[:base] || raw['start'] || raw[:start]
    value = raw['mode'] || raw[:mode] || value if !raw.key?('address') && !raw.key?(:address) &&
                                                   !raw.key?('address_mode') && !raw.key?(:address_mode)
    mode = nil
    requested = nil
    case value
    when Integer
      mode = 'fixed'
      requested = value
    when Hash
      mode = (value['mode'] || value[:mode]).to_s
      requested = value['base'] || value[:base] || value['value'] || value[:value]
    else
      text = value.to_s
      mode, encoded = text.split(':', 2)
      requested = encoded unless encoded.nil?
    end
    requested = base if requested.nil? && %w[fixed preferred].include?(mode)
    error("address window #{name} has unsupported address mode #{mode.inspect}") unless MODES.include?(mode)
    error("address window #{name} #{mode} mode requires a base address") if %w[fixed preferred].include?(mode) && requested.nil?
    error("address window #{name} #{mode} mode must not specify a base address") if %w[auto locked_auto].include?(mode) && !requested.nil?
    [mode, requested.nil? ? nil : integer(requested, "address window #{name}.address")]
  end

  def normalize_reserved(reserved, limit)
    error('reserved address windows must be an array') unless reserved.is_a?(Array)
    reserved.map.with_index do |entry, index|
      error('reserved address entry must be a map') unless entry.is_a?(Hash)
      name = (entry['name'] || entry[:name] || "reserved_#{index}").to_s
      base = integer(fetch_key(entry, 'base'), "reserved window #{name}.base")
      size = size_integer(fetch_key(entry, 'size'), "reserved window #{name}.size")
      error("reserved window #{name} size must be positive") unless size.positive?
      error("reserved window #{name} exceeds the fabric address width") if base.negative? || base + size > limit
      range_record(name, base, size)
    rescue KeyError => exception
      error("reserved address window is missing #{exception.key}")
    end
  end

  def normalize_lock(lock)
    error('address lock must be a map') unless lock.is_a?(Hash)
    entries = lock['addresses'] || lock[:addresses]
    entries = lock if entries.nil? && !lock.key?('version') && !lock.key?(:version)
    entries ||= {}
    error('address lock addresses must be a map') unless entries.is_a?(Hash)
    entries.each_with_object({}) do |(name, entry), result|
      error("address lock #{name} must be a map") unless entry.is_a?(Hash)
      result[name.to_s] = stringify_keys(entry)
    end
  end

  def stale_lock_window(name, raw, pools, limit)
    pool_name = raw.fetch('pool').to_s
    error("address lock #{name} references unknown pool #{pool_name}") unless pools.key?(pool_name)
    size = size_integer(raw.fetch('size'), "address lock #{name}.size")
    alignment = size_integer(raw.fetch('alignment', pools.fetch(pool_name)['alignment']),
                             "address lock #{name}.alignment")
    error("address lock #{name} alignment must be a positive power of two") unless power_of_two?(alignment)
    entry = { 'name' => name, 'pool' => pool_name, 'size' => size, 'alignment' => alignment,
              'implemented_size' => size, 'address_mode' => 'locked_auto' }
    validate_base!(entry, integer(lock_base(raw, name), "address lock #{name}.base"), pools.fetch(pool_name), limit,
                   'locked address')
    entry
  end

  def validate_lock_contract!(entry, raw)
    %w[pool size].each do |field|
      error("address lock #{entry['name']} is missing #{field}") unless raw.key?(field)
    end
    error("address lock #{entry['name']} is missing base/start") unless raw.key?('base') || raw.key?('start')
    locked_pool = raw['pool'].to_s
    locked_size = size_integer(raw['size'], "address lock #{entry['name']}.size")
    error("address lock #{entry['name']} pool changed from #{locked_pool} to #{entry['pool']}") unless locked_pool == entry['pool']
    error("address lock #{entry['name']} size changed from #{hex(locked_size)} to #{hex(entry['size'])}") unless locked_size == entry['size']
    if raw.key?('alignment')
      locked_alignment = size_integer(raw['alignment'], "address lock #{entry['name']}.alignment")
      unless locked_alignment == entry['alignment']
        error("address lock #{entry['name']} alignment changed from #{hex(locked_alignment)} to #{hex(entry['alignment'])}")
      end
    end
  end

  def place_required!(entry, base, occupied, placed, status)
    conflict = overlap_for(base, base + entry['size'], occupied)
    if conflict
      error("address overlap: #{entry['name']} #{format_range(base, base + entry['size'])} conflicts with " \
            "#{conflict['name']} #{format_range(conflict['base'], conflict['end'])}",
            hint: "set #{entry['name']}.address to auto or choose another #{entry['pool']} address")
    end
    place!(entry, base, occupied, placed, status)
  end

  def place!(entry, base, occupied, placed, status)
    result = entry.merge('base' => base, 'start' => base, 'end' => base + entry['size'], 'allocation' => status)
    placed[entry['name']] = result
    occupied << range_record(entry['name'], base, entry['size'])
    result
  end

  def first_fit(entry, pool, occupied)
    candidate = align_up(pool['start'], entry['alignment'])
    while candidate + entry['size'] <= pool['end']
      conflict = overlap_for(candidate, candidate + entry['size'], occupied)
      return candidate unless conflict
      candidate = align_up(conflict['end'], entry['alignment'])
    end
    nil
  end

  def validate_base!(entry, base, pool, limit, label)
    error("address window #{entry['name']} #{label} is negative") if base.negative?
    error("address window #{entry['name']} #{label} #{hex(base)} is not aligned to #{hex(entry['alignment'])}") unless aligned?(base, entry['alignment'])
    range_end = base + entry['size']
    error("address window #{entry['name']} #{label} exceeds fabric address width") if range_end > limit
    unless base >= pool['start'] && range_end <= pool['end']
      error("address window #{entry['name']} #{format_range(base, range_end)} is outside pool #{pool['name']} " \
            "#{format_range(pool['start'], pool['end'])}")
    end
  end

  def validate_no_overlap!(ranges)
    ranges.sort_by { |entry| [entry['base'], entry['end'], entry['name']] }.each_cons(2) do |left, right|
      next if left['end'] <= right['base']
      error("address overlap: #{left['name']} #{format_range(left['base'], left['end'])} conflicts with " \
            "#{right['name']} #{format_range(right['base'], right['end'])}")
    end
  end

  def overlap_for(base, range_end, occupied)
    occupied.select { |entry| base < entry['end'] && entry['base'] < range_end }
            .min_by { |entry| [entry['base'], entry['end'], entry['name']] }
  end

  def overlaps?(base, range_end, occupied)
    !overlap_for(base, range_end, occupied).nil?
  end

  def stable_key(entry)
    [entry['pool'].downcase, entry.fetch('island', '').to_s.downcase,
     entry.fetch('type', '').to_s.downcase, entry['name'].downcase]
  end

  def lock_entry(entry)
    { 'base' => entry['base'], 'start' => entry['base'], 'size' => entry['size'], 'pool' => entry['pool'],
      'alignment' => entry['alignment'], 'mode' => 'locked_auto' }
  end

  def canonical_lock_entry(raw)
    result = stringify_keys(raw)
    %w[base start size alignment].each do |field|
      result[field] = size_integer(result[field], "address lock.#{field}") if result.key?(field)
    end
    result['base'] ||= result['start']
    result['start'] ||= result['base']
    result
  end

  def lock_base(raw, name)
    return raw['base'] if raw.key?('base')
    return raw['start'] if raw.key?('start')
    raise KeyError.new("address lock #{name} is missing base/start", key: 'base/start')
  end

  def range_record(name, base, size)
    { 'name' => name.to_s, 'base' => base, 'end' => base + size, 'size' => size }
  end

  def ensure_unique_names(entries, label)
    names = entries.map { |entry| entry['name'] }
    duplicate = names.group_by(&:itself).find { |_name, values| values.length > 1 }
    error("#{label} names must be unique: #{duplicate.first}") if duplicate
  end

  def integer(value, label)
    return value if value.is_a?(Integer)
    Integer(value.to_s.delete('_'), 0)
  rescue ArgumentError, TypeError
    error("#{label} must be an integer")
  end

  def size_integer(value, label)
    return value if value.is_a?(Integer)
    match = /\A(0[xX][0-9a-fA-F_]+|[0-9][0-9_]*)(KiB|MiB|GiB)?\z/.match(value.to_s)
    error("#{label} must be an integer or KiB/MiB/GiB size") unless match
    scale = { nil => 1, 'KiB' => 1 << 10, 'MiB' => 1 << 20, 'GiB' => 1 << 30 }.fetch(match[2])
    integer(match[1], label) * scale
  end

  def fetch_key(hash, key)
    return hash[key] if hash.key?(key)
    return hash[key.to_sym] if hash.key?(key.to_sym)
    raise KeyError.new("key not found: #{key}", key: key)
  end

  def stringify_keys(hash)
    hash.each_with_object({}) { |(key, value), result| result[key.to_s] = value }
  end

  def power_of_two?(value)
    value.positive? && (value & (value - 1)).zero?
  end

  def aligned?(value, alignment)
    (value & (alignment - 1)).zero?
  end

  def align_up(value, alignment)
    (value + alignment - 1) & ~(alignment - 1)
  end

  def format_range(base, range_end)
    "[#{hex(base)}, #{hex(range_end)})"
  end

  def hex(value)
    format('0x%x', value)
  end

  def error(message, hint: nil)
    raise SocgenDiagnostics::Error.new(message, code: 'SOCGEN-E420', context: 'address allocation', hint: hint)
  end
end

AddressAllocator = SocgenAddressAllocator unless defined?(AddressAllocator)
