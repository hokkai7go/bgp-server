# frozen_string_literal: true

require_relative 'test_helper'

class TestMessage < Minitest::Test
  include TestHelper
  include BGP

  def decode_one(bytes, four_octet: true)
    framer = Framer.new << bytes
    result = nil
    framer.each_message { |t, body| result = Message.decode(t, body, four_octet: four_octet) }
    result
  end

  def test_prefix_roundtrip_and_host_bits_masked
    p = Prefix.parse('10.1.2.3/23')
    assert_equal '10.1.2.0/23', p.to_s
    assert_equal [23, 10, 1, 2].pack('C*'), p.encode
    assert_equal [p], Prefix.decode_list(p.encode)
    assert_equal '0.0.0.0/0', Prefix.decode_list("\x00".b).first.to_s
  end

  def test_prefix_length_over_32_is_invalid_network_field
    e = assert_raises(NotificationError) { Prefix.decode_list([33, 1, 2, 3, 4, 5].pack('C*')) }
    assert_equal [ErrCode::UPDATE, UpdateSub::INVALID_NETWORK_FIELD], [e.code, e.subcode]
  end

  def test_open_roundtrip_with_capabilities
    open = Open.build(asn: 4_200_000_001, hold_time: 90, bgp_id: '192.0.2.1')
    got = decode_one(open.encode)
    assert_equal AS_TRANS, got.my_as
    assert_equal 4_200_000_001, got.asn
    assert_equal 90, got.hold_time
    assert_equal '192.0.2.1', got.bgp_id
    refute_nil got.capability(Cap::ROUTE_REFRESH)
    assert_equal [AFI::IPV4, 0, SAFI::UNICAST].pack('nCC'), got.capability(Cap::MULTIPROTOCOL)
  end

  def test_open_wrong_version
    bytes = Open.build(asn: 65001, hold_time: 90, bgp_id: '192.0.2.1').encode
    bytes.setbyte(19, 3)
    e = assert_raises(NotificationError) { decode_one(bytes) }
    assert_equal [ErrCode::OPEN, OpenSub::UNSUPPORTED_VERSION], [e.code, e.subcode]
    assert_equal [4].pack('n'), e.data
  end

  def test_header_errors
    bad_marker = Keepalive.new.encode
    bad_marker.setbyte(0, 0)
    e = assert_raises(NotificationError) { decode_one(bad_marker) }
    assert_equal [ErrCode::HEADER, HeaderSub::NOT_SYNCHRONIZED], [e.code, e.subcode]

    bad_type = Message.frame(9, ''.b)
    e = assert_raises(NotificationError) { decode_one(bad_type) }
    assert_equal HeaderSub::BAD_TYPE, e.subcode

    long_keepalive = Message.frame(MsgType::KEEPALIVE, "\x00".b)
    e = assert_raises(NotificationError) { decode_one(long_keepalive) }
    assert_equal HeaderSub::BAD_LENGTH, e.subcode
  end

  def test_framer_handles_fragmented_and_concatenated_stream
    stream = Keepalive.new.encode + Open.build(asn: 65001, hold_time: 90, bgp_id: '10.0.0.1').encode
    framer = Framer.new
    types = []
    stream.each_char { |c| framer << c; framer.each_message { |t, _| types << t } }
    assert_equal [MsgType::KEEPALIVE, MsgType::OPEN], types
  end

  def test_update_roundtrip_four_octet
    a = attrs(as_path: [65002, 4_200_000_001], med: 50, communities: [(65002 << 16) | 100, Community::NO_EXPORT])
    u = Update.new(withdrawn: [pfx('10.9.0.0/16')], attributes: a, nlri: [pfx('10.1.0.0/24'), pfx('10.2.0.0/15')])
    got = decode_one(u.encode(four_octet: true))
    assert_equal ['10.9.0.0/16'], got.withdrawn.map(&:to_s)
    assert_equal %w[10.1.0.0/24 10.2.0.0/15], got.nlri.map(&:to_s)
    assert_equal [65002, 4_200_000_001], got.attributes.as_numbers
    assert_equal 50, got.attributes.med
    assert_equal %w[65002:100 no-export], got.attributes.community_strings
    assert_nil got.attribute_error
  end

  def test_update_two_octet_peer_gets_as_trans
    u = Update.new(attributes: attrs(as_path: [65002, 4_200_000_001]), nlri: [pfx('10.1.0.0/24')])
    got = decode_one(u.encode(four_octet: false), four_octet: false)
    assert_equal [65002, AS_TRANS], got.attributes.as_numbers
  end

  def test_end_of_rib
    assert decode_one(Update.new.encode).end_of_rib?
  end

  def test_missing_next_hop_is_treat_as_withdraw
    a = attrs
    a.next_hop = nil
    got = decode_one(Update.new(attributes: a, nlri: [pfx('10.1.0.0/24')]).encode)
    assert_empty got.nlri
    assert_equal ['10.1.0.0/24'], got.withdrawn.map(&:to_s)
    assert_match(/NEXT_HOP/, got.attribute_error.message)
  end

  def test_bad_origin_value_is_treat_as_withdraw
    bytes = Update.new(attributes: attrs, nlri: [pfx('10.1.0.0/24')]).encode
    # ORIGIN属性は属性欄の先頭(ヘッダ19+withdrawn長2+属性長2 のあと、flags/type/len の次)
    bytes.setbyte(19 + 2 + 2 + 3, 7)
    got = decode_one(bytes)
    assert_empty got.nlri
    assert_match(/ORIGIN/, got.attribute_error.message)
  end

  def test_attribute_overrun_is_session_reset
    bytes = Update.new(attributes: attrs, nlri: [pfx('10.1.0.0/24')]).encode
    bytes.setbyte(19 + 2 + 2 + 2, 200) # ORIGINの長さを嘘にする
    e = assert_raises(NotificationError) { decode_one(bytes) }
    assert_equal [ErrCode::UPDATE, UpdateSub::MALFORMED_ATTRIBUTE_LIST], [e.code, e.subcode]
  end

  def test_unknown_optional_transitive_passes_through_with_partial
    a = attrs
    a.unknown << [AttrFlag::OPTIONAL | AttrFlag::TRANSITIVE, 99, 'abc'.b]
    got = decode_one(Update.new(attributes: a, nlri: [pfx('10.1.0.0/24')]).encode)
    flags, type, value = got.attributes.unknown.first
    assert_equal 99, type
    assert_equal 'abc', value
    refute_equal 0, flags & AttrFlag::PARTIAL
  end

  def test_extended_length_attribute
    a = attrs(communities: (1..100).to_a) # 400バイト > 255
    got = decode_one(Update.new(attributes: a, nlri: [pfx('10.1.0.0/24')]).encode)
    assert_equal (1..100).to_a, got.attributes.communities
  end

  def test_notification_and_route_refresh_roundtrip
    n = decode_one(Notification.new(ErrCode::CEASE, CeaseSub::ADMIN_SHUTDOWN, 'bye'.b).encode)
    assert_equal [6, 2, 'bye'], [n.code, n.subcode, n.data]
    rr = decode_one(RouteRefresh.new.encode)
    assert_equal [AFI::IPV4, SAFI::UNICAST], [rr.afi, rr.safi]
  end
end
