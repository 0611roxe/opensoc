# frozen_string_literal: true

require_relative 'fragment'
require_relative '../../diagnostics'
require_relative '../../contracts/sv_constant'

# Manifest-driven adapter for self-developed CPU wrappers with the flat
# AXI master ABI.  A new core only needs a catalog entry and a provider
# manifest; the Ruby registry does not need another core-specific adapter.
module SocgenMasterProviders
  class AxiMaster
    AXI_FIELDS = %w[
      awid awaddr awlen awsize awburst awlock awcache awprot awvalid awready
      wdata wstrb wlast wvalid wready bid bresp bvalid bready
      arid araddr arlen arsize arburst arlock arcache arprot arvalid arready
      rid rdata rresp rlast rvalid rready
    ].freeze

    ADAPTER_OUTPUTS = %w[
      awready wready bid bresp bvalid arready rid rdata rresp rlast rvalid
    ].freeze

    WIDTH_KIND = {
      'awid' => :id, 'arid' => :id, 'bid' => :id, 'rid' => :id,
      'awaddr' => :address, 'araddr' => :address,
      'wdata' => :data, 'rdata' => :data,
      'wstrb' => :strobe, 'awlen' => :len, 'arlen' => :len,
      'awsize' => :size, 'arsize' => :size,
      'awburst' => :burst, 'arburst' => :burst,
      'awlock' => :bit, 'arlock' => :bit,
      'awcache' => :cache, 'arcache' => :cache,
      'awprot' => :prot, 'arprot' => :prot,
      'bresp' => :resp, 'rresp' => :resp,
      'awvalid' => :bit, 'awready' => :bit, 'wlast' => :bit,
      'wvalid' => :bit, 'wready' => :bit, 'bvalid' => :bit, 'bready' => :bit,
      'arvalid' => :bit, 'arready' => :bit, 'rlast' => :bit,
      'rvalid' => :bit, 'rready' => :bit
    }.freeze

    REQUIRED_PORT_ROLES = %w[clock reset].freeze
    OPTIONAL_PORT_ROLES = %w[boot_addr hart_id external_irq software_irq timer_irq debug_req].freeze

    def validate(instance, context)
      endpoint = context.fetch(:endpoint)
      implementation = context.fetch(:implementation)
      integration = implementation && implementation['integration']
      valid = endpoint['protocol'] == 'axi4' && [32, 64].include?(endpoint['data_width']) &&
              context.fetch(:address_width) == 32 && endpoint['id_width'].positive? &&
              implementation && implementation['protocol'] == endpoint['protocol'] &&
              implementation['data_width'] == endpoint['data_width'] &&
              implementation['address_width'] == context.fetch(:address_width) &&
              implementation['id_width'] == endpoint['id_width'] && integration.is_a?(Hash) &&
              integration['kind'] == 'flat_axi_master' &&
              integration['adapter_module'].is_a?(String)
      fail_adapter('manifest AXI master endpoint/provider contract mismatch or missing AXI4 integration contract') unless valid
      fail_adapter('manifest AXI master reset polarity must be active_low or active_high') unless
        %w[active_low active_high].include?(implementation['reset_polarity'])
      validate_integration!(integration, endpoint)
      fail_adapter('manifest AXI master requires one hart') unless instance.dig('parameters', 'hart_count') == 1
    end

    def emit(instance, context)
      endpoint = context.fetch(:endpoint)
      implementation = context.fetch(:implementation)
      integration = implementation.fetch('integration')
      ports = integration.fetch('ports')
      axi_ports = integration.fetch('axi_ports')
      core_domain = endpoint.fetch('clock_domain', 'fabric')
      core_clk = context.fetch(:clock_signal).call(core_domain)
      core_reset = context.fetch(:reset_signal).call(core_domain)
      core_reset = "~#{core_reset}" if implementation.fetch('reset_polarity') == 'active_high'
      interrupt_signal = context.fetch(:interrupt_signal, ->(role) { "socgen_cpu_#{role}_irq" })
      Fragment.new(
        top_suffix: 'axi_cpu_top', master_signal: 'master_core',
        bus_endpoints: [{
          'name' => "#{instance.fetch('name')}.bus", 'direction' => 'initiator',
          'protocol' => endpoint.fetch('protocol'), 'signal' => 'master_core',
          'address_width' => context.fetch(:address_width), 'data_width' => endpoint.fetch('data_width'),
          'id_width' => endpoint.fetch('id_width'), 'user_width' => endpoint.fetch('user_width', 1),
          'clock_domain' => core_domain, 'required' => true
        }],
        external_ports: boot_port(integration),
        declarations: [axi_declarations(endpoint)],
        instances: [adapter_instance(endpoint, integration.fetch('adapter_module')),
                    wrapper_instance(endpoint, implementation.fetch('wrapper_module'), integration,
                                     ports, axi_ports, core_clk, core_reset, interrupt_signal)],
        design_sources: [], simulation_sources: []
      )
    end

    private

    def validate_integration!(integration, endpoint)
      fail_adapter('manifest AXI master integration has unknown kind') unless
        integration['kind'] == 'flat_axi_master'
      identifier!(integration['adapter_module'], 'adapter_module')
      ports = integration['ports']
      fail_adapter('manifest AXI master integration ports must be a map') unless ports.is_a?(Hash)
      missing = REQUIRED_PORT_ROLES - ports.keys
      fail_adapter("manifest AXI master integration is missing ports: #{missing.join(', ')}") unless missing.empty?
      unknown = ports.keys - (REQUIRED_PORT_ROLES + OPTIONAL_PORT_ROLES)
      fail_adapter("manifest AXI master integration has unknown ports: #{unknown.join(', ')}") unless unknown.empty?
      ports.each { |role, name| identifier!(name, "ports.#{role}") }
      axi_ports = integration['axi_ports']
      fail_adapter('manifest AXI master integration axi_ports must be a map') unless axi_ports.is_a?(Hash)
      missing = AXI_FIELDS - axi_ports.keys
      fail_adapter("manifest AXI master integration is missing AXI ports: #{missing.join(', ')}") unless missing.empty?
      AXI_FIELDS.each { |field| identifier!(axi_ports.fetch(field), "axi_ports.#{field}") }
      constants = integration.fetch('constants', {})
      fail_adapter('manifest AXI master integration constants must be a map') unless constants.is_a?(Hash)
      constants.each do |port, value|
        identifier!(port, "constants.#{port}")
        validate_constant!(value, "constants.#{port}")
      end
      bound_ports = ports.values + axi_ports.values
      collisions = constants.keys & bound_ports
      fail_adapter("manifest AXI master integration constants collide with bound ports: #{collisions.join(', ')}") unless
        collisions.empty?
      widths = integration.fetch('widths', {})
      fail_adapter('manifest AXI master integration widths must be a map') unless widths.is_a?(Hash)
      %w[boot_addr hart_id external_irq].each do |role|
        next unless ports.key?(role)
        value = widths.fetch(role, 1)
        fail_adapter("integration width #{role} must be a positive integer") unless value.is_a?(Integer) && value.positive?
      end
      prefix = integration.fetch('external_irq_prefix_zeros', 0)
      fail_adapter('external_irq_prefix_zeros must be a non-negative integer') unless prefix.is_a?(Integer) && prefix >= 0
      fail_adapter('external IRQ width must include the requested prefix') if
        ports.key?('external_irq') && prefix >= widths.fetch('external_irq', 1)
      endpoint
    end

    def validate_constant!(value, label)
      SocgenSvConstant.normalize(value)
    rescue ArgumentError => error
      fail_adapter("integration #{label} #{error.message}")
    end

    def constant_literal(value)
      SocgenSvConstant.normalize(value)
    end

    def boot_port(integration)
      return [] unless integration.fetch('ports').key?('boot_addr')

      [{
        'name' => 'boot_addr_i', 'direction' => 'input', 'width' => 32,
        'required' => true, 'default_policy' => 'reset_vector'
      }]
    end

    def axi_declarations(endpoint)
      data_width = endpoint.fetch('data_width')
      address_width = endpoint.fetch('address_width', 32)
      id_width = endpoint.fetch('id_width')
      AXI_FIELDS.map do |field|
        width = case WIDTH_KIND.fetch(field)
                when :id then id_width
                when :address then address_width
                when :data then data_width
                when :strobe then data_width / 8
                when :len then 8
                when :size then 3
                when :burst then 2
                when :cache then 4
                when :prot then 3
                when :resp then 2
                else 1
                end
        width == 1 ? "logic core_#{field};" : "logic [#{width - 1}:0] core_#{field};"
      end.join("\n") + "\nAXI_BUS #(.AXI_ADDR_WIDTH(#{address_width}), .AXI_DATA_WIDTH(#{data_width}), .AXI_ID_WIDTH(#{id_width}), .AXI_USER_WIDTH(1)) master_core ();"
    end

    def adapter_instance(endpoint, adapter_module)
      <<~SV.chomp
        #{adapter_module} #(
          .IdWidth(#{endpoint.fetch('id_width')}), .AddrWidth(#{endpoint.fetch('address_width', 32)}),
          .DataWidth(#{endpoint.fetch('data_width')})
        ) i_core_axi_adapter (
          #{adapter_connections}, .axi(master_core)
        );
      SV
    end

    def adapter_connections
      AXI_FIELDS.map do |field|
        direction = ADAPTER_OUTPUTS.include?(field) ? 'o' : 'i'
        "      .#{field}_#{direction}(core_#{field})"
      end.join(",\n")
    end

    def wrapper_instance(endpoint, wrapper, integration, ports, axi_ports, clock, reset, interrupt_signal)
      bindings = []
      bindings << ".#{ports.fetch('clock')}(#{clock})"
      bindings << ".#{ports.fetch('reset')}(#{reset})"
      bindings << ".#{ports.fetch('boot_addr')}(#{sized_boot_address(integration)})" if ports.key?('boot_addr')
      bindings << ".#{ports.fetch('hart_id')}(#{sized_constant(integration.fetch('widths', {}).fetch('hart_id', 1))})" if ports.key?('hart_id')
      bindings << ".#{ports.fetch('external_irq')}(#{external_irq_expression(integration, interrupt_signal.call('external'))})" if ports.key?('external_irq')
      bindings << ".#{ports.fetch('software_irq')}(#{interrupt_signal.call('software')}[0])" if ports.key?('software_irq')
      bindings << ".#{ports.fetch('timer_irq')}(#{interrupt_signal.call('timer')}[0])" if ports.key?('timer_irq')
      bindings << ".#{ports.fetch('debug_req')}(1'b0)" if ports.key?('debug_req')
      AXI_FIELDS.each { |field| bindings << ".#{axi_ports.fetch(field)}(core_#{field})" }
      integration.fetch('constants', {}).each do |port, value|
        bindings << ".#{port}(#{constant_literal(value)})"
      end
      <<~SV.chomp
        #{wrapper} i_core (
          #{bindings.join(",\n          ")}
        );
      SV
    end

    def sized_boot_address(integration)
      width = integration.fetch('widths', {}).fetch('boot_addr', 32)
      return 'boot_addr_i' if width == 32
      return "#{width}'(boot_addr_i)" if width < 32

      "{#{width - 32}'b0, boot_addr_i}"
    end

    def external_irq_expression(integration, signal)
      width = integration.fetch('widths', {}).fetch('external_irq', 1)
      prefix = integration.fetch('external_irq_prefix_zeros', 0)
      remaining = width - prefix
      suffix = if remaining == 1
                 "#{signal}[0]"
               else
                 "#{signal}[#{remaining - 1}:0]"
               end
      prefix.zero? ? suffix : "{#{prefix}'b0, #{suffix}}"
    end

    def sized_constant(width)
      "#{width}'b0"
    end

    def identifier!(value, label)
      fail_adapter("integration #{label} must be a SystemVerilog identifier") unless
        value.is_a?(String) && value.match?(/\A[a-zA-Z_][a-zA-Z0-9_]*\z/)
    end

    def fail_adapter(message)
      raise SocgenDiagnostics::Error.new(
        message, code: 'SOCGEN-E531', context: 'manifest AXI master adapter',
        hint: 'declare a flat_axi_master integration contract in the core implementation manifest'
      )
    end
  end
end
