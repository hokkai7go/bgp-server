# Claude Code への引き継ぎ

## なぜ移ったほうがいいか

ここから先の作業の中心は「他の実装と本当に話せるか」の確認で、これはこのチャットの作業環境ではできません。外向きの通信が制限されていて、FRR や GoBGP をインストールしたり、179番で待ち受けたり、手元のラボ機器(EX4300 や RTX)とつないだりできないためです。Claude Code なら手元のマシンや検証用のサーバーで、コードを直す・相手を立てる・パケットを見る、を繰り返せます。既存リポジトリへのブランチ作成や PR もそのまま回せます。

## 始め方

```sh
# 既存リポジトリに別ブランチとして入れる場合
cd ~/src/bgp-server
git switch -c ai-rewrite
# 受け取った bgp-server-ai の中身を置く(元のファイルは消すか old/ へ)
claude
```

最初の指示はたとえば次のようにします。

> CLAUDE.md と docs/HANDOFF.md を読んで、rake test が通ることを確認してから、残タスクの1番(FRRとの相互接続試験)を進めて。

Ruby 4.0 の CI(元リポジトリの `.github/workflows/ruby.yml`)でも動くかを最初に確かめてください。このチャットでは Ruby 3.3.6 でしか試していません。

## 残タスク(優先順)

1. **相互接続試験。** FRR と GoBGP を Docker で立て、eBGP / iBGP の両方で経路を交換する。`tcpdump -w` で取って Wireshark で OPEN の capability と UPDATE の属性を確認する。統合テストとして `test/interop/` に置き、CI では Docker があるときだけ実行する
2. **AS4_PATH / AS4_AGGREGATOR (RFC 6793)。** 2オクテットASのピアとの往復で AS 番号が失われないようにする
3. **MP-BGP で IPv6 unicast (RFC 4760 / RFC 2545)。** MP_REACH_NLRI / MP_UNREACH_NLRI。`Prefix` を IPv6 に広げる
4. **ポリシー。** 受信・送信のフィルタ(プレフィックスリスト、AS_PATH の正規表現、LOCAL_PREF / MED / コミュニティの書き換え)を設定で書けるようにする
5. **FIB への反映。** Linux の netlink で経路を入れる。自作OS構想の eBPF 連携はこの先
6. **Graceful Restart (RFC 4724) と BFD 連携**
7. **規模対応。** フルルート(約100万経路)を受けたときのメモリと CPU。`received_prefixes` の線形計算や `Hash` 構造を見直す
8. 制御ソケットの JSON 出力(Prometheus exporter や自作SREエージェントから読む用)

## 気をつけること

- テストは `127.0.0.0/8` の別アドレスを使います。macOS では `127.0.0.2` 以降がデフォルトで使えないので、`sudo ifconfig lo0 alias 127.0.0.2` などが要ります
- 統合テストは乱数のポートを使います。まれに衝突したら再実行してください
- 179番を使うときは root 権限か `setcap cap_net_bind_service` が要ります
