# frozen_string_literal: true

# Shared by manifest loading and RTL emission so normalization remains idempotent.
module SocgenSvConstant
  module_function

  def normalize(value)
    return value.to_s if value.is_a?(Integer)
    return "1'b1" if value == true
    return "1'b0" if value == false

    if value.is_a?(String)
      return value if value.match?(/\A(?:-?\d+|'[01xXzZ])\z/)

      literal = value.match(/\A[1-9]\d*'[sS]?([bodhBODH])([0-9a-fA-F_xXzZ?]+)\z/)
      if literal
        digits = literal[2].delete('_')
        pattern = { 'b' => /\A[01xXzZ?]+\z/, 'o' => /\A[0-7xXzZ?]+\z/,
                    'd' => /\A(?:\d+|[xXzZ?])\z/, 'h' => /\A[0-9a-fA-FxXzZ?]+\z/ }
        return value if digits.match?(pattern.fetch(literal[1].downcase))
      end
    end
    raise ArgumentError, 'must be a safe SystemVerilog constant'
  end
end
