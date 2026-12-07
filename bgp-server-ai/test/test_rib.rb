# frozen_string_literal: true

require_relative 'test_helper'

class TestRib < Minitest::Test
  include TestHelper
  include BGP

  def setup
    @ebgp_a = Peer.new(address: '192.0.2.10', remote_as: 65010, local_as: 65001, router_id: '1.1.1.1')
    @ebgp_b = Peer.new(address: '192.0.2.20', remote_as: 65020, local_as: 65001, router_id: '1.1.1.1')
    @ibgp = Peer.new(address: '192.0.2.30', remote_as: 65001, local_as: 65001, router_id: '1.1.1.1')
    @prefix = pfx('10.0.0.0/24')
  end

  def route(peer, bgp_id: 1, **kw)
    Route.new(prefix: @prefix, attributes: attrs(**kw), peer: peer, peer_bgp_id: bgp_id)
  end

  def winner(a, b)
    rib = Rib.new
    rib.update(a)
    rib.update(b)
    [rib.best(@prefix), Decision.compare(a, b).last]
  end

  def test_higher_local_pref_wins_over_shorter_path
    a = route(@ebgp_a, as_path: [65010], local_pref: 100)
    b = route(@ebgp_b, as_path: [65020, 65030], local_pref: 200)
    best, step = winner(a, b)
    assert_same b, best
    assert_equal :local_pref, step
  end

  def test_shorter_as_path_wins
    best, step = winner(route(@ebgp_a, as_path: [65010, 65011]), b = route(@ebgp_b, as_path: [65020]))
    assert_same b, best
    assert_equal :as_path_length, step
  end

  def test_as_set_counts_as_one
    a = attrs
    a.as_path = [[Segment::AS_SEQUENCE, [1]], [Segment::AS_SET, [2, 3, 4]]]
    assert_equal 2, a.as_path_length
  end

  def test_origin_igp_beats_incomplete
    a = route(@ebgp_a, as_path: [65010], origin: Origin::INCOMPLETE)
    b = route(@ebgp_b, as_path: [65020])
    assert_equal [b, :origin], winner(a, b).then { |best, step| [best, step] }
  end

  def test_med_compared_only_within_same_neighbor_as
    same_as_peer = Peer.new(address: '192.0.2.11', remote_as: 65010, local_as: 65001, router_id: '1.1.1.1')
    a = route(@ebgp_a, as_path: [65010], med: 50, bgp_id: 1)
    b = route(same_as_peer, as_path: [65010], med: 10, bgp_id: 2)
    assert_equal [b, :med], winner(a, b)

    # 隣接ASが違えばMEDは見ず、router-idで決まる
    c = route(@ebgp_b, as_path: [65020], med: 10, bgp_id: 2)
    assert_equal [a, :router_id], winner(a, c)
  end

  def test_ebgp_preferred_over_ibgp
    a = route(@ibgp, as_path: [65010], local_pref: 100, bgp_id: 1)
    b = route(@ebgp_a, as_path: [65010], local_pref: 100, bgp_id: 9)
    assert_equal [b, :ebgp_over_ibgp], winner(a, b)
  end

  def test_local_route_always_wins
    local = Route.new(prefix: @prefix, attributes: attrs(as_path: []), peer: nil, peer_bgp_id: 0)
    other = route(@ebgp_a, local_pref: 1000)
    assert_equal [local, :local_origin], winner(other, local)
  end

  def test_withdraw_and_remove_peer_reselects
    rib = Rib.new
    a = route(@ebgp_a, as_path: [65010])
    b = route(@ebgp_b, as_path: [65020, 65021])
    rib.update(a)
    rib.update(b)
    assert_same a, rib.best(@prefix)
    assert_equal [@prefix], rib.remove_peer(@ebgp_a)
    assert_same b, rib.best(@prefix)
    assert rib.withdraw(@prefix, @ebgp_b)
    assert_nil rib.best(@prefix)
    refute rib.withdraw(@prefix, @ebgp_b)
  end
end
