# frozen_string_literal: true

require_relative 'test_helper'

# ソケットを使わず、FSMの遷移とタイマーだけを確かめる
class TestSession < Minitest::Test
  include TestHelper
  include BGP

  class Recorder
    attr_reader :events

    def initialize = @events = []
    def on_open_received(_s) = @events << :open
    def on_established(_s) = @events << :established
    def on_update(_s, u) = @events << [:update, u]
    def on_route_refresh(_s, _r) = @events << :refresh
    def on_session_down(_s, reason, was) = @events << [:down, reason, was]
  end

  def setup
    @peer = Peer.new(address: '192.0.2.2', remote_as: 65002, local_as: 65001, router_id: '192.0.2.1', hold_time: 90)
    @t = FakeTransport.new
    @l = Recorder.new
    @s = Session.new(peer: @peer, transport: @t, direction: :out, local_address: '192.0.2.1',
                     now: 0, listener: @l, logger: null_logger)
  end

  def remote_open(asn: 65002, hold: 30, id: '192.0.2.2')
    Open.build(asn: asn, hold_time: hold, bgp_id: id).encode
  end

  def establish
    @s.receive(remote_open, 1)
    @s.receive(Keepalive.new.encode, 2)
  end

  def test_sends_open_on_creation
    assert_instance_of Open, @t.messages.first
    assert_equal :open_sent, @s.state
  end

  def test_open_then_keepalive_establishes_with_negotiated_hold_time
    @s.receive(remote_open, 1)
    assert_equal :open_confirm, @s.state
    assert_instance_of Keepalive, @t.messages.last
    @s.receive(Keepalive.new.encode, 2)
    assert_equal :established, @s.state
    assert_equal 30, @s.hold_time # min(90, 30)
    assert_equal 10.0, @s.keepalive_time
    assert_equal %i[open established], @l.events
  end

  def test_keepalive_timer_sends_keepalive
    establish
    n = @t.sent.size
    @s.tick(12)
    assert_equal n + 1, @t.sent.size
    assert_instance_of Keepalive, @t.messages.last
  end

  def test_hold_timer_expiry_sends_notification
    establish
    @s.tick(2 + 31)
    note = @t.messages.last
    assert_instance_of Notification, note
    assert_equal ErrCode::HOLD_TIMER, note.code
    assert @t.closed
    assert_equal :idle, @s.state
  end

  def test_hold_timer_reset_by_keepalive
    establish
    @s.receive(Keepalive.new.encode, 25)
    @s.tick(50)
    assert_equal :established, @s.state
  end

  def test_bad_peer_as
    @s.receive(remote_open(asn: 65099), 1)
    note = @t.messages.last
    assert_equal [ErrCode::OPEN, OpenSub::BAD_PEER_AS], [note.code, note.subcode]
    assert_equal :idle, @s.state
  end

  def test_unacceptable_hold_time
    @s.receive(remote_open(hold: 2), 1)
    note = @t.messages.last
    assert_equal [ErrCode::OPEN, OpenSub::UNACCEPTABLE_HOLD_TIME], [note.code, note.subcode]
  end

  def test_update_before_established_is_fsm_error
    @s.receive(Update.new.encode, 1)
    assert_equal ErrCode::FSM, @t.messages.last.code
  end

  def test_update_delivered_when_established
    establish
    @s.receive(Update.new(attributes: attrs(as_path: [65002]), nlri: [pfx('10.1.0.0/24')]).encode, 3)
    kind, update = @l.events.last
    assert_equal :update, kind
    assert_equal ['10.1.0.0/24'], update.nlri.map(&:to_s)
  end

  def test_notification_received_closes
    establish
    @s.receive(Notification.new(ErrCode::CEASE, CeaseSub::ADMIN_SHUTDOWN).encode, 3)
    assert_equal :idle, @s.state
    assert_equal :down, @l.events.last.first
  end
end
