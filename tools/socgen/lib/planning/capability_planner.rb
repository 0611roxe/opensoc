# frozen_string_literal: true

require 'yaml'

# Pure, deterministic endpoint planner. The generator owns configuration I/O;
# this module only validates a versioned adapter catalog and applies its rules.
module SocgenCapabilityPlanner
  class Error < StandardError; end

  DIRECTIONS = %w[ingress target].freeze
  PROTOCOLS = %w[axi4 axi4_lite ahb_lite apb3 apb4].freeze
  RELATIONS = %w[any equal narrower wider different].freeze
  EFFECT_VALUES = %w[keep endpoint fabric].freeze
  COST_FIELDS = %w[area latency blocking cdc resource].freeze

  module_function

  def load(path)
    catalog = YAML.safe_load(File.read(path), permitted_classes: [], aliases: false)
    error('catalog must be a map') unless catalog.is_a?(Hash)
    error('unsupported catalog schema') unless catalog['schema'] == 1
    error('catalog kind must be socgen_adapter_catalog') unless catalog['kind'] == 'socgen_adapter_catalog'
    profiles = catalog['cost_profiles']
    error('catalog cost_profiles must be a non-empty map') unless profiles.is_a?(Hash) && !profiles.empty?
    profiles.each { |name, weights| validate_cost("profile #{name}", weights, positive: true) }
    default_profile = catalog['default_profile'].to_s
    error('catalog default_profile is undefined') unless profiles.key?(default_profile)
    rules = catalog['rules']
    error('catalog rules must be a non-empty array') unless rules.is_a?(Array) && !rules.empty?

    names = []
    rules.each_with_index do |rule, index|
      error("rule[#{index}] must be a map") unless rule.is_a?(Hash)
      name = rule['name'].to_s
      error("rule[#{index}].name is invalid") unless name.match?(/\A[a-z][a-z0-9_]*\z/)
      error("duplicate rule #{name}") if names.include?(name)
      names << name
      error("rule #{name} has invalid direction") unless DIRECTIONS.include?(rule['direction'])
      error("rule #{name}.order must be a non-negative integer") unless rule['order'].is_a?(Integer) && rule['order'] >= 0
      validate_match(name, rule.fetch('match', {}))
      validate_effect(name, rule.fetch('effect', {}))
      validate_cost("rule #{name}", rule['cost'])
      adapter = rule.fetch('adapter', name).to_s
      error("rule #{name}.adapter is invalid") unless adapter.match?(/\A[a-z][a-z0-9_%]*\z/)
    end
    catalog
  rescue Errno::ENOENT => e
    error("adapter catalog does not exist: #{e.message}")
  rescue Psych::Exception => e
    error("adapter catalog YAML is invalid: #{e.message}")
  end

  def plan_ingress(catalog, endpoint, fabric, profile: nil)
    goal = { protocol: 'axi4', data_width: fabric.fetch(:data_width),
             id_width: fabric.fetch(:local_id_width), clock_domain: fabric.fetch(:clock_domain) }
    plan(catalog, 'ingress', endpoint, fabric, goal, profile: profile)
  end

  def plan_target(catalog, endpoint, fabric, profile: nil)
    goal = { protocol: endpoint.fetch(:protocol), data_width: endpoint.fetch(:data_width),
             id_width: endpoint.fetch(:id_width), clock_domain: endpoint.fetch(:clock_domain) }
    plan(catalog, 'target', endpoint, fabric, goal, profile: profile)
  end

  def endpoint_capabilities(endpoint)
    protocol = endpoint.fetch(:protocol)
    defaults = case protocol
               when 'axi4'
                 { burst_types: %w[fixed incr wrap], max_burst_length: 256, max_outstanding: 4,
                   ordering: 'per_id', posted_write: false, response: 'axi_resp' }
               when 'ahb_lite'
                 { burst_types: %w[single incr wrap4 incr4 wrap8 incr8 wrap16 incr16], max_burst_length: 16,
                   max_outstanding: 1, ordering: 'in_order', posted_write: false, response: 'ahb_two_cycle_error' }
               else
                 { burst_types: ['single'], max_burst_length: 1, max_outstanding: 1,
                   ordering: 'in_order', posted_write: false, response: 'pslverr' }
               end
    transaction = endpoint.fetch(:transaction, {}).to_h { |key, value| [key.to_sym, value] }
    defaults.merge(transaction).merge(
      protocol: protocol, data_width: endpoint.fetch(:data_width), id_width: endpoint.fetch(:id_width),
      clock_domain: endpoint.fetch(:clock_domain), reset_owner: endpoint.fetch(:reset_owner, 'soc'),
      isolation: endpoint.fetch(:isolation, false)
    )
  end

  def plan(catalog, direction, endpoint, fabric, goal, profile: nil)
    original = endpoint.dup
    state = if direction == 'ingress'
              endpoint.slice(:protocol, :data_width, :id_width, :clock_domain)
            else
              { protocol: 'axi4', data_width: fabric.fetch(:data_width),
                id_width: fabric.fetch(:target_id_width), clock_domain: fabric.fetch(:clock_domain) }
            end
    applicable = catalog.fetch('rules').select do |rule|
      rule['direction'] == direction && matches?(rule.fetch('match', {}), original, fabric)
    end.sort_by { |rule| [rule['order'], rule['name']] }

    orders = applicable.map { |rule| rule['order'] }
    error("#{direction} adapter order conflict for #{endpoint.fetch(:name)}") unless orders.uniq.length == orders.length
    profile_name = (profile || catalog.fetch('default_profile')).to_s
    weights = catalog.fetch('cost_profiles')[profile_name]
    error("unknown adapter cost profile #{profile_name}") unless weights
    if direction == 'target' && %w[apb3 apb4].include?(original.fetch(:protocol)) &&
       applicable.none? { |rule| rule.fetch('response', '') == 'first_error_aggregate' }
      error("target adapter chain for #{endpoint.fetch(:name)} lacks first-error aggregation")
    end

    candidates = search_candidates(applicable, state, original, fabric, goal, direction)
    if candidates.empty?
      mismatch = terminal_mismatch(state, goal).join('; ')
      error("no legal #{direction} adapter chain for #{endpoint.fetch(:name)}: #{mismatch}")
    end
    candidates.each { |candidate| candidate[:weighted_cost] = weighted_cost(candidate[:cost], weights) }
    minimum = candidates.map { |candidate| candidate[:weighted_cost] }.min
    winners = candidates.select { |candidate| candidate[:weighted_cost] == minimum }
    unique_chains = winners.map { |candidate| candidate[:rules].map { |rule| rule['name'] } }.uniq
    if unique_chains.length > 1
      error("ambiguous minimum-cost #{direction} adapter chain for #{endpoint.fetch(:name)}: #{unique_chains.map { |chain| chain.join('->') }.join(' | ')}")
    end
    selected = winners.min_by { |candidate| candidate[:rules].map { |rule| [rule['order'], rule['name']] } }
    chain = selected[:rules].map do |rule|
      expand_adapter(rule.fetch('adapter', rule.fetch('name')), original, fabric)
    end
    chain = ['direct'] if chain.empty?
    selected_names = selected[:rules].map { |rule| rule['name'] }
    decisions = catalog.fetch('rules').select { |rule| rule['direction'] == direction }.sort_by { |rule| [rule['order'], rule['name']] }.map do |rule|
      applicable_rule = applicable.include?(rule)
      {
        rule: rule['name'], adapter: expand_adapter(rule.fetch('adapter', rule.fetch('name')), original, fabric),
        selected: selected_names.include?(rule['name']),
        reason: if !applicable_rule
                  'endpoint_match_rejected'
                elsif selected_names.include?(rule['name'])
                  'minimum_cost_legal_path'
                else
                  'higher_cost_or_redundant_path'
                end
      }
    end

    { chain: chain, endpoint_capabilities: endpoint_capabilities(original), final_state: selected[:state],
      cost: selected[:cost].merge(profile: profile_name, total: minimum), decisions: decisions,
      constraints: required_constraints(direction, original, fabric) }
  end

  def search_candidates(rules, initial_state, endpoint, fabric, goal, direction)
    candidates = []
    visit = lambda do |index, state, selected|
      if index == rules.length
        if terminal_mismatch(state, goal).empty? && legal_chain?(selected, direction, endpoint, fabric)
          cost = COST_FIELDS.to_h { |field| [field.to_sym, selected.sum { |rule| rule.fetch('cost').fetch(field) }] }
          candidates << { rules: selected, state: state, cost: cost }
        end
        next
      end
      rule = rules[index]
      visit.call(index + 1, state, selected)
      next_state = state.dup
      apply_effect(next_state, rule.fetch('effect', {}), endpoint, fabric)
      visit.call(index + 1, next_state, selected + [rule])
    end
    visit.call(0, initial_state, [])
    candidates
  end

  def terminal_mismatch(state, goal)
    goal.filter_map do |field, expected|
      "#{field}=#{state[field].inspect}, expected #{expected.inspect}" unless state[field] == expected
    end
  end

  def legal_chain?(rules, direction, endpoint, fabric)
    adapters = rules.map { |rule| expand_adapter(rule.fetch('adapter', rule.fetch('name')), endpoint, fabric) }
    constraints = required_constraints(direction, endpoint, fabric)
    return false unless constraints.fetch(:required_adapters).all? { |adapter| adapters.include?(adapter) }
    return false if constraints.fetch(:first_error_aggregate) &&
                    rules.none? { |rule| rule.fetch('response', '') == 'first_error_aggregate' }
    true
  end

  def required_constraints(direction, endpoint, fabric)
    required = []
    first_error = false
    cdc_required = endpoint.fetch(:clock_domain) != fabric.fetch(:clock_domain) ||
                   endpoint.fetch(:force_cdc, false)
    if cdc_required
      required << 'axi_ingress_cdc' if direction == 'ingress'
      required << 'axi_target_cdc' if direction == 'target' &&
                                                 %w[axi4 ahb_lite].include?(endpoint.fetch(:protocol))
    end
    if direction == 'target'
      case endpoint.fetch(:protocol)
      when 'apb3', 'apb4'
        required << 'axi_burst_splitter'
        first_error = true
      when 'ahb_lite'
        required << 'axi_burst_limiter'
        first_error = true
      when 'axi4'
        if endpoint.fetch(:data_width) < fabric.fetch(:data_width)
          required << 'axi_burst_limiter'
          first_error = true
        end
      end
    end
    { required_adapters: required, first_error_aggregate: first_error, cdc_required: cdc_required }
  end

  def weighted_cost(cost, weights)
    COST_FIELDS.sum { |field| cost.fetch(field.to_sym) * weights.fetch(field) }
  end

  def validate_cost(label, cost, positive: false)
    error("#{label}.cost must define #{COST_FIELDS.join(',')}") unless cost.is_a?(Hash) && cost.keys.sort == COST_FIELDS.sort
    cost.each do |field, value|
      error("#{label}.cost.#{field} must be a non-negative integer") unless value.is_a?(Integer) && value >= 0
    end
    error("#{label}.cost must contain a positive weight") if positive && cost.values.all?(&:zero?)
  end

  def validate_match(name, match)
    error("rule #{name}.match must be a map") unless match.is_a?(Hash)
    Array(match['protocols']).each do |protocol|
      error("rule #{name} has unsupported match protocol #{protocol}") unless PROTOCOLS.include?(protocol)
    end
    %w[width_relation id_relation].each do |field|
      next unless match.key?(field)
      error("rule #{name}.#{field} is invalid") unless RELATIONS.include?(match[field])
    end
    return unless match.key?('cdc_required')
    error("rule #{name}.cdc_required must be boolean") unless [true, false].include?(match['cdc_required'])
  end

  def validate_effect(name, effect)
    error("rule #{name}.effect must be a map") unless effect.is_a?(Hash)
    effect.each do |field, value|
      error("rule #{name} has unsupported effect field #{field}") unless %w[protocol data_width id_width clock_domain].include?(field)
      next if value.is_a?(Integer) || EFFECT_VALUES.include?(value)
      next if field == 'protocol' && PROTOCOLS.include?(value)
      error("rule #{name}.effect.#{field} is invalid")
    end
  end

  def matches?(match, endpoint, fabric)
    return false if match['protocols'] && !match['protocols'].include?(endpoint.fetch(:protocol))
    return false if match['endpoint_widths'] && !match['endpoint_widths'].include?(endpoint.fetch(:data_width))
    return false if match['fabric_widths'] && !match['fabric_widths'].include?(fabric.fetch(:data_width))
    return false if match['width_relation'] && !relation?(match['width_relation'], endpoint.fetch(:data_width), fabric.fetch(:data_width))
    return false if match['id_relation'] && !relation?(match['id_relation'], endpoint.fetch(:id_width),
                                                         endpoint.fetch(:direction) == 'ingress' ? fabric.fetch(:local_id_width) : fabric.fetch(:target_id_width))
    required_cdc = endpoint.fetch(:clock_domain) != fabric.fetch(:clock_domain) || endpoint.fetch(:force_cdc, false)
    return false if match.key?('cdc_required') && match['cdc_required'] != required_cdc
    true
  end

  def relation?(relation, left, right)
    return true if relation == 'any'
    return left == right if relation == 'equal'
    return left < right if relation == 'narrower'
    return left > right if relation == 'wider'
    left != right
  end

  def apply_effect(state, effect, endpoint, fabric)
    effect.each do |field, value|
      key = field.to_sym
      state[key] = case value
                   when 'keep' then state.fetch(key)
                   when 'endpoint' then endpoint.fetch(key)
                   when 'fabric'
                     case key
                     when :data_width then fabric.fetch(:data_width)
                     when :id_width
                       endpoint.fetch(:direction) == 'ingress' ? fabric.fetch(:local_id_width) : fabric.fetch(:target_id_width)
                     when :clock_domain then fabric.fetch(:clock_domain)
                     when :protocol then 'axi4'
                     end
                   else value
                   end
    end
  end

  def expand_adapter(template, endpoint, fabric)
    template.to_s
            .gsub('%endpoint_id%', endpoint.fetch(:id_width).to_s)
            .gsub('%fabric_id%', (endpoint.fetch(:direction) == 'ingress' ? fabric.fetch(:local_id_width) : fabric.fetch(:target_id_width)).to_s)
  end

  def error(message)
    raise Error, message
  end
end
