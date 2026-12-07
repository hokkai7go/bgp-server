# frozen_string_literal: true

require 'ipaddr'

module BGP
  module Message
    def self.frame(type, body)
      len = HEADER_LEN + body.bytesize
      raise ArgumentError, "message too long (#{len})" if len > MAX_MSG_LEN

      MARKER + [len, type].pack('nC') + body
    end

    # Framerで切り出したbodyを型ごとのオブジェクトに変換する
    def self.decode(type, body, four_octet: true)
      case type
      when MsgType::OPEN then Open.decode(body)
      when MsgType::UPDATE then Update.decode(body, four_octet: four_octet)
      when MsgType::NOTIFICATION then Notification.decode(body)
      when MsgType::KEEPALIVE then Keepalive.new
      when MsgType::ROUTE_REFRESH then RouteRefresh.decode(body)
      end
    end
  end

  # ----------------------------------------------------------------------
  # OPEN (RFC 4271 4.2 + RFC 5492 Capabilities)
  # ----------------------------------------------------------------------
  class Open
    attr_reader :version, :my_as, :hold_time, :bgp_id, :capabilities

    # capabilities: [[code, value], ...]
    def initialize(my_as:, hold_time:, bgp_id:, capabilities: [], version: VERSION)
      @version = version
      @my_as = my_as
      @hold_time = hold_time
      @bgp_id = bgp_id
      @capabilities = capabilities
    end

    def self.build(asn:, hold_time:, bgp_id:)
      caps = [
        [Cap::MULTIPROTOCOL, [AFI::IPV4, 0, SAFI::UNICAST].pack('nCC')],
        [Cap::ROUTE_REFRESH, ''.b],
        [Cap::FOUR_OCTET_AS, [asn].pack('N')]
      ]
      new(my_as: asn > 0xFFFF ? AS_TRANS : asn, hold_time: hold_time, bgp_id: bgp_id, capabilities: caps)
    end

    def type = MsgType::OPEN

    def capability(code)
      capabilities.find { |c, _| c == code }&.last
    end

    def four_octet_as
      v = capability(Cap::FOUR_OCTET_AS)
      v&.bytesize == 4 ? v.unpack1('N') : nil
    end

    # 4オクテットAS capabilityがあればそちらを本当のASとして使う
    def asn
      four_octet_as || my_as
    end

    def bgp_id_int
      IPAddr.new(bgp_id).to_i
    end

    def encode
      caps = capabilities.map { |code, value| [code, value.bytesize].pack('CC') + value }.join.b
      opt = caps.empty? ? ''.b : [2, caps.bytesize].pack('CC') + caps
      body = [version, my_as, hold_time].pack('Cnn') + IPAddr.new(bgp_id).hton + [opt.bytesize].pack('C') + opt
      Message.frame(type, body)
    end

    def self.decode(body)
      version = body.getbyte(0)
      unless version == VERSION
        raise NotificationError.new(ErrCode::OPEN, OpenSub::UNSUPPORTED_VERSION, [VERSION].pack('n'),
                                    "unsupported version #{version}")
      end

      my_as, hold_time = body.byteslice(1, 4).unpack('nn')
      bgp_id = IPAddr.new_ntoh(body.byteslice(5, 4)).to_s
      opt_len = body.getbyte(9)
      opt = body.byteslice(10, opt_len) || ''.b
      if opt.bytesize != opt_len || body.bytesize != 10 + opt_len
        raise NotificationError.new(ErrCode::HEADER, HeaderSub::BAD_LENGTH, [body.bytesize + HEADER_LEN].pack('n'))
      end

      new(version: version, my_as: my_as, hold_time: hold_time, bgp_id: bgp_id,
          capabilities: decode_opt_params(opt))
    end

    def self.decode_opt_params(opt)
      caps = []
      i = 0
      while i < opt.bytesize
        ptype = opt.getbyte(i)
        plen = opt.getbyte(i + 1)
        pval = opt.byteslice(i + 2, plen)
        raise NotificationError.new(ErrCode::OPEN, 0) if pval.nil? || pval.bytesize != plen

        i += 2 + plen
        unless ptype == 2
          raise NotificationError.new(ErrCode::OPEN, OpenSub::UNSUPPORTED_OPT_PARAM, ''.b,
                                      "unsupported optional parameter #{ptype}")
        end

        j = 0
        while j < pval.bytesize
          code = pval.getbyte(j)
          clen = pval.getbyte(j + 1)
          raise NotificationError.new(ErrCode::OPEN, 0) if clen.nil? || j + 2 + clen > pval.bytesize

          caps << [code, pval.byteslice(j + 2, clen)]
          j += 2 + clen
        end
      end
      caps
    end
  end

  # ----------------------------------------------------------------------
  # UPDATE (RFC 4271 4.3)
  # ----------------------------------------------------------------------
  class Update
    attr_reader :withdrawn, :attributes, :nlri, :attribute_error

    def initialize(withdrawn: [], attributes: nil, nlri: [], attribute_error: nil)
      @withdrawn = withdrawn
      @attributes = attributes
      @nlri = nlri
      @attribute_error = attribute_error
    end

    def type = MsgType::UPDATE

    # 何も入っていないUPDATEは End-of-RIB マーカー (RFC 4724)
    def end_of_rib?
      withdrawn.empty? && nlri.empty? && attributes.nil?
    end

    def encode(four_octet: true)
      w = withdrawn.map(&:encode).join.b
      a = attributes ? attributes.encode(four_octet: four_octet) : ''.b
      n = nlri.map(&:encode).join.b
      Message.frame(type, [w.bytesize].pack('n') + w + [a.bytesize].pack('n') + a + n)
    end

    def self.decode(body, four_octet:)
      malformed = -> { NotificationError.new(ErrCode::UPDATE, UpdateSub::MALFORMED_ATTRIBUTE_LIST) }
      raise malformed.call if body.bytesize < 4

      wlen = body.byteslice(0, 2).unpack1('n')
      raise malformed.call if 2 + wlen + 2 > body.bytesize

      withdrawn = Prefix.decode_list(body.byteslice(2, wlen))
      alen = body.byteslice(2 + wlen, 2).unpack1('n')
      raise malformed.call if 4 + wlen + alen > body.bytesize

      attr_data = body.byteslice(4 + wlen, alen)
      nlri = Prefix.decode_list(body.byteslice(4 + wlen + alen..) || ''.b)

      if alen.zero?
        # 属性なしでNLRIだけ来るのは不正 (RFC 7606 5.2 ではセッションリセット)
        raise NotificationError.new(ErrCode::UPDATE, UpdateSub::MISSING_WELL_KNOWN) unless nlri.empty?

        return new(withdrawn: withdrawn)
      end

      attrs, err = PathAttributes.decode(attr_data, four_octet: four_octet)
      if err.nil? && !nlri.empty?
        missing = []
        missing << 'ORIGIN' if attrs.origin.nil?
        missing << 'NEXT_HOP' if attrs.next_hop.nil?
        missing << 'AS_PATH' if attr_data.bytesize.positive? && !as_path_present?(attr_data)
        err = AttributeError.new("missing well-known attribute(s): #{missing.join(', ')}") unless missing.empty?
      end

      if err
        # treat-as-withdraw: このUPDATEのNLRIはすべて取り消し扱い
        return new(withdrawn: withdrawn + nlri, attributes: nil, nlri: [], attribute_error: err)
      end

      new(withdrawn: withdrawn, attributes: attrs, nlri: nlri)
    end

    # AS_PATHが空(iBGPのローカル経路)と「AS_PATH属性なし」を区別するため、生データを見る
    def self.as_path_present?(data)
      i = 0
      while i + 3 <= data.bytesize
        flags = data.getbyte(i)
        return true if data.getbyte(i + 1) == AttrType::AS_PATH

        if flags & AttrFlag::EXTENDED != 0
          i += 4 + data.byteslice(i + 2, 2).unpack1('n')
        else
          i += 3 + data.getbyte(i + 2)
        end
      end
      false
    end
  end

  # ----------------------------------------------------------------------
  # NOTIFICATION (RFC 4271 4.5)
  # ----------------------------------------------------------------------
  class Notification
    attr_reader :code, :subcode, :data

    def initialize(code, subcode, data = ''.b)
      @code = code
      @subcode = subcode
      @data = data.b
    end

    def type = MsgType::NOTIFICATION

    def encode
      Message.frame(type, [code, subcode].pack('CC') + data)
    end

    def self.decode(body)
      new(body.getbyte(0), body.getbyte(1), body.byteslice(2..) || ''.b)
    end

    def to_s
      "#{code}/#{subcode}#{data.empty? ? '' : " data=#{data.unpack1('H*')}"}"
    end
  end

  class Keepalive
    def type = MsgType::KEEPALIVE

    def encode
      Message.frame(type, ''.b)
    end
  end

  # ROUTE-REFRESH (RFC 2918)
  class RouteRefresh
    attr_reader :afi, :safi

    def initialize(afi = AFI::IPV4, safi = SAFI::UNICAST)
      @afi = afi
      @safi = safi
    end

    def type = MsgType::ROUTE_REFRESH

    def encode
      Message.frame(type, [afi, 0, safi].pack('nCC'))
    end

    def self.decode(body)
      raise NotificationError.new(ErrCode::HEADER, HeaderSub::BAD_LENGTH) unless body.bytesize == 4

      afi, _res, safi = body.unpack('nCC')
      new(afi, safi)
    end
  end

  # ----------------------------------------------------------------------
  # TCPストリームからメッセージ単位で切り出す (RFC 4271 6.1 のヘッダ検査込み)
  # ----------------------------------------------------------------------
  class Framer
    MIN_LEN = {
      MsgType::OPEN => 29, MsgType::UPDATE => 23, MsgType::NOTIFICATION => 21,
      MsgType::KEEPALIVE => 19, MsgType::ROUTE_REFRESH => 23
    }.freeze

    def initialize
      @buf = ''.b
    end

    def <<(data)
      @buf << data.b
      self
    end

    def buffered_bytes = @buf.bytesize

    # 完成したメッセージごとに [type, body] をyieldする
    def each_message
      loop do
        return if @buf.bytesize < HEADER_LEN

        unless @buf.byteslice(0, 16) == MARKER
          raise NotificationError.new(ErrCode::HEADER, HeaderSub::NOT_SYNCHRONIZED, ''.b, 'marker mismatch')
        end

        len = @buf.byteslice(16, 2).unpack1('n')
        type = @buf.getbyte(18)
        bad_len = NotificationError.new(ErrCode::HEADER, HeaderSub::BAD_LENGTH, [len].pack('n'), "bad length #{len}")
        raise bad_len if len < HEADER_LEN || len > MAX_MSG_LEN
        unless MIN_LEN.key?(type)
          raise NotificationError.new(ErrCode::HEADER, HeaderSub::BAD_TYPE, [type].pack('C'), "bad type #{type}")
        end
        raise bad_len if len < MIN_LEN[type]
        raise bad_len if type == MsgType::KEEPALIVE && len != HEADER_LEN
        return if @buf.bytesize < len

        body = @buf.byteslice(HEADER_LEN, len - HEADER_LEN)
        @buf = @buf.byteslice(len..) || ''.b
        yield type, body
      end
    end
  end
end
