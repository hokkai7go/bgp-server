# frozen_string_literal: true

require_relative 'test_helper'

# 127.0.0.0/8 の別アドレスを1ノードずつ割り当て、本物のTCPでBGPを張る
class TestIntegration < Minitest::Test
  include TestHelper
  include BGP

  def setup
    @port = 20_000 + rand(20_000)
    @speakers = []
    @threads = []
  end

  def teardown
    @speakers.each(&:stop)
    @threads.each { |t| t.join(5) }
  end

  # name: 127.0.0.N の N
  def node(n, as, neighbors:, networks: [], passive: [])
    config = {
      local_as: as, router_id: "10.255.0.#{n}",
      listen: { address: "127.0.0.#{n}", port: @port },
      hold_time: 9, connect_retry_time: 1,
      networks: networks,
      neighbors: neighbors.map do |peer_n, peer_as|
        { address: "127.0.0.#{peer_n}", remote_as: peer_as, port: @port, passive: passive.include?(peer_n) }
      end
    }
    s = Speaker.new(config, logger: null_logger)
    @speakers << s
    @threads << s.run_in_thread
    s
  end

  def best(speaker, prefix) = speaker.rib.best(pfx(prefix))

  def wait_established(*speakers)
    wait_until(message: 'sessions not established') do
      speakers.all? { |s| s.peers.all?(&:established?) }
    end
  end

  def test_ebgp_pair_exchanges_routes
    a = node(1, 65001, neighbors: { 2 => 65002 }, networks: ['10.1.0.0/24'])
    b = node(2, 65002, neighbors: { 1 => 65001 }, networks: ['10.2.0.0/24'])
    wait_established(a, b)
    wait_until { best(b, '10.1.0.0/24') && best(a, '10.2.0.0/24') }

    r = best(b, '10.1.0.0/24')
    assert_equal [65001], r.attributes.as_numbers
    assert_equal '127.0.0.1', r.attributes.next_hop
    assert_equal 100, r.attributes.local_pref
    # 両側から能動接続しても、衝突検出でセッションは1本に収束する
    assert_equal 1, a.peers.first.sessions.size
  end

  def test_three_node_chain_and_withdraw_propagation
    a = node(1, 65001, neighbors: { 2 => 65002 }, networks: ['10.1.0.0/24'])
    b = node(2, 65002, neighbors: { 1 => 65001, 3 => 65003 })
    c = node(3, 65003, neighbors: { 2 => 65002 })
    wait_established(a, b, c)
    wait_until { best(c, '10.1.0.0/24') }
    assert_equal [65002, 65001], best(c, '10.1.0.0/24').attributes.as_numbers
    assert_equal '127.0.0.2', best(c, '10.1.0.0/24').attributes.next_hop

    # Aが経路を取り下げたらCまで消える
    a.withdraw_local(pfx('10.1.0.0/24'))
    wait_until(message: 'withdraw did not reach C') { best(c, '10.1.0.0/24').nil? }
  end

  def test_triangle_prefers_shorter_path_and_fails_over_when_peer_dies
    a = node(1, 65001, neighbors: { 2 => 65002, 3 => 65003 }, networks: ['10.1.0.0/24'])
    b = node(2, 65002, neighbors: { 1 => 65001, 3 => 65003 })
    c = node(3, 65003, neighbors: { 1 => 65001, 2 => 65002 })
    wait_established(a, b, c)
    wait_until { c.rib.paths(pfx('10.1.0.0/24')).size == 2 }
    assert_equal [65001], best(c, '10.1.0.0/24').attributes.as_numbers

    # A-C のセッションだけ落とす: Aを止めると両方消えるので、C側からA向けセッションを閉じる
    c_to_a = c.peer('127.0.0.1')
    c_to_a.connect_retry_time = 60
    a.peer('127.0.0.3').passive = true # Aからの再接続も止める
    c_to_a.established_session.close('test: link down', notify: [ErrCode::CEASE, CeaseSub::ADMIN_RESET])
    wait_until(message: 'did not fail over to B') do
      (r = best(c, '10.1.0.0/24')) && r.attributes.as_numbers == [65002, 65001]
    end
  end

  def test_ibgp_keeps_next_hop_and_does_not_reflect
    # A(65001) --eBGP-- B1(65002) --iBGP-- B2(65002) --iBGP-- B3(65002)  ※B1-B3間はセッションなし
    a = node(1, 65001, neighbors: { 2 => 65002 }, networks: ['10.1.0.0/24'])
    b1 = node(2, 65002, neighbors: { 1 => 65001, 3 => 65002 })
    b2 = node(3, 65002, neighbors: { 2 => 65002, 4 => 65002 })
    b3 = node(4, 65002, neighbors: { 3 => 65002 })
    wait_established(a, b1, b2, b3)
    wait_until { best(b2, '10.1.0.0/24') }

    r = best(b2, '10.1.0.0/24')
    assert_equal [65001], r.attributes.as_numbers    # iBGPではAS_PATHを伸ばさない
    assert_equal '127.0.0.1', r.attributes.next_hop  # NEXT_HOPも変えない
    assert_equal 100, r.attributes.local_pref
    sleep 0.5
    assert_nil best(b3, '10.1.0.0/24'), 'iBGPで学んだ経路を別のiBGPピアへ流してはいけない'
  end

  def test_as_loop_is_dropped
    # A(65001)-B(65002)-C(65001): CはAと同じAS。Aの経路はCでループ扱いになる
    a = node(1, 65001, neighbors: { 2 => 65002 }, networks: ['10.1.0.0/24'])
    b = node(2, 65002, neighbors: { 1 => 65001, 3 => 65001 })
    c = node(3, 65001, neighbors: { 2 => 65002 }, networks: ['10.3.0.0/24'])
    wait_established(a, b, c)
    wait_until { best(b, '10.1.0.0/24') && best(b, '10.3.0.0/24') }
    sleep 0.5
    assert_nil best(c, '10.1.0.0/24')
    assert_nil best(a, '10.3.0.0/24')
  end

  def test_no_export_community_stays_inside_as
    # A1(65001) --iBGP-- A2(65001) --eBGP-- C(65003)、A1 --eBGP-- B(65002)
    a1 = node(1, 65001, neighbors: { 2 => 65001, 4 => 65002 })
    a2 = node(2, 65001, neighbors: { 1 => 65001, 3 => 65003 })
    c = node(3, 65003, neighbors: { 2 => 65001 })
    b = node(4, 65002, neighbors: { 1 => 65001 })
    wait_established(a1, a2, c, b)
    a1.originate(pfx('10.1.0.0/24'))
    a1.originate(pfx('10.1.1.0/24'), communities: [Community::NO_EXPORT])

    wait_until { best(a2, '10.1.1.0/24') && best(c, '10.1.0.0/24') && best(b, '10.1.0.0/24') }
    assert_includes best(a2, '10.1.1.0/24').attributes.communities, Community::NO_EXPORT # AS内には届く
    sleep 0.5
    assert_nil best(c, '10.1.1.0/24'), 'iBGPで受けたNO_EXPORT経路をeBGPへ出してはいけない'
    assert_nil best(b, '10.1.1.0/24'), 'NO_EXPORT経路を自AS外へ出してはいけない'
  end

  def test_passive_peer_waits_for_connection
    a = node(1, 65001, neighbors: { 2 => 65002 }, networks: ['10.1.0.0/24'], passive: [2])
    b = node(2, 65002, neighbors: { 1 => 65001 })
    wait_established(a, b)
    assert_equal :in, a.peers.first.established_session.direction
  end

  def test_session_with_wrong_as_never_establishes
    a = node(1, 65001, neighbors: { 2 => 65099 }, networks: ['10.1.0.0/24'])
    node(2, 65002, neighbors: { 1 => 65001 })
    wait_until { a.peers.first.last_error.to_s.include?('peer AS 65002') || a.peers.first.last_error.to_s.include?('2/2') }
    refute a.peers.first.established?
  end

  def test_control_socket
    path = "/tmp/bgpd-test-#{Process.pid}-#{rand(1_000_000)}.sock"
    s = Speaker.new({ local_as: 65001, router_id: '10.255.0.9', listen: { address: '127.0.0.9', port: @port },
                      control_socket: path, networks: ['10.9.0.0/24'], neighbors: [] }, logger: null_logger)
    @speakers << s
    @threads << s.run_in_thread
    ask = ->(cmd) { UNIXSocket.open(path) { |u| u.write("#{cmd}\n"); u.read } }
    assert_match(%r{\*> 10\.9\.0\.0/24}, ask.call('show rib'))
    assert_match(/announced/, ask.call('announce 10.10.0.0/16'))
    wait_until { best(s, '10.10.0.0/16') }
  end
end
