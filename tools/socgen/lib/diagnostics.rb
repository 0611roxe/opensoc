# frozen_string_literal: true

module SocgenDiagnostics
  class Error < StandardError
    attr_reader :code, :context, :hint

    def initialize(message, code: 'SOCGEN-E100', context: nil, hint: nil)
      super(message)
      @code = code
      @context = context
      @hint = hint
    end

    def formatted
      fields = [code, message]
      fields << "context=#{context}" if context
      fields << "hint=#{hint}" if hint
      fields.join(' ')
    end
  end
end
