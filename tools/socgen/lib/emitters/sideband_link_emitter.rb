# frozen_string_literal: true

module SocgenSidebandLinkEmitter
  class Error < StandardError; end

  module_function

  def emit(links:, fragments:, clock_resolver: nil, reset_resolver: nil)
    clock_resolver ||= method(:clock)
    reset_resolver ||= method(:reset)
    endpoint_list = fragments.flat_map(&:sideband_endpoints)
    endpoint_names = endpoint_list.map { |entry| entry.fetch('name') }
    fail_emit('sideband endpoint names contain duplicates') unless endpoint_names.uniq.length == endpoint_names.length
    endpoints = endpoint_list.to_h { |entry| [entry.fetch('name'), entry] }
    driven_sinks = []
    connected_sources = []
    declarations = []
    instances = links.map.with_index do |link, index|
      source = endpoints[link.fetch('from')]
      sink = endpoints[link.fetch('to')]
      fail_emit("missing sideband source #{link['from']}") unless source
      fail_emit("missing sideband sink #{link['to']}") unless sink
      fail_emit("sideband source #{link['from']} has wrong direction") unless source['direction'] == 'source'
      fail_emit("sideband sink #{link['to']} has wrong direction") unless sink['direction'] == 'sink'
      fail_emit("sideband kind #{link['kind']} does not match its endpoints") unless
        source['kind'] == link['kind'] && sink['kind'] == link['kind']
      fail_emit("sideband sink #{link['to']} has multiple drivers") if driven_sinks.include?(link['to'])
      fail_emit("sideband source #{link['from']} has multiple sinks") if connected_sources.include?(link['from'])
      driven_sinks << link['to']
      connected_sources << link['from']
      if source.fetch('clock_domain') == sink.fetch('clock_domain')
        <<~SV.chomp
          assign #{sink['request']} = #{source['request']};
          assign #{sink['single']} = #{source['single']};
          assign #{source['ack']} = #{sink['ack']};
        SV
      else
        req = "sideband_req_#{index}"
        single = "sideband_single_#{index}"
        declarations << "  logic #{req}, #{single};"
        <<~SV.chomp
          ocn_dma_req_ack_cdc i_sideband_#{index}_cdc (
            .src_clk_i(#{clock_resolver.call(source['clock_domain'])}),
            .src_rst_ni(#{reset_resolver.call(source['clock_domain'])}),
            .req_src_i(#{source['request']}), .single_src_i(#{source['single']}), .ack_src_o(#{source['ack']}),
            .dst_clk_i(#{clock_resolver.call(sink['clock_domain'])}),
            .dst_rst_ni(#{reset_resolver.call(sink['clock_domain'])}),
            .req_dst_o(#{req}), .single_dst_o(#{single}), .ack_dst_i(#{sink['ack']})
          );
          assign #{sink['request']} = #{req};
          assign #{sink['single']} = #{single};
        SV
      end
    end
    sink_defaults = endpoints.values.select { |entry| entry['direction'] == 'sink' }.flat_map do |sink|
      next [] if driven_sinks.include?(sink['name'])
      ["  assign #{sink['request']} = 1'b0;", "  assign #{sink['single']} = 1'b0;"]
    end
    source_defaults = endpoints.values.select { |entry| entry['direction'] == 'source' }.filter_map do |source|
      "  assign #{source['ack']} = 1'b0;" unless connected_sources.include?(source['name'])
    end
    { declarations: declarations, instances: instances + sink_defaults + source_defaults }
  rescue KeyError => error
    fail_emit("sideband link is missing #{error.key}")
  end

  def clock(domain)
    SocgenInterruptRouterEmitter.clock_signal(domain)
  end

  def reset(domain)
    SocgenInterruptRouterEmitter.reset_signal(domain)
  end

  def fail_emit(message)
    raise Error, message
  end
end
