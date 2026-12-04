#!/usr/bin/env bash
# Docker なしでローカルに KRaft 単一ノードのブローカーを起動する (verify-lab-kafka 用)。
# このセッションで実際にこの方式で 7ケースすべて CONFIRMED を確認した。
#
#   ./scripts/verify/kafka-local.sh start   # ダウンロード(初回のみ) + 起動
#   ./scripts/verify/kafka-local.sh stop
set -euo pipefail
KDIR="${KAFKA_DIR:-$HOME/.cache/kafka-lab}"
VER=3.9.1
LOGDIR="$KDIR/kraft-logs"

start(){
  if [ ! -x "$KDIR/kafka/bin/kafka-server-start.sh" ]; then
    mkdir -p "$KDIR"; cd "$KDIR"
    echo "Kafka $VER ダウンロード中..."
    curl -sSL -o kafka.tgz "https://archive.apache.org/dist/kafka/$VER/kafka_2.13-$VER.tgz"
    tar xzf kafka.tgz && mv "kafka_2.13-$VER" kafka && rm kafka.tgz
  fi
  cd "$KDIR/kafka"
  if [ ! -f "$LOGDIR/meta.properties" ]; then
    cat > config/kraft/lab.properties <<CONF
node.id=1
process.roles=broker,controller
listeners=PLAINTEXT://localhost:9092,CONTROLLER://localhost:9093
advertised.listeners=PLAINTEXT://localhost:9092
controller.quorum.voters=1@localhost:9093
controller.listener.names=CONTROLLER
inter.broker.listener.name=PLAINTEXT
listener.security.protocol.map=CONTROLLER:PLAINTEXT,PLAINTEXT:PLAINTEXT
offsets.topic.replication.factor=1
transaction.state.log.replication.factor=1
transaction.state.log.min.isr=1
group.initial.rebalance.delay.ms=0
log.dirs=$LOGDIR
CONF
    bin/kafka-storage.sh format -t "$(bin/kafka-storage.sh random-uuid | tail -1)" -c config/kraft/lab.properties
  fi
  nohup bin/kafka-server-start.sh config/kraft/lab.properties > "$KDIR/broker.log" 2>&1 &
  echo $! > "$KDIR/kafka.pid"
  for i in $(seq 1 30); do
    bin/kafka-topics.sh --bootstrap-server localhost:9092 --list >/dev/null 2>&1 && { echo "ブローカー起動 (localhost:9092)"; return; }
    sleep 1
  done
  echo "起動失敗 — $KDIR/broker.log を確認"; exit 1
}

stop(){ [ -f "$KDIR/kafka.pid" ] && kill "$(cat "$KDIR/kafka.pid")" 2>/dev/null && rm -f "$KDIR/kafka.pid" && echo "停止した" || echo "起動していない"; }

case "${1:-start}" in start) start;; stop) stop;; *) echo "usage: $0 start|stop"; exit 1;; esac
