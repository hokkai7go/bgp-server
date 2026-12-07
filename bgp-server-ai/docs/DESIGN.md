# 設計メモ

## 全体の形

```
bin/bgpd ── Config.load ── Speaker (IO.selectのイベントループ, 単一スレッド)
                              ├─ listener / 能動接続(connect_nonblock)
                              ├─ Peer (設定されたネイバー。Idle/Connect/Active を表す)
                              │    └─ Session ×1〜2 (TCP接続ごとのFSM。OpenSent以降)
                              │         └─ Connection (送信バッファ付きソケット)
                              ├─ Rib (Adj-RIB-In と Loc-RIB、Decision)
                              └─ 制御ソケット (UNIXドメイン)
```

| ファイル | 役割 |
|---|---|
| `lib/bgp/constants.rb` | メッセージ種別、エラーコード、属性番号など RFC の数字 |
| `lib/bgp/prefix.rb` | IPv4 プレフィックスと NLRI の符号化 |
| `lib/bgp/attributes.rb` | パス属性の符号化と復号、属性エラーの分類 |
| `lib/bgp/message.rb` | 各メッセージと、TCPストリームからの切り出し(Framer) |
| `lib/bgp/session.rb` | 接続1本ぶんのFSMとタイマー |
| `lib/bgp/peer.rb` | ネイバー設定と、ピア単位の状態 |
| `lib/bgp/rib.rb` | 経路の保持とベストパス選択 |
| `lib/bgp/speaker.rb` | イベントループ、接続管理、受信・送信ポリシー、表示 |

## 判断したこと

**スレッドを使わずに IO.select で回す。** 元実装は Hold Timer と Keepalive Timer をそれぞれ Thread で持っていて、タイマーのリセットをスレッドの作り直しで表現していました。これだと止め忘れや競合が起きやすいので、タイマーは「次に起きるべき時刻(単調時計)」として持ち、イベントループが select のタイムアウトに使う形にしています。

**FSM はソケットに触らない。** `Session` は `transport#write` と `transport#close` だけを使い、時刻は引数で受け取ります。これで `test/test_session.rb` のように、ソケットも sleep もなしでタイマー切れや状態遷移を試せます。

**FSM は「接続ごと」に持つ。** RFC 4271 の FSM はピアに1つですが、衝突検出(6.8)の間は2本の接続が同時に存在します。そこで OpenSent 以降は接続ごとの `Session`、Idle / Connect / Active はピアの `Peer#state` として分けました。衝突は OPEN を受けた時点で、もう一方が OpenConfirm なら BGP ID を比べて片方を Cease(サブコード7)で閉じます。

**エラーの扱いは2種類に分けた。** 構造が壊れていて以降のバイト列を信用できないもの(ヘッダ不正、属性リストのはみ出し、NLRIの長さ不正)は `NotificationError` で切断。属性の中身だけがおかしいもの(ORIGINの値、必須属性の欠落、AS_PATHの不正)は `AttributeError` にして、RFC 7606 の treat-as-withdraw でその UPDATE の経路だけを取り消します。

**送信は Adj-RIB-Out との差分。** ピアごとに「最後に送った属性のバイト列」を持ち、ベストパスが変わったプレフィックスだけを見直して、変化があったものだけ送ります。

## 割り切ったところ

- 衝突検出は、もう一方が OpenSent の段階では判断せず、後から OPEN が届いた側で決着させる
- `received_prefixes` の計算や接続の検索は線形探索。数ピア・数千経路なら問題ないが、フルルート規模では作り直しが要る
- 2オクテットASのピアに対しては、65535を超えるASを AS_TRANS に置き換えるだけで AS4_PATH を付けない
- IGP コスト(NEXT_HOP までの距離)は見ていない。FIB と連携していないので NEXT_HOP の到達性も確かめていない
