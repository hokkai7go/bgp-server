# 相互接続試験ノート

bgp-server-ai を土台にして、FRR・GoBGP・実機と経路を交換しながら BGP を理解するための作業ノートです。進め方の決まりと、ミニPCの準備手順と、実験ごとの記録をここにまとめます。

## 進め方の決まり

- 実験の前に、RFC の該当する章を読み、何が起きるかを予想して書く。そのあと実際の結果を書いて比べる。予想が外れたところが学ぶポイント
- 不具合を見つけたら、まず自分で直す。詰まったときだけ AI 版の該当箇所を見るか、Claude Code に聞く
- 1回の実験で変える条件は1つだけにする
- pcap は `captures/` に、日付と実験番号を付けて保存する(リポジトリには入れない)

## 1. ミニPCの準備

ミニPCには Linux を直接入れます。Mac の Docker は VM の中で動くので、179番ポートの権限、ループバックのエイリアス、パケットキャプチャで手間がかかります。Linux なら、こうした手間がなくなるうえに、あとで FIB への反映(netlink)や実機との物理接続まで同じマシンで進められます。

以下は、x86_64 のミニPCに Ubuntu Server 24.04 LTS を入れる前提で書いています。違う構成にしたら、ここを書き換えてください。

### 1.1 ハードウェアと OS

- [ ] BIOS で「電源が戻ったら自動で起動」を有効にし、スリープを切る
- [x] Ubuntu Server 24.04 LTS を最小構成で入れる。インストール時に OpenSSH server を選ぶ
- [ ] 管理用の NIC に固定 IP を振る(netplan)。ホスト名を決める(例: `bgplab`)
- [x] Mac の `~/.ssh/config` に登録して、鍵認証で入れるようにする。パスワード認証は切る
- [x] NIC が1つしかなければ、実機をつなぐ用に USB NIC を1つ用意する(段階6で使う)

```sh
sudo apt update && sudo apt full-upgrade -y
sudo apt install -y git build-essential iproute2 tcpdump tshark curl jq
```

途中で「Should non-superusers be able to capture packets?」と聞かれたら yes を選びます。そのあと `sudo usermod -aG wireshark $USER` で自分を `wireshark` グループに入れて、ログインし直します。これで tshark と dumpcap は sudo なしで使えます。ただし、containerlab のノードの namespace に入るときは、これまでどおり sudo が要ります。選び直すときは `sudo dpkg-reconfigure wireshark-common` を使います。

### 1.2 Docker と containerlab

ルーターを何台も並べて線でつなぐには containerlab が便利です。トポロジーを YAML 1枚で書けて、`deploy` と `destroy` で何度でも作り直せます。

```sh
# Docker Engine(公式リポジトリから。Ubuntu の docker.io パッケージは古いことがある)
# 手順: https://docs.docker.com/engine/install/ubuntu/
sudo usermod -aG docker $USER   # 入り直すと sudo なしで docker を使える

# containerlab
bash -c "$(curl -sL https://get.containerlab.dev)"
containerlab version
```

使うイメージを先に取ってきます。タグは、その時点の安定版に固定して、ここに書き残します。

```sh
docker pull quay.io/frrouting/frr:10.7.1
docker pull ruby:4.0-slim            # bgpd を動かす用。CI と同じ Ruby 4.0
```

