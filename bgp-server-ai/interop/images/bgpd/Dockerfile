# containerlab で bgpd を動かすためのイメージ。
# bgp-server-ai のコードはイメージに入れず、/work にマウントして使う(手元で直したらすぐ試せるように)。
FROM ruby:4.0-slim

# ruby:slim には ip コマンドがないので、アドレス設定と疎通確認に使うものだけ足す
RUN apt-get update \
 && apt-get install -y --no-install-recommends iproute2 iputils-ping procps \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /work
