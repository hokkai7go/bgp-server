# 段階1: bgpd と FRR で eBGP を1本張る

```
  [bgpd]  eth1 10.0.12.1/30 ---- 10.0.12.2/30 eth1  [frr]
  AS65001                                           AS65002
```

ゴールは、両側で状態が Established になること。OPEN の中身と FSM の遷移は、pcap とログを見て予想と比べる(結果は `docs/interop-notes.md` の実験ログへ)。

コマンドは、どれもミニPCの `bgp-server-ai/` で実行する。

## 1. 準備(初回だけ)

```sh
docker build -t bgpd-ruby:lab interop/images/bgpd
mkdir -p captures
```

## 2. ラボを立てる

```sh
sudo containerlab deploy -t interop/lab1/lab1.clab.yml
```

FRR はすぐに 10.0.12.1 へ接続しにいくが、bgpd はまだ起動していないので失敗し続ける。

## 3. キャプチャを始める(別ターミナル)

OPEN を取り逃さないよう、bgpd を起動する前に始める。

```sh
sudo ip netns exec clab-lab1-frr tcpdump -i eth1 -U -w captures/$(date +%F)-lab1.pcap tcp port 179
```

Mac で直接見るなら、Mac 側で次を実行する。

```sh
ssh bgplab "sudo ip netns exec clab-lab1-frr tcpdump -i eth1 -U -w - tcp port 179" | wireshark -k -i -
```

## 4. bgpd を起動する(別ターミナル)

```sh
docker exec -it clab-lab1-bgpd ruby bin/bgpd interop/lab1/bgpd.yml
```

止めるときは Ctrl-C。FRR 側のログは `docker logs -f clab-lab1-frr` で見られる。

## 5. 状態を確かめる

```sh
# FRR 側
docker exec clab-lab1-frr vtysh -c 'show bgp summary'
docker exec clab-lab1-frr vtysh -c 'show bgp neighbors 10.0.12.1'

# bgpd 側
docker exec clab-lab1-bgpd ruby bin/bgpctl -s /tmp/bgpd.sock show neighbors
```

## 6. 片付ける

```sh
sudo containerlab destroy -t interop/lab1/lab1.clab.yml
```

## うまくいかないとき

- `image bgpd-ruby:lab not found`: 手順1のビルドを済ませていない
- つながらない: まずリンクを確かめる。`docker exec clab-lab1-bgpd ping -c1 10.0.12.2`、`docker exec clab-lab1-bgpd ip addr show eth1`
- bgpd 側の eth1 にアドレスがない: `exec` の `ip addr add` が失敗している。`sudo containerlab deploy` の出力を確かめる
- `bgpd.yml` や `frr.conf` を変えたあと: bgpd は Ctrl-C して起動し直す。FRR は `sudo containerlab deploy -t ... --reconfigure` で作り直す

## 試してみる条件の例

1回に1つだけ変えて、何が起きるかを先に予想してから試す。

- bgpd と FRR で Hold Time を違う値にする(`bgpd.yml` の `hold_time`、FRR の `neighbor 10.0.12.1 timers <keepalive> <hold>`)
- FRR 側の `remote-as` をわざと間違える
- bgpd を Ctrl-C で止めたとき、FRR の状態がどう変わるか
- FRR に `neighbor 10.0.12.1 passive` を入れて、FRR からは接続しないようにする
