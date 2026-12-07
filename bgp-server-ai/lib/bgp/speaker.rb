# frozen_string_literal: true

require 'socket'
require 'ipaddr'
require 'logger'
require 'set'

module BGP
  # BGPスピーカー本体。IO.select による単一スレッドのイベントループで、
  # listen・能動接続・全セッション・タイマー・RIB・経路広告・制御ソケットを回す。
  class Speaker
    attr_reader :local_as, :router_id, :peers, :rib, :logger, :listen_port

    def initialize(config, logger: nil)
      @config = config
      @local_as = Integer(config.fetch(:local_as))
      @router_id = IPAddr.new(config.fetch(:router_id)).to_s
      @router_id_int = IPAddr.new(@router_id).to_i
      @listen_address = config.dig(:listen, :address) || '0.0.0.0'
      @listen_port = config.dig(:listen, :port) || 179
      @default_local_pref = config[:default_local_pref] || 100
      @control_path = config[:control_socket]
      @logger = logger || Logger.new($stderr, progname: "bgpd[AS#{@local_as}]", level: config[:log_level] || :info)

      @rib = Rib.new
      @peers = (config[:neighbors] || []).map { |n| build_peer(n) }
      @peers_by_addr = @peers.to_h { |p| [p.address, p] }
      @connections = []           # BGPセッションの載ったConnection
      @pending_connects = {}      # Socket => Peer
      @control_clients = {}       # UNIXSocket => 受信バッファ
      @dirty = Set.new            # 広告を見直すべきPrefix
      @stop = false
      @started_at = clock

      (config[:networks] || []).each { |n| originate(Prefix.parse(n)) }
    end

    # ------------------------------------------------------------------
    # ライフサイクル
    # ------------------------------------------------------------------
    def start
      @listener = Socket.new(:INET, :STREAM)
      @listener.setsockopt(Socket::SOL_SOCKET, Socket::SO_REUSEADDR, true)
      @listener.bind(Socket.sockaddr_in(@listen_port, @listen_address))
      @listener.listen(64)
      @listen_port = @listener.local_address.ip_port
      if @control_path
        File.unlink(@control_path) if File.socket?(@control_path)
        @control = UNIXServer.new(@control_path)
      end
      now = clock
      @peers.each { |p| p.next_connect_at = now unless p.passive }
      @logger.info("listening on #{@listen_address}:#{@listen_port}, router-id #{@router_id}, AS#{@local_as}")
      self
    end

    def run
      start unless @listener
      run_once until @stop
      shutdown
    end

    def run_in_thread
      start
      Thread.new do
        Thread.current.report_on_exception = true
        run
      end
    end

    def stop
      @stop = true
    end

    def shutdown
      @connections.each do |c|
        c.session&.close('administrative shutdown', notify: [ErrCode::CEASE, CeaseSub::ADMIN_SHUTDOWN])
      end
      @connections.each(&:flush)
      @connections.each(&:hard_close)
      @connections.clear
      @pending_connects.each_key { |s| s.close unless s.closed? }
      @pending_connects.clear
      @control_clients.each_key { |s| s.close unless s.closed? }
      @listener&.close
      if @control
        @control.close
        File.unlink(@control_path) if File.socket?(@control_path)
      end
      @logger.info('stopped')
    end

    # ローカル経路の生成 (network文)
    def originate(prefix, communities: [])
      attrs = PathAttributes.new(origin: Origin::IGP, as_path: [], next_hop: '0.0.0.0',
                                 local_pref: @default_local_pref, communities: communities)
      mark(prefix) if @rib.update(Route.new(prefix: prefix, attributes: attrs, peer: nil,
                                            peer_bgp_id: @router_id_int, received_at: clock))
    end

    def withdraw_local(prefix)
      mark(prefix) if @rib.withdraw(prefix, nil)
    end

    # ------------------------------------------------------------------
    # イベントループ1周
    # ------------------------------------------------------------------
    def run_once(max_wait = 0.2)
      now = clock
      wake = now + max_wait
      @connections.each do |c|
        t = c.session.tick(now)
        wake = t if t && t < wake
      end
      @peers.each { |p| maybe_connect(p, now) }
      @peers.each { |p| wake = p.next_connect_at if !p.passive && p.sessions.empty? && !p.connecting && p.next_connect_at > now && p.next_connect_at < wake }
      flush_exports
      flush_and_reap

      readers = [@listener, @control].compact + @connections.map(&:io) + @control_clients.keys
      writers = @connections.select(&:want_write?).map(&:io) + @pending_connects.keys
      timeout = [[wake - clock, 0].max, max_wait].min
      r, w, = IO.select(readers, writers, nil, timeout)
      now = clock

      (w || []).each do |io|
        if (peer = @pending_connects[io])
          finish_connect(io, peer, now)
        end
      end
      (r || []).each do |io|
        if io.equal?(@listener) then accept(now)
        elsif io.equal?(@control) then accept_control
        elsif @control_clients.key?(io) then read_control(io)
        elsif (conn = @connections.find { |c| c.io.equal?(io) }) then read_conn(conn, now)
        end
      end
      expire_pending_connects(now)
      flush_exports
      flush_and_reap
    end

    # ------------------------------------------------------------------
    # Sessionからのコールバック
    # ------------------------------------------------------------------
    def on_open_received(session)
      peer = session.peer
      others = peer.sessions.reject { |s| s.equal?(session) || s.closed? }
      others.each do |other|
        if other.established?
          session.close('collision with established session', notify: [ErrCode::CEASE, CeaseSub::COLLISION])
          return
        end
        next unless other.state == :open_confirm

        # RFC 4271 6.8: 自分のBGP IDが小さければ、自分から張った接続を閉じる
        loser_dir = @router_id_int < session.remote_open.bgp_id_int ? :out : :in
        loser = [session, other].find { |s| s.direction == loser_dir }
        @logger.info("#{session.tag} connection collision, closing #{loser_dir} connection")
        loser.close('connection collision', notify: [ErrCode::CEASE, CeaseSub::COLLISION])
        return if loser.equal?(session)
      end
    end

    def on_established(session)
      peer = session.peer
      peer.sessions.each do |s|
        next if s.equal?(session) || s.closed?

        s.close('collision resolved', notify: [ErrCode::CEASE, CeaseSub::COLLISION])
      end
      abort_connect(peer)
      peer.established_session = session
      peer.uptime_since = clock
      peer.last_error = nil
      peer.adj_rib_out.clear
      send_full_table(peer)
    end

    def on_update(session, update)
      peer = session.peer
      update.withdrawn.each { |p| mark(p) if @rib.withdraw(p, peer) }
      if update.end_of_rib?
        @logger.info("#{session.tag} End-of-RIB received")
        return
      end
      return if update.nlri.empty?

      attrs = update.attributes
      reject = import_reject_reason(peer, attrs)
      if reject
        @logger.info("#{session.tag} ignoring #{update.nlri.size} prefix(es): #{reject}")
        update.nlri.each { |p| mark(p) if @rib.withdraw(p, peer) }
      else
        attrs.local_pref = @default_local_pref if peer.ebgp? || attrs.local_pref.nil?
        bgp_id = session.remote_open.bgp_id_int
        now = clock
        update.nlri.each do |p|
          route = Route.new(prefix: p, attributes: attrs, peer: peer, peer_bgp_id: bgp_id, received_at: now)
          mark(p) if @rib.update(route)
        end
      end
      peer.received_prefixes = @rib.count_from(peer)
    end

    def on_route_refresh(session, _rr)
      @logger.info("#{session.tag} ROUTE-REFRESH received, resending table")
      session.peer.adj_rib_out.clear
      send_full_table(session.peer)
    end

    def on_session_down(session, reason, _was_state)
      peer = session.peer
      peer.sessions.delete(session)
      if peer.established_session.equal?(session)
        peer.established_session = nil
        peer.uptime_since = nil
        peer.flaps += 1
        peer.adj_rib_out.clear
        @rib.remove_peer(peer).each { |p| mark(p) }
        peer.received_prefixes = 0
      end
      peer.last_error = reason
      schedule_reconnect(peer) if peer.sessions.empty?
    end

    # ------------------------------------------------------------------
    # 表示 (制御ソケットとテストから使う)
    # ------------------------------------------------------------------
    def neighbor_summary
      lines = [format('%-16s %-8s %-13s %-10s %-6s %s', 'Neighbor', 'AS', 'State', 'Up/Down', 'PfxRcd', 'Last error')]
      @peers.each do |p|
        up = p.uptime_since ? format_duration(clock - p.uptime_since) : 'never'
        lines << format('%-16s %-8d %-13s %-10s %-6d %s', p.address, p.remote_as, p.state, up,
                        p.received_prefixes, p.last_error.to_s)
      end
      lines.join("\n")
    end

    def rib_table(detail: false)
      lines = ["BGP table, local router ID #{@router_id}, local AS #{@local_as}",
               'Status: * valid, > best   Origin: i IGP, e EGP, ? incomplete', '',
               format('   %-20s %-16s %-6s %-6s %-16s %s', 'Network', 'Next Hop', 'MED', 'LocPrf', 'From', 'Path')]
      @rib.all_paths.each do |prefix, paths|
        best = @rib.best(prefix)
        paths.each do |r|
          a = r.attributes
          path = [a.as_path_string, Origin::NAMES[a.origin]].reject(&:empty?).join(' ')
          lines << format(' %s %-20s %-16s %-6s %-6s %-16s %s', r.equal?(best) ? '*>' : '* ', prefix.to_s,
                          a.next_hop, a.med || '', a.local_pref || '', r.source, path)
          if detail && !a.communities.empty?
            lines << "      communities: #{a.community_strings.join(' ')}"
          end
        end
        next unless detail && paths.size > 1

        paths.drop(1).each do |r|
          _, step = Decision.compare(best, r)
          lines << "      #{r.source} lost to #{best.source} at step: #{step}"
        end
      end
      lines.join("\n")
    end

    def peer(address) = @peers_by_addr[IPAddr.new(address).to_s]

    private

    def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def build_peer(n)
      Peer.new(address: n.fetch(:address), remote_as: Integer(n.fetch(:remote_as)), local_as: @local_as,
               router_id: @router_id, port: n[:port] || 179,
               hold_time: n[:hold_time] || @config[:hold_time] || 90,
               connect_retry_time: n[:connect_retry_time] || @config[:connect_retry_time] || 30,
               passive: n[:passive] || false, description: n[:description])
    end

    def mark(prefix) = @dirty << prefix

    # ---------------- 受信側ポリシー ----------------
    def import_reject_reason(peer, attrs)
      return nil unless peer.ebgp?
      return "AS loop (own AS #{@local_as} in path #{attrs.as_path_string})" if attrs.include_as?(@local_as)
      # RFC 4271 6.3: eBGPでは先頭ASがピアのASであること (RFC 7606 では treat-as-withdraw)
      return "first AS #{attrs.neighbor_as.inspect} is not peer AS #{peer.remote_as}" unless attrs.neighbor_as == peer.remote_as

      nil
    end

    # ---------------- 送信側ポリシー ----------------
    def export_attributes(route, peer, session)
      return nil if route.nil?
      return nil if route.peer.equal?(peer)
      return nil if route.ibgp? && peer.ibgp? # iBGPスプリットホライズン
      return nil if route.attributes.communities.include?(Community::NO_ADVERTISE)
      return nil if peer.ebgp? && route.attributes.communities.include?(Community::NO_EXPORT)

      a = route.attributes.dup
      if peer.ebgp?
        return nil if a.include_as?(peer.remote_as) # 相手で必ずループ判定される経路は送らない

        a.prepend_as(@local_as)
        a.next_hop = session.local_address
        a.local_pref = nil
        a.med = nil
      else
        a.local_pref ||= @default_local_pref
        a.next_hop = session.local_address if route.local?
      end
      a
    end

    def send_full_table(peer)
      session = peer.established_session
      sync_prefixes(peer, session, @rib.best_routes.keys)
      session.send_update(Update.new) # End-of-RIB
    end

    def flush_exports
      return if @dirty.empty?

      prefixes = @dirty.to_a
      @dirty.clear
      @peers.each do |peer|
        sync_prefixes(peer, peer.established_session, prefixes) if peer.established?
      end
    end

    # Adj-RIB-Out と見比べて、差分だけUPDATEにして送る
    def sync_prefixes(peer, session, prefixes)
      announce = Hash.new { |h, k| h[k] = [] } # encoded attrs => [[attrs, prefix]...]
      withdraw = []
      prefixes.each do |prefix|
        attrs = export_attributes(@rib.best(prefix), peer, session)
        if attrs
          enc = attrs.encode(four_octet: session.four_octet)
          next if peer.adj_rib_out[prefix] == enc

          peer.adj_rib_out[prefix] = enc
          announce[enc] << [attrs, prefix]
        elsif peer.adj_rib_out.delete(prefix)
          withdraw << prefix
        end
      end
      build_updates(withdraw, announce, session.four_octet).each { |u| session.send_update(u) }
    end

    def build_updates(withdraw, announce, four_octet)
      updates = []
      room = MAX_MSG_LEN - HEADER_LEN - 4
      slice_by_size(withdraw.sort, room).each { |chunk| updates << Update.new(withdrawn: chunk) }
      announce.each_value do |items|
        attrs = items.first[0]
        attr_len = attrs.encode(four_octet: four_octet).bytesize
        slice_by_size(items.map(&:last).sort, room - attr_len).each do |chunk|
          updates << Update.new(attributes: attrs, nlri: chunk)
        end
      end
      updates
    end

    # 1メッセージ4096バイトに収まるようにプレフィックスを分割する
    def slice_by_size(prefixes, limit)
      chunks = [[]]
      size = 0
      prefixes.each do |prefix|
        if size + prefix.encoded_size > limit && !chunks.last.empty?
          chunks << []
          size = 0
        end
        chunks.last << prefix
        size += prefix.encoded_size
      end
      chunks.reject(&:empty?)
    end

    # ---------------- 接続管理 ----------------
    def maybe_connect(peer, now)
      return if peer.passive || peer.connecting || !peer.sessions.empty?
      return if now < peer.next_connect_at

      sock = Socket.new(:INET, :STREAM)
      sock.setsockopt(Socket::SOL_SOCKET, Socket::SO_REUSEADDR, true)
      sock.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, true)
      sock.bind(Socket.sockaddr_in(0, @listen_address)) unless @listen_address == '0.0.0.0'
      result = sock.connect_nonblock(Socket.sockaddr_in(peer.port, peer.address), exception: false)
      peer.connecting = [sock, now + [peer.connect_retry_time, 5].max]
      @pending_connects[sock] = peer
      finish_connect(sock, peer, now) if result == 0
    rescue SystemCallError => e
      sock&.close
      peer.connecting = nil
      @pending_connects.delete(sock)
      peer.last_error = "connect: #{e.message}"
      schedule_reconnect(peer)
    end

    def finish_connect(sock, peer, now)
      @pending_connects.delete(sock)
      peer.connecting = nil
      err = sock.getsockopt(Socket::SOL_SOCKET, Socket::SO_ERROR).int
      unless err.zero?
        sock.close
        peer.last_error = "connect: #{SystemCallError.new(err).message}"
        @logger.debug("[#{peer.address}] #{peer.last_error}")
        schedule_reconnect(peer)
        return
      end
      if peer.established?
        sock.close
        return
      end
      @logger.info("[#{peer.address} out] TCP connected")
      new_session(peer, sock, :out, now)
    end

    def expire_pending_connects(now)
      @pending_connects.dup.each do |sock, peer|
        next unless now >= peer.connecting[1]

        sock.close
        @pending_connects.delete(sock)
        peer.connecting = nil
        peer.last_error = 'connect: timeout'
        schedule_reconnect(peer)
      end
    end

    def abort_connect(peer)
      return unless peer.connecting

      sock = peer.connecting[0]
      @pending_connects.delete(sock)
      sock.close unless sock.closed?
      peer.connecting = nil
    end

    def schedule_reconnect(peer)
      return if peer.passive

      # RFC 4271 10: ConnectRetryTimer に 0.75〜1.0 倍のジッタ
      peer.next_connect_at = clock + (peer.connect_retry_time * rand(0.75..1.0))
    end

    def accept(now)
      sock, = @listener.accept_nonblock(exception: false)
      return if sock == :wait_readable || sock.nil?

      remote = sock.remote_address.ip_address
      peer = @peers_by_addr[remote]
      if peer.nil?
        @logger.warn("rejecting connection from unconfigured address #{remote}")
        sock.close
      elsif peer.established?
        @logger.info("[#{remote} in] rejecting: session already established")
        sock.close
      else
        @logger.info("[#{remote} in] TCP accepted")
        sock.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, true)
        new_session(peer, sock, :in, now)
      end
    end

    def new_session(peer, sock, direction, now)
      conn = Connection.new(sock)
      @connections << conn
      session = Session.new(peer: peer, transport: conn, direction: direction,
                            local_address: sock.local_address.ip_address, now: now,
                            listener: self, logger: @logger)
      conn.session = session
      peer.sessions << session
    end

    def read_conn(conn, now)
      data = conn.read_nonblock
      return if data == :wait_readable

      if data.nil?
        conn.session.close('TCP connection closed by peer')
        conn.hard_close
      else
        conn.session.receive(data, now)
      end
    end

    def flush_and_reap
      @connections.each(&:flush)
      done, @connections = @connections.partition(&:finished?)
      done.each(&:hard_close)
    end

    # ---------------- 制御ソケット ----------------
    def accept_control
      sock = @control.accept_nonblock(exception: false)
      @control_clients[sock] = +'' unless sock == :wait_readable
    end

    def read_control(sock)
      data = sock.read_nonblock(4096, exception: false)
      return if data == :wait_readable

      if data.nil?
        @control_clients.delete(sock)
        sock.close
        return
      end
      buf = @control_clients[sock] << data
      return unless buf.include?("\n")

      reply = control_command(buf.lines.first.strip)
      begin
        sock.write(reply + "\n")
      rescue IOError, SystemCallError
        nil
      end
      @control_clients.delete(sock)
      sock.close
    end

    def control_command(line)
      case line
      when 'show neighbors', 'show neighbor', 'neighbors' then neighbor_summary
      when 'show rib', 'rib' then rib_table
      when 'show rib detail', 'rib detail' then rib_table(detail: true)
      when /\Aannounce (\S+)\z/
        originate(Prefix.parse($1))
        "announced #{$1}"
      when /\Awithdraw (\S+)\z/
        withdraw_local(Prefix.parse($1))
        "withdrawn #{$1}"
      else 'commands: show neighbors | show rib | show rib detail | announce <prefix> | withdraw <prefix>'
      end
    rescue ArgumentError, IPAddr::Error => e
      "error: #{e.message}"
    end

    def format_duration(sec)
      sec = sec.to_i
      format('%02d:%02d:%02d', sec / 3600, (sec % 3600) / 60, sec % 60)
    end
  end
end
