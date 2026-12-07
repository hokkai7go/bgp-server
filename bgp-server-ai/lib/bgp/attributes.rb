# frozen_string_literal: true

require 'ipaddr'
require 'socket'

module BGP
  # Path Attributes (RFC 4271 4.3 / 5)
  #
  # as_path はセグメントの配列: [[Segment::AS_SEQUENCE, [65001, 65002]], ...]
  # unknown は透過させる optional transitive 属性: [[flags, type, value], ...]
  class PathAttributes
    attr_accessor :origin, :as_path, :next_hop, :med, :local_pref,
                  :atomic_aggregate, :aggregator, :communities, :unknown

    def initialize(origin: nil, as_path: [], next_hop: nil, med: nil, local_pref: nil,
                   atomic_aggregate: false, aggregator: nil, communities: [], unknown: [])
      @origin = origin
      @as_path = as_path
      @next_hop = next_hop
      @med = med
      @local_pref = local_pref
      @atomic_aggregate = atomic_aggregate
      @aggregator = aggregator
      @communities = communities
      @unknown = unknown
    end

    def dup
      PathAttributes.new(
        origin: origin, as_path: as_path.map { |t, asns| [t, asns.dup] }, next_hop: next_hop,
        med: med, local_pref: local_pref, atomic_aggregate: atomic_aggregate,
        aggregator: aggregator&.dup, communities: communities.dup, unknown: unknown.map(&:dup)
      )
    end

    # 決定プロセス用のAS_PATH長。AS_SETは中身の数に関係なく1と数える(RFC 4271 9.1.2.2)
    def as_path_length
      as_path.sum { |type, asns| type == Segment::AS_SET ? 1 : asns.size }
    end

    def as_numbers
      as_path.flat_map { |_, asns| asns }
    end

    def include_as?(asn)
      as_numbers.include?(asn)
    end

    # 隣接AS(MED比較の条件に使う)
    def neighbor_as
      first = as_path.first
      return nil unless first && first[0] == Segment::AS_SEQUENCE

      first[1].first
    end

    def prepend_as(asn)
      first = as_path.first
      if first && first[0] == Segment::AS_SEQUENCE && first[1].size < 255
        first[1].unshift(asn)
      else
        as_path.unshift([Segment::AS_SEQUENCE, [asn]])
      end
      self
    end

    def as_path_string
      as_path.map do |type, asns|
        type == Segment::AS_SET ? "{#{asns.join(',')}}" : asns.join(' ')
      end.join(' ')
    end

    def community_strings
      communities.map do |c|
        case c
        when Community::NO_EXPORT then 'no-export'
        when Community::NO_ADVERTISE then 'no-advertise'
        else "#{c >> 16}:#{c & 0xFFFF}"
        end
      end
    end

    def ==(other)
      other.is_a?(PathAttributes) && encode(four_octet: true) == other.encode(four_octet: true)
    end

    # ------------------------------------------------------------------
    # Encode
    # ------------------------------------------------------------------
    WELL_KNOWN = AttrFlag::TRANSITIVE
    OPT_NON_TRANS = AttrFlag::OPTIONAL
    OPT_TRANS = AttrFlag::OPTIONAL | AttrFlag::TRANSITIVE

    def encode(four_octet:)
      out = ''.b
      out << self.class.encode_attr(WELL_KNOWN, AttrType::ORIGIN, [origin].pack('C')) if origin
      out << self.class.encode_attr(WELL_KNOWN, AttrType::AS_PATH, encode_as_path(four_octet))
      out << self.class.encode_attr(WELL_KNOWN, AttrType::NEXT_HOP, IPAddr.new(next_hop).hton) if next_hop
      out << self.class.encode_attr(OPT_NON_TRANS, AttrType::MED, [med].pack('N')) if med
      out << self.class.encode_attr(WELL_KNOWN, AttrType::LOCAL_PREF, [local_pref].pack('N')) if local_pref
      out << self.class.encode_attr(WELL_KNOWN, AttrType::ATOMIC_AGGREGATE, ''.b) if atomic_aggregate
      if aggregator
        asn, ip = aggregator
        asn = AS_TRANS if !four_octet && asn > 0xFFFF
        value = [asn].pack(four_octet ? 'N' : 'n') + IPAddr.new(ip).hton
        out << self.class.encode_attr(OPT_TRANS, AttrType::AGGREGATOR, value)
      end
      unless communities.empty?
        out << self.class.encode_attr(OPT_TRANS, AttrType::COMMUNITIES, communities.pack('N*'))
      end
      unknown.each do |flags, type, value|
        out << self.class.encode_attr(flags | AttrFlag::PARTIAL, type, value)
      end
      out
    end

    def self.encode_attr(flags, type, value)
      flags &= ~AttrFlag::EXTENDED
      if value.bytesize > 255
        [flags | AttrFlag::EXTENDED, type, value.bytesize].pack('CCn') + value
      else
        [flags, type, value.bytesize].pack('CCC') + value
      end
    end

    private

    # 4オクテットAS非対応のピアには AS_TRANS で置き換えて送る(AS4_PATHは未実装)
    def encode_as_path(four_octet)
      as_path.map do |type, asns|
        list = four_octet ? asns : asns.map { |a| a > 0xFFFF ? AS_TRANS : a }
        [type, list.size].pack('CC') + list.pack(four_octet ? 'N*' : 'n*')
      end.join.b
    end

    # ------------------------------------------------------------------
    # Decode
    # ------------------------------------------------------------------
    public

    # 属性リスト全体の構造が壊れている → NotificationError (セッションリセット)
    # 個別の属性の中身がおかしい → AttributeError (RFC 7606 treat-as-withdraw)
    def self.decode(data, four_octet:)
      attrs = new
      seen = {}
      attr_error = nil
      i = 0
      while i < data.bytesize
        if i + 3 > data.bytesize
          raise NotificationError.new(ErrCode::UPDATE, UpdateSub::MALFORMED_ATTRIBUTE_LIST, ''.b,
                                      'truncated attribute header')
        end

        flags = data.getbyte(i)
        type = data.getbyte(i + 1)
        if flags & AttrFlag::EXTENDED != 0
          if i + 4 > data.bytesize
            raise NotificationError.new(ErrCode::UPDATE, UpdateSub::MALFORMED_ATTRIBUTE_LIST)
          end

          len = data.byteslice(i + 2, 2).unpack1('n')
          hlen = 4
        else
          len = data.getbyte(i + 2)
          hlen = 3
        end
        if i + hlen + len > data.bytesize
          raise NotificationError.new(ErrCode::UPDATE, UpdateSub::MALFORMED_ATTRIBUTE_LIST, ''.b,
                                      "attribute #{type} overruns attribute list")
        end

        value = data.byteslice(i + hlen, len)
        i += hlen + len

        # RFC 7606 3.g: 重複した属性は最初の1つ以外を捨てる
        next if seen[type]

        seen[type] = true
        begin
          attrs.send(:decode_one, flags, type, value, four_octet)
        rescue AttributeError => e
          attr_error ||= e
        end
      end
      [attrs, attr_error]
    end

    def decode_one(flags, type, value, four_octet)
      case type
      when AttrType::ORIGIN
        check_well_known(flags, type)
        check_len(type, value, 1)
        v = value.getbyte(0)
        raise AttributeError, "invalid ORIGIN #{v}" if v > 2

        @origin = v
      when AttrType::AS_PATH
        check_well_known(flags, type)
        @as_path = decode_as_path(value, four_octet ? 4 : 2)
      when AttrType::NEXT_HOP
        check_well_known(flags, type)
        check_len(type, value, 4)
        @next_hop = IPAddr.new_ntoh(value).to_s
      when AttrType::MED
        check_len(type, value, 4)
        @med = value.unpack1('N')
      when AttrType::LOCAL_PREF
        check_well_known(flags, type)
        check_len(type, value, 4)
        @local_pref = value.unpack1('N')
      when AttrType::ATOMIC_AGGREGATE
        check_len(type, value, 0)
        @atomic_aggregate = true
      when AttrType::AGGREGATOR
        expected = four_octet ? 8 : 6
        if value.bytesize != expected
          # RFC 7606 7.7: AGGREGATORの不正は属性を捨てるだけ
          return
        end

        asn = value.byteslice(0, expected - 4).unpack1(four_octet ? 'N' : 'n')
        @aggregator = [asn, IPAddr.new_ntoh(value.byteslice(-4, 4)).to_s]
      when AttrType::COMMUNITIES
        raise AttributeError, 'COMMUNITIES length not multiple of 4' if value.bytesize % 4 != 0

        @communities = value.unpack('N*')
      else
        if flags & AttrFlag::OPTIONAL == 0
          raise NotificationError.new(ErrCode::UPDATE, UpdateSub::UNRECOGNIZED_WELL_KNOWN,
                                      self.class.encode_attr(flags, type, value),
                                      "unrecognized well-known attribute #{type}")
        end
        # optional transitive は Partial を立てて透過、non-transitive は黙って捨てる
        @unknown << [flags & ~AttrFlag::EXTENDED, type, value] if flags & AttrFlag::TRANSITIVE != 0
      end
    end

    def check_well_known(flags, type)
      return if flags & AttrFlag::OPTIONAL == 0 && flags & AttrFlag::TRANSITIVE != 0

      raise AttributeError, "attribute flags error on type #{type}"
    end

    def check_len(type, value, expected)
      return if value.bytesize == expected

      raise AttributeError, "attribute #{type} length #{value.bytesize}, expected #{expected}"
    end

    def decode_as_path(value, as_size)
      segments = []
      i = 0
      while i < value.bytesize
        raise AttributeError, 'truncated AS_PATH segment' if i + 2 > value.bytesize

        type = value.getbyte(i)
        count = value.getbyte(i + 1)
        i += 2
        raise AttributeError, "invalid AS_PATH segment type #{type}" unless [1, 2].include?(type)
        raise AttributeError, 'empty AS_PATH segment' if count.zero?
        raise AttributeError, 'AS_PATH segment overrun' if i + (count * as_size) > value.bytesize

        asns = value.byteslice(i, count * as_size).unpack(as_size == 4 ? 'N*' : 'n*')
        i += count * as_size
        segments << [type, asns]
      end
      segments
    end
  end
end