GoBGP は公式の Docker イメージがないので、[リリース](https://github.com/osrg/gobgp/releases)のバイナリを `debian:stable-slim` に入れた小さなイメージを自分で作ります(段階3で用意)。

| 項目 | 使うもの | バージョン |
|---|---|---|
| OS | Ubuntu Server 24.04 LTS | |
| Docker Engine | | |
| containerlab | | |
| FRR | quay.io/frrouting/frr | 10.7.1(2026-12-15 時点の最新リリース) |
| GoBGP | 自作イメージ | |
| Ruby | ruby:4.0-slim / mise | |

### 1.3 Ruby(ホストで `rake test` を回す用)

CI(`.github/workflows/ruby.yml`)が Ruby 4.0 なので、ホストでもそれに合わせます。Ubuntu の apt の Ruby は古いので、mise で入れます。

```sh
curl https://mise.run | sh
echo 'eval "$(~/.local/bin/mise activate bash)"' >> ~/.bashrc && exec bash
mise use -g ruby@4.0
ruby -v
```

### 1.4 リポジトリと開発環境

```sh
git clone git@github.com:hokkai7go/bgp-server.git ~/src/bgp-server
cd ~/src/bgp-server
git switch ai-rewrite      # bgp-server-ai を入れたブランチ
cd bgp-server-ai && rake test
```

- 手元の Mac からは VS Code の Remote-SSH で開き、Claude Code もミニPC側で動かす
- Linux なら `127.0.0.2` 以降をそのまま使えるので、統合テストの前に `ifconfig lo0 alias` は要らない

### 1.5 パケットを Mac の Wireshark で見る

containerlab はノードごとに network namespace を作ります。そのため、コンテナに tcpdump を入れなくても、ホストから中のパケットを取れます。

```sh
# ファイルに保存する
sudo ip netns exec clab-<ラボ名>-<ノード名> tcpdump -i eth1 -w captures/$(date +%F)-exp1.pcap tcp port 179

# Mac から、ミニPC上のパケットをリアルタイムで Wireshark に流す
ssh bgplab "sudo ip netns exec clab-bgp1-frr tcpdump -i eth1 -U -w - tcp port 179" | wireshark -k -i -
```

(リアルタイムで見る方法は、ミニPC側で `tcpdump` をパスワードなしの sudo で実行できるようにしておく必要があります)

### 1.6 準備ができたかの確認

- [ ] `rake test` が Ruby 4.0 で通る
- [ ] `containerlab deploy` で FRR を1台立てて、`docker exec -it clab-...-frr vtysh` に入れる
- [ ] ホストから namespace 経由で tcpdump を取れる
- [ ] Mac の Wireshark で、その pcap を開ける

## 2. 試験の段階

| # | 実験 | 先に読む RFC | 観察すること |
|---|---|---|---|
| 1 | bgpd と FRR で eBGP を1本張る | 4271 §4.2, §8 / 5492 | OPEN の capability、Hold Time の交渉、FSM の遷移 |
| 2 | 経路を双方向に広告する | 4271 §4.3, §5 | FRR の `show bgp ipv4 unicast` と bgpd の `show rib detail` の違い。NEXT_HOP と AS_PATH がどう書き換わるか |
| 3 | GoBGP を足して3ノードにし、iBGP も入れる | 4271 §9.1 | ベストパス選択。iBGP で学んだ経路を別の iBGP ピアへ流さない規則 |
| 4 | 障害を起こす | 4271 §6, §6.8 / 7606 | `docker pause` で Hold Timer を切らす、片側を kill する、両側から同時に接続する(衝突検出)、2オクテットASのピアとつなぐ(→ 残タスク2 の AS4_PATH につながる) |
| 5 | 1〜4 を `test/interop/` で自動化する | - | CI では Docker があるときだけ実行する |
| 6 | 実機(EX4300 / RTX)とつなぐ | - | ベンダー実装ごとの癖 |

### 段階1のトポロジー(叩き台、まだ動かしていない)

`interop/lab1/` に置く想定です。

```
  [bgpd]  eth1 10.0.12.1/30 ---- 10.0.12.2/30 eth1  [frr]
  AS65001                                           AS65002
```

```yaml
# interop/lab1/lab1.clab.yml
name: bgp1
topology:
  nodes:
    bgpd:
      kind: linux
      image: ruby:4.0-slim
      binds:
        - ../..:/work               # bgp-server-ai をマウント
      cmd: sleep infinity           # bgpd は手で起動して、ログを見ながら進める
      exec:
        - ip addr add 10.0.12.1/30 dev eth1   # ruby:slim に iproute2 がなければイメージを作る
    frr:
      kind: linux
      image: quay.io/frrouting/frr:10.7.1
      binds:
        - frr/daemons:/etc/frr/daemons      # bgpd=yes にする
        - frr/frr.conf:/etc/frr/frr.conf
  links:
    - endpoints: ["bgpd:eth1", "frr:eth1"]
```

bgpd の設定は `config/example.yml` をもとに、`listen.port: 179`、neighbor を `10.0.12.2` / `remote_as: 65002` にします。FRR の 8.x 以降は、eBGP ピアにポリシーがないと経路を送受信しない(`bgp ebgp-requires-policy`)ので、最初は `no bgp ebgp-requires-policy` を入れるか、route-map を書きます。これも観察対象です。

### 段階6:実機との接続

- ミニPCの2つ目の NIC(USB NIC)を実機の物理ポートにつなぐ
- containerlab では `macvlan:enp2s0` のようなエンドポイントで、bgpd のコンテナを物理 NIC に直接出せる。VLAN を分けるなら、ミニPC側でサブインターフェースを作る
- 実機の設定(Junos / RTX のコンフィグ)も、このノートに貼っておく

## 3. 実験ログ

1回の実験ごとに、次の形で下に追記します。

```markdown
### YYYY-MM-DD 段階N-M: 実験の名前

- 構成: (トポロジー、相手の実装とバージョン)
- 読んだ RFC: (章番号)
- 予想:
- 実際: (ログ、vtysh の出力、pcap のファイル名)
- 違い・わかったこと: (RFC のどこを読み違えていたか)
- 直したこと: (コミット、または残タスクへ)
```

<!-- ここから下に追記 -->
