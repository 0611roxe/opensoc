#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative '../../artifacts/validate_cdc_report'

policy = {
  'schema' => 1, 'name' => 'bus_crossing', 'description' => 'Two reviewed endpoints',
  'rules' => [{ 'id' => 'CDC-15', 'severity' => 'Warning',
                'source' => 'src[%{bit}]/C', 'destination' => 'dst[%{bit}]/D',
                'variables' => { 'bit' => { 'first' => 0, 'last' => 1 } } }]
}
report = "1 CDC-15 Warning bundled src[0]/C dst[0]/D\n2 CDC-15 Warning bundled src[1]/C dst[1]/D\n"
abort 'valid crossing count changed' unless SocgenCdcReport.validate(report, policy) == 2
[report.lines.first, report + report, report.sub('dst[1]', 'dst[2]'), report.sub('Warning', 'Critical')].each do |bad|
  begin
    SocgenCdcReport.validate(bad, policy)
    abort 'invalid CDC report unexpectedly passed'
  rescue SocgenCdcReport::Error
    next
  end
end
puts 'SOCGEN_CDC_REPORT_PASS reviewed=2 negatives=4'
