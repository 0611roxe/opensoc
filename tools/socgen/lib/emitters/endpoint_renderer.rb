# frozen_string_literal: true

# Renders only protocol interfaces. Provider modules and topology policy remain
# outside this component, so adding an instance never adds an IP-type case.
module SocgenEndpointRenderer
  class Error < StandardError; end

  module_function

  def declaration(signal:, endpoint:, address_width:, array_size: nil)
    validate_signal(signal)
    protocol = endpoint.fetch('protocol')
    addr = endpoint.fetch('address_width', address_width)
    data = endpoint.fetch('data_width')
    id = endpoint.fetch('id_width', 0)
    validate_width(addr, 'address_width')
    validate_width(data, 'data_width')
    validate_nonnegative(id, 'id_width')
    suffix = array_suffix(array_size)
    case protocol
    when 'axi4'
      fail_render('AXI interface arrays are not supported by the simple composer') if array_size
      user = endpoint.fetch('user_width', 1)
      validate_width(user, 'user_width')
      fail_render('AXI id_width must be positive') unless id.positive?
      "  AXI_BUS #(.AXI_ADDR_WIDTH(#{addr}), .AXI_DATA_WIDTH(#{data}), " \
        ".AXI_ID_WIDTH(#{id}), .AXI_USER_WIDTH(#{user})) #{signal} ();"
    when 'ahb_lite'
      fail_render('AHB-Lite id_width must be zero') unless id.zero?
      "  OCN_AHB_LITE #(.ADDR_WIDTH(#{addr}), .DATA_WIDTH(#{data})) #{signal}#{suffix} ();"
    when 'apb3', 'apb4'
      fail_render("#{protocol.upcase} id_width must be zero") unless id.zero?
      interface = protocol == 'apb3' ? 'OCN_APB3' : 'APB'
      "  #{interface} #(.ADDR_WIDTH(#{addr}), .DATA_WIDTH(#{data})) #{signal}#{suffix} ();"
    else
      fail_render("unsupported endpoint protocol #{protocol}")
    end
  rescue KeyError => error
    fail_render("endpoint is missing #{error.key}")
  end

  def embedded_clock?(endpoint)
    endpoint.fetch('protocol') == 'ahb_lite'
  end

  def clock_assignments(signal:, endpoint:, clock:, reset:)
    return [] unless embedded_clock?(endpoint)

    ["  assign #{signal}.hclk = #{clock};", "  assign #{signal}.hreset_n = #{reset};"]
  end

  def array_suffix(size)
    return '' if size.nil?
    fail_render('interface array size must be a positive integer') unless size.is_a?(Integer) && size.positive?
    " [#{size - 1}:0]"
  end

  def validate_signal(signal)
    fail_render('interface signal must be an RTL identifier') unless
      signal.is_a?(String) && signal.match?(/\A[a-zA-Z_][a-zA-Z0-9_]*\z/)
  end

  def validate_width(value, field)
    fail_render("endpoint #{field} must be a positive integer") unless value.is_a?(Integer) && value.positive?
  end

  def validate_nonnegative(value, field)
    fail_render("endpoint #{field} must be a non-negative integer") unless value.is_a?(Integer) && value >= 0
  end

  def fail_render(message)
    raise Error, message
  end
end
