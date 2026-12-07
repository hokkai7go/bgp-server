# frozen_string_literal: true

module BGP
  # Adj-RIB-In に入る1経路。peer が nil ならローカル生成経路
  Route = Struct.new(:prefix, :attributes, :peer, :peer_bgp_id, :received_at, keyword_init: true) do
    def local? = peer.nil?
    def ebgp? = !local? && peer.ebgp?
    def ibgp? = !local? && peer.ibgp?
    def source = local? ? 'local' : peer.address
  end

  # ベストパス選択 (RFC 4271 9.1.2.2 + 一般的な実装の慣習)
  module Decision
    STEPS = %i[local_origin local_pref as_path_length origin med ebgp_over_ibgp router_id peer_address].freeze

    # a が b より良ければ負、悪ければ正。理由のステップ名も返す
    def self.compare(a, b)
      STEPS.each do |step|
        r = send(step, a, b)
        return [r, step] unless r.zero?
      end
      [0, nil]
    end

    def self.best(routes)
      routes.min { |a, b| compare(a, b).first }
    end

    def self.local_origin(a, b)
      (a.local? ? 0 : 1) <=> (b.local? ? 0 : 1)
    end

    def self.local_pref(a, b)
      (b.attributes.local_pref || 100) <=> (a.attributes.local_pref || 100)
    end

    def self.as_path_length(a, b)
      a.attributes.as_path_length <=> b.attributes.as_path_length
    end

    def self.origin(a, b)
      a.attributes.origin.to_i <=> b.attributes.origin.to_i
    end

    # MEDは隣接ASが同じ経路同士でだけ比べる。MEDなしは0扱い
    def self.med(a, b)
      return 0 unless a.attributes.neighbor_as && a.attributes.neighbor_as == b.attributes.neighbor_as

      a.attributes.med.to_i <=> b.attributes.med.to_i
    end

    def self.ebgp_over_ibgp(a, b)
      (a.ebgp? ? 0 : 1) <=> (b.ebgp? ? 0 : 1)
    end

    def self.router_id(a, b)
      a.peer_bgp_id.to_i <=> b.peer_bgp_id.to_i
    end

    def self.peer_address(a, b)
      (a.local? ? 0 : a.peer.address_int) <=> (b.local? ? 0 : b.peer.address_int)
    end
  end

  # Adj-RIB-In(ピアごとに受けた経路) と Loc-RIB(ベストパス) をまとめて持つ
  class Rib
    def initialize
      @adj_in = Hash.new { |h, k| h[k] = {} } # Prefix => { source_key => Route }
      @best = {}                              # Prefix => Route
    end

    # 経路を入れてベストパスを選び直す。ベストが変わったらtrue
    def update(route)
      @adj_in[route.prefix][key(route.peer)] = route
      recompute(route.prefix)
    end

    def withdraw(prefix, peer)
      paths = @adj_in.fetch(prefix, nil)
      return false unless paths&.delete(key(peer))

      @adj_in.delete(prefix) if paths.empty?
      recompute(prefix)
    end

    # ピアのセッションが落ちたとき。ベストが変わったプレフィックスを返す
    def remove_peer(peer)
      k = key(peer)
      affected = @adj_in.select { |_, paths| paths.key?(k) }.keys
      affected.select do |prefix|
        @adj_in[prefix].delete(k)
        @adj_in.delete(prefix) if @adj_in[prefix].empty?
        recompute(prefix)
      end
    end

    def best(prefix) = @best[prefix]
    def best_routes = @best.sort_by { |p, _| p }.to_h
    def paths(prefix) = @adj_in.fetch(prefix, {}).values

    def all_paths
      @adj_in.keys.sort.to_h { |p| [p, sorted_paths(p)] }
    end

    def sorted_paths(prefix)
      paths(prefix).sort { |a, b| Decision.compare(a, b).first }
    end

    def count_from(peer)
      k = key(peer)
      @adj_in.count { |_, paths| paths.key?(k) }
    end

    private

    def key(peer) = peer ? peer.address : :local

    def recompute(prefix)
      old = @best[prefix]
      new_best = Decision.best(paths(prefix))
      if new_best
        @best[prefix] = new_best
      else
        @best.delete(prefix)
      end
      !old.equal?(new_best)
    end
  end
end
