# frozen_string_literal: true

module BGP
  MARKER      = ("\xFF".b * 16).freeze
  HEADER_LEN  = 19
  MAX_MSG_LEN = 4096
  VERSION     = 4
  AS_TRANS    = 23_456 # RFC 6793

  # 接続前やOPEN受信前のHold Timer。RFC 4271 8.2.2 の推奨値(4分)
  LARGE_HOLD_TIME = 240

  module MsgType
    OPEN          = 1
    UPDATE        = 2
    NOTIFICATION  = 3
    KEEPALIVE     = 4
    ROUTE_REFRESH = 5 # RFC 2918

    NAMES = { OPEN => 'OPEN', UPDATE => 'UPDATE', NOTIFICATION => 'NOTIFICATION',
              KEEPALIVE => 'KEEPALIVE', ROUTE_REFRESH => 'ROUTE-REFRESH' }.freeze
  end

  # NOTIFICATION Error Code (RFC 4271 4.5)
  module ErrCode
    HEADER     = 1
    OPEN       = 2
    UPDATE     = 3
    HOLD_TIMER = 4
    FSM        = 5
    CEASE      = 6
  end

  module HeaderSub
    NOT_SYNCHRONIZED = 1
    BAD_LENGTH       = 2
    BAD_TYPE         = 3
  end

  module OpenSub
    UNSUPPORTED_VERSION    = 1
    BAD_PEER_AS            = 2
    BAD_BGP_IDENTIFIER     = 3
    UNSUPPORTED_OPT_PARAM  = 4
    UNACCEPTABLE_HOLD_TIME = 6
    UNSUPPORTED_CAPABILITY = 7 # RFC 5492
  end

  module UpdateSub
    MALFORMED_ATTRIBUTE_LIST   = 1
    UNRECOGNIZED_WELL_KNOWN    = 2
    MISSING_WELL_KNOWN         = 3
    ATTRIBUTE_FLAGS_ERROR      = 4
    ATTRIBUTE_LENGTH_ERROR     = 5
    INVALID_ORIGIN             = 6
    INVALID_NEXT_HOP           = 8
    OPTIONAL_ATTRIBUTE_ERROR   = 9
    INVALID_NETWORK_FIELD      = 10
    MALFORMED_AS_PATH          = 11
  end

  # RFC 4486
  module CeaseSub
    ADMIN_SHUTDOWN      = 2
    PEER_DECONFIGURED   = 3
    ADMIN_RESET         = 4
    CONNECTION_REJECTED = 5
    COLLISION           = 7
  end

  module Cap
    MULTIPROTOCOL = 1  # RFC 4760
    ROUTE_REFRESH = 2  # RFC 2918
    FOUR_OCTET_AS = 65 # RFC 6793
  end

  module AFI
    IPV4 = 1
  end

  module SAFI
    UNICAST = 1
  end

  module AttrType
    ORIGIN           = 1
    AS_PATH          = 2
    NEXT_HOP         = 3
    MED              = 4
    LOCAL_PREF       = 5
    ATOMIC_AGGREGATE = 6
    AGGREGATOR       = 7
    COMMUNITIES      = 8 # RFC 1997
  end

  module AttrFlag
    OPTIONAL   = 0x80
    TRANSITIVE = 0x40
    PARTIAL    = 0x20
    EXTENDED   = 0x10
  end

  module Origin
    IGP        = 0
    EGP        = 1
    INCOMPLETE = 2
    NAMES = { IGP => 'i', EGP => 'e', INCOMPLETE => '?' }.freeze
  end

  module Segment
    AS_SET      = 1
    AS_SEQUENCE = 2
  end

  module Community
    NO_EXPORT    = 0xFFFFFF01
    NO_ADVERTISE = 0xFFFFFF02
  end
end
