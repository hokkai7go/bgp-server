# frozen_string_literal: true

require 'ipaddr'

module BGP
  # 設定されたネイバー1つぶん。RFC 4271 の Idle/Connect/Active は、ここで表す
  class Peer
    attr_reader :address, :port, :remote_as, :local_as, :router_id, :hold_time,
                :connect_retry_time, :passive, :description, :sessions, :adj_rib_out
    attr_writer :passive, :connect_retry_time # 運用中の設定変更・テスト用
    attr_accessor :connecting, :next_connect_at, :established_session, :last_error,
                  :received_prefixes, :uptime_since, :flaps

    def initialize(address:, remote_as:, local_as:, router_id:, port: 179, hold_time: 90,
                   connect_retry_time: 30, passive: false, description: nil)
      @address = IPAddr.new(address).to_s
      @port = port
      @remote_as = remote_as
      @local_as = local_as
      @router_id = router_id
      @hold_time = hold_time
      @connect_retry_time = connect_retry_time
      @passive = passive
      @description = description
      @sessions = []
      @connecting = nil
      @next_connect_at = 0
      @adj_rib_out = {} # Prefix => encoded attributes (広告済みの内容)
      @received_prefixes = 0
      @flaps = 0
    end

    def ebgp? = remote_as != local_as
    def ibgp? = !ebgp?

    def address_int = IPAddr.new(address).to_i

    def established? = !established_session.nil?

    # show neighbor 用の状態名 (RFC 4271 8.2.2 の名前)
    def state
      return :established if established?

      states = sessions.map(&:state)
      return :open_confirm if states.include?(:open_confirm)
      return :open_sent if states.include?(:open_sent)
      return :connect if connecting

      passive || next_connect_at.positive? ? :active : :idle
    end

    def remote_bgp_id_int
      established_session&.remote_open&.bgp_id_int || 0
    end
  end
end
