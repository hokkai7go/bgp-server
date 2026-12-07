# frozen_string_literal: true

module BGP
  # セッションを落としてNOTIFICATIONを送るべきエラー
  class NotificationError < StandardError
    attr_reader :code, :subcode, :data

    def initialize(code, subcode, data = ''.b, message = nil)
      @code = code
      @subcode = subcode
      @data = data.b
      super(message || "BGP error #{code}/#{subcode}")
    end
  end

  # RFC 7606 の treat-as-withdraw で扱う属性エラー(セッションは落とさない)
  class AttributeError < StandardError; end
end
