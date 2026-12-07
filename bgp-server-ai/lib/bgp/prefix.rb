# frozen_string_literal: true

require 'ipaddr'
require 'socket'

module BGP
  # IPv4プレフィックス。addrはホスト部をゼロにした32bit整数
  Prefix = Struct.new(:addr, :len) do
    include Comparable

    def self.parse(str)
      ip, l = str.to_s.split('/', 2)
      len = l.nil? ? 32 : Integer(l, 10)
      raise ArgumentError, "invalid prefix length: #{str}" unless (0..32).cover?(len)

      new(mask(IPAddr.new(ip).to_i, len), len)
    end

    def self.mask(addr, len)
      return 0 if len.zero?

      addr & ((0xFFFFFFFF << (32 - len)) & 0xFFFFFFFF)
    end

    # UPDATEのWithdrawn Routes / NLRI 欄をデコードする(RFC 4271 4.3)
    def self.decode_list(data)
      prefixes = []
      i = 0
      while i < data.bytesize
        len = data.getbyte(i)
        i += 1
        if len > 32
          raise NotificationError.new(ErrCode::UPDATE, UpdateSub::INVALID_NETWORK_FIELD, ''.b,
                                      "prefix length #{len} > 32")
        end

        nbytes = (len + 7) / 8
        if i + nbytes > data.bytesize
          raise NotificationError.new(ErrCode::UPDATE, UpdateSub::INVALID_NETWORK_FIELD, ''.b,
                                      'truncated prefix')
        end

        raw = data.byteslice(i, nbytes) + ("\x00".b * (4 - nbytes))
        i += nbytes
        prefixes << new(mask(raw.unpack1('N'), len), len)
      end
      prefixes
    end

    def encode
      [len].pack('C') + [addr].pack('N').byteslice(0, (len + 7) / 8)
    end

    def encoded_size
      1 + ((len + 7) / 8)
    end

    def <=>(other)
      [addr, len] <=> [other.addr, other.len]
    end

    def to_s
      "#{IPAddr.new(addr, Socket::AF_INET)}/#{len}"
    end
    alias_method :inspect, :to_s
  end
end
