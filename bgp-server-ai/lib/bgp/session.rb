# frozen_string_literal: true

module BGP
  # TCP接続1本ぶんのBGP FSM (RFC 4271 8)
  #
  # TCPが確立した時点で生成されるので、状態は OpenSent から始まる。
  # Idle/Connect/Active はピア単位の状態として Peer が持つ。
  # 衝突検出(6.8)のために1ピアが一時的に2つのSessionを持つことがある。
  #
  # ソケットには触らず、transport (#write, #close を持つ) にバイト列を渡すだけ。
  # 時刻は呼び出し側から now(単調増加の秒) で渡す。これでFSMを単体テストできる。
  class Session
    attr_reader :peer, :direction, :state, :remote_open, :hold_time, :keepalive_time,
                :four_octet, :local_address, :close_reason, :established_at

    # listener: on_open_received(session), on_established(session),
    #           on_update(session, update), on_route_refresh(session, rr),
    #           on_session_down(session, reason)
    def initialize(peer:, transport:, direction:, local_address:, now:, listener:, logger:)
      @peer = peer
      @transport = transport
      @direction = direction # :in / :out
      @local_address = local_address
      @listener = listener
      @log = logger
      @framer = Framer.new
      @state = :open_sent
      @four_octet = false
      @hold_deadline = now + LARGE_HOLD_TIME
      @keepalive_deadline = nil
      send_message(Open.build(asn: peer.local_as, hold_time: peer.hold_time, bgp_id: peer.router_id))
    end

    def established? = @state == :established
    def closed? = @state == :idle

    def receive(data, now)
      return if closed?

      @framer << data
      @framer.each_message do |type, body|
        msg = Message.decode(type, body, four_octet: @four_octet)
        @log.debug { "#{tag} <-- #{MsgType::NAMES[type]}" }
        handle(msg, now)
        return if closed?
      end
    rescue NotificationError => e
      @log.warn("#{tag} protocol error: #{e.message}")
      fail_with(e.code, e.subcode, e.data, e.message)
    end

    # タイマー処理。次に起こすべき時刻を返す
    def tick(now)
      return nil if closed?

      if @hold_deadline && now >= @hold_deadline
        fail_with(ErrCode::HOLD_TIMER, 0, ''.b, 'hold timer expired')
        return nil
      end
      if @keepalive_deadline && now >= @keepalive_deadline
        send_message(Keepalive.new)
        @keepalive_deadline = now + @keepalive_time
      end
      [@hold_deadline, @keepalive_deadline].compact.min
    end

    # TCPが切れた・管理者停止など外部要因での終了
    def close(reason, notify: nil)
      return if closed?

      send_message(Notification.new(*notify)) if notify
      finish(reason)
    end

    def send_update(update)
      send_message(update, four_octet: @four_octet)
    end

    def send_message(msg, four_octet: nil)
      bytes = msg.is_a?(Update) ? msg.encode(four_octet: four_octet.nil? ? @four_octet : four_octet) : msg.encode
      @log.debug { "#{tag} --> #{MsgType::NAMES[msg.type]}" }
      @transport.write(bytes)
    end

    def tag
      "[#{peer.address} #{direction}]"
    end

    private

    def handle(msg, now)
      case msg
      when Open then handle_open(msg, now)
      when Keepalive then handle_keepalive(now)
      when Update then handle_update(msg, now)
      when Notification then handle_notification(msg)
      when RouteRefresh then handle_route_refresh(msg, now)
      end
    end

    def handle_open(open, now)
      return fsm_error unless @state == :open_sent

      validate_open(open)
      @remote_open = open
      @four_octet = !open.four_octet_as.nil?
      @hold_time = [open.hold_time, peer.hold_time].min
      @keepalive_time = @hold_time.zero? ? nil : @hold_time / 3.0
      @state = :open_confirm
      send_message(Keepalive.new)
      @hold_deadline = @hold_time.zero? ? nil : now + @hold_time
      @keepalive_deadline = @keepalive_time && now + @keepalive_time
      @log.info("#{tag} OPEN received: AS#{open.asn} id=#{open.bgp_id} hold=#{@hold_time}")
      @listener.on_open_received(self)
    end

    def validate_open(open)
      if open.hold_time == 1 || open.hold_time == 2
        raise NotificationError.new(ErrCode::OPEN, OpenSub::UNACCEPTABLE_HOLD_TIME)
      end
      unless open.asn == peer.remote_as
        raise NotificationError.new(ErrCode::OPEN, OpenSub::BAD_PEER_AS, [open.my_as].pack('n'),
                                    "peer AS #{open.asn} != configured #{peer.remote_as}")
      end
      id = open.bgp_id_int
      if id.zero? || (peer.ibgp? && open.bgp_id == peer.router_id)
        raise NotificationError.new(ErrCode::OPEN, OpenSub::BAD_BGP_IDENTIFIER, ''.b, "bad BGP id #{open.bgp_id}")
      end
    end

    def handle_keepalive(now)
      case @state
      when :open_confirm
        @state = :established
        @established_at = now
        reset_hold(now)
        @log.info("#{tag} session ESTABLISHED")
        @listener.on_established(self)
      when :established
        reset_hold(now)
      else
        fsm_error
      end
    end

    def handle_update(update, now)
      return fsm_error unless established?

      reset_hold(now)
      if update.attribute_error
        @log.warn("#{tag} UPDATE treat-as-withdraw: #{update.attribute_error.message}")
      end
      @listener.on_update(self, update)
    end

    def handle_route_refresh(rr, now)
      return fsm_error unless established?

      reset_hold(now)
      @listener.on_route_refresh(self, rr)
    end

    def handle_notification(msg)
      @log.warn("#{tag} NOTIFICATION received: #{msg}")
      finish("notification received #{msg}")
    end

    def reset_hold(now)
      @hold_deadline = now + @hold_time if @hold_time&.positive?
    end

    def fsm_error
      fail_with(ErrCode::FSM, 0, ''.b, "unexpected message in #{@state}")
    end

    def fail_with(code, subcode, data, reason)
      send_message(Notification.new(code, subcode, data))
      finish(reason)
    end

    def finish(reason)
      was = @state
      @state = :idle
      @close_reason = reason
      @hold_deadline = @keepalive_deadline = nil
      @transport.close
      @log.info("#{tag} session closed (was #{was}): #{reason}")
      @listener.on_session_down(self, reason, was)
    end
  end
end
