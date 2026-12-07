# bgp-server-ai

[hokkai7go/bgp-server](https://github.com/hokkai7go/bgp-server) と同じ題材(RubyでBGP-4スピーカーを書く)を、AI主導で一気に書いたらどうなるかを試した版です。標準ライブラリだけで動き、gemは使っていません。

## できること

- BGP-4 のメッセージ(OPEN / UPDATE / NOTIFICATION / KEEPALIVE / ROUTE-REFRESH)の符号化と復号
- Capabilities: 4オクテットAS (RFC 6793)、マルチプロトコル IPv4 unicast の広告、Route Refresh (RFC 2918)
- パス属性: ORIGIN, AS_PATH(AS_SET含む), NEXT_HOP, MED, LOCAL_PREF, ATOMIC_AGGREGATE, AGGREGATOR, COMMUNITIES。未知の optional transitive 属性は Partial ビットを立てて透過
- FSM (RFC 4271 8章): Idle / Connect / Active / OpenSent / OpenConfirm / Established、Hold Timer と Keepalive Timer の交渉、ConnectRetry にジッタ
- 接続衝突の検出と解決 (RFC 4271 6.8)。両側が能動接続しても1本に収束する
- エラー処理: ヘッダ・OPENのエラーは NOTIFICATION を送って切断、UPDATEの属性エラーは RFC 7606 の treat-as-withdraw
- ベストパス選択: ローカル経路 → LOCAL_PREF → AS_PATH長 → ORIGIN → MED(同じ隣接ASのみ) → eBGP優先 → BGP ID → ピアアドレス
- 広告: eBGPではAS_PATHに自ASを足しNEXT_HOPを自分に、iBGPではそのまま。iBGPで学んだ経路は別のiBGPピアへ流さない。NO_EXPORT / NO_ADVERTISE を守る
- Adj-RIB-Out との差分だけを送る、同じ属性の経路は1つのUPDATEにまとめる(4096バイト上限で分割)、End-of-RIB
- 制御ソケット経由で `show neighbors` / `show rib [detail]` / `announce` / `withdraw`

`show rib detail` では、負けた経路が決定プロセスのどの段で負けたかを表示します。RFCを読みながら挙動を確かめる用途を意識しています。

## 使い方

```sh
rake test                          # 単体テストと、localhost上で複数ノードを張る統合テスト
bin/bgpd config/example.yml        # 179番で待つにはroot権限が要る
bin/bgpctl -s /tmp/bgpd.sock show neighbors
bin/bgpctl -s /tmp/bgpd.sock show rib detail
bin/bgpctl -s /tmp/bgpd.sock announce 10.9.0.0/24
```

`127.0.0.1`、`127.0.0.2`… と別のループバックアドレスに1ノードずつ割り当てれば、1台で何ノードでも立てられます。設定例は `config/example.yml` を見てください。

```
BGP table, local router ID 10.0.0.3, local AS 65003

   Network              Next Hop         MED    LocPrf From             Path
 *> 10.1.0.0/24          127.0.0.1               100    127.0.0.1        65001 i
 *  10.1.0.0/24          127.0.0.2               100    127.0.0.2        65002 65001 i
      127.0.0.2 lost to 127.0.0.1 at step: as_path_length
```

## やっていないこと

IPv6 や VPN などの MP-BGP NLRI、AS4_PATH / AS4_AGGREGATOR の生成と合成、ルートマップなどのポリシー、カーネルの経路表(FIB)への反映、Graceful Restart、TCP-MD5 / TCP-AO / GTSM、Add-Path、ルートリフレクタ、コンフェデレーション、経路ダンピングは入っていません。他実装(FRR、GoBGP、BIRD、Junos など)との相互接続も未確認です。詳しくは `docs/DESIGN.md` と `docs/HANDOFF.md` に書きました。

## ドキュメント

- `docs/DESIGN.md`: 構成と設計判断
- `docs/COMPARISON.md`: 元の bgp-server との比較
- `docs/HANDOFF.md`: Claude Code に移って続けるときの手順と残タスク
- `CLAUDE.md`: Claude Code が最初に読む指示
