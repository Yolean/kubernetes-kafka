#!/usr/bin/env bash
# Runs the brokers' generated configuration in Docker: three combined broker and controller
# containers, each started the way the StatefulSet starts a pod. init.sh from
# ../10broker-config.yml runs first, as the init container, with the same mounts, and the
# broker sources its output. The certificate is laid out as cert-manager and the kubelet would.
#
# Modes, each a new cluster:
#  - plaintext: the default, PLAINTEXT on 9092 for clients, INTERNAL and CONTROLLER PLAINTEXT
#  - sasl-plaintext: ../../client-sasl without ../../tls, as on a cluster without cert-manager,
#    and ../../prometheus where the agent's download fails
#  - sasl-ssl: ../../client-sasl, ../../tls with its tls-reload container, ../../prometheus,
#    and PLAINTEXT_LISTENER=false
#  - plaintext-to-tls: the default, then all brokers stopped and started again on the same
#    data with ../../tls and without ../../client-sasl, as a running cluster would switch
# Before the modes it checks what the components render, and runs init.sh's and the agent's
# scripts alone for their failure cases.
# The SASL modes also run the StandardAuthorizer, with the super users these listeners need.
#
# Needs docker, and kubectl or kustomize to render the components. Mounts no local paths,
# so it works with a remote DOCKER_HOST.
# Usage: listeners-docker.sh [MODE...], default all
set -eo pipefail
cd "$(dirname "$0")"
ROOT=$(cd ../.. && pwd)

IMAGE=$(sed -n 's/^ *image: \(apache\/kafka:.*\)$/\1/p' "$ROOT/kafka/50kafka.yml" | head -n 1)
PREFIX=kafka-listeners-test
NET=$PREFIX
# The pods' namespace, in their FQDNs and the certificate's names
NS=kafka-test
DOMAIN=kafka.$NS.svc.cluster.local
BOOTSTRAP_HOST=bootstrap.$NS.svc.cluster.local
# As this base names the voters, and by the FQDN that the certificate covers
SHORT_VOTERS=0@kafka-0.kafka:9093,1@kafka-1.kafka:9093,2@kafka-2.kafka:9093
FQDN_VOTERS=0@kafka-0.$DOMAIN:9093,1@kafka-1.$DOMAIN:9093,2@kafka-2.$DOMAIN:9093
MODES=${*:-plaintext sasl-plaintext sasl-ssl plaintext-to-tls}
WORK=$(mktemp -d "${TMPDIR:-/tmp}/$PREFIX.XXXXXX")

FAILED=0
pass() { echo "  ok: $*"; }
fail() { echo "  FAILED: $*"; FAILED=$((FAILED + 1)); }
step() { echo; echo "== $MODE: $*"; }
# Tool output without the JVM's warnings, indented
indent() { { grep -v WARN || true; } | sed 's/^/  /'; }

cleanup() {
  docker ps -aq --filter "name=^$PREFIX-" | xargs -r docker rm -f >/dev/null
  docker volume ls -q --filter "name=^$PREFIX-" | xargs -r docker volume rm >/dev/null
  docker network rm $NET >/dev/null 2>&1 || true
}
trap 'cleanup; rm -rf "$WORK"' EXIT

# A file under data: in a ConfigMap manifest, as the kubelet mounts it
configmap_file() {
  awk -v key="  $2: |-" '
    $0 == key { found = 1; next }
    found && /^ {0,3}[^ ]/ { exit }
    found { sub(/^    /, ""); print }
  ' "$1"
}

# A volume with the files of a local directory, readable by the image's user
volume_from() {
  docker volume create "$PREFIX-$1" >/dev/null
  tar -C "$2" -c . | docker run --rm -i -u 0 -v "$PREFIX-$1":/v --entrypoint sh "$IMAGE" -c 'tar -x -C /v && chmod -R a+rX /v'
}
# An emptyDir: a volume the image's user may write
volume_empty() {
  docker volume create "$PREFIX-$1" >/dev/null
  docker run --rm -u 0 -v "$PREFIX-$1":/v --entrypoint chown "$IMAGE" 1000:1000 /v
}

# What cert-manager issues for a CA Issuer, with additionalOutputFormats CombinedPEM and
# encoding PKCS8, into a volume laid out as the kubelet mounts a Secret: the keys are links
# into ..data, which a renewal replaces in one rename. Prints the certificate's serial.
# Usage: issue VOLUME CA_NAME
issue() {
  docker run --rm -i -u 0 -v "$PREFIX-$1":/tls -w /tls --entrypoint bash "$IMAGE" -s "$2" "*.$DOMAIN" "$BOOTSTRAP_HOST" <<'EOF'
set -eo pipefail
CA_NAME=$1
mkdir -p /tls/.ca
[ -f .ca/ca.key ] || openssl req -x509 -newkey rsa:2048 -nodes -keyout .ca/ca.key -out .ca/ca.crt -days 3650 -subj "/CN=$CA_NAME" 2>/dev/null
NEW=..$(date +%s%N)
mkdir "$NEW"
openssl req -newkey rsa:2048 -nodes -keyout "$NEW/tls.key" -out "$NEW/tls.csr" -subj /CN=kafka-broker 2>/dev/null
printf 'subjectAltName=DNS:%s,DNS:%s\nextendedKeyUsage=serverAuth,clientAuth\nkeyUsage=digitalSignature,keyEncipherment\n' "$2" "$3" > "$NEW/ext.cnf"
openssl x509 -req -in "$NEW/tls.csr" -CA .ca/ca.crt -CAkey .ca/ca.key -set_serial "0x$(openssl rand -hex 8)" -days 90 -extfile "$NEW/ext.cnf" -out "$NEW/leaf.crt" 2>/dev/null
grep -q 'BEGIN PRIVATE KEY' "$NEW/tls.key"
cat "$NEW/leaf.crt" .ca/ca.crt > "$NEW/tls.crt"
cp .ca/ca.crt "$NEW/ca.crt"
cat "$NEW/tls.key" "$NEW/tls.crt" > "$NEW/tls-combined.pem"
rm "$NEW/tls.csr" "$NEW/ext.cnf" "$NEW/leaf.crt"
chmod -R a+rX "$NEW"
ln -s "$NEW" ..data_tmp
mv -T ..data_tmp ..data
for f in ca.crt tls.crt tls.key tls-combined.pem; do [ -L $f ] || ln -s ..data/$f $f; done
openssl x509 -in "$NEW/tls.crt" -noout -serial | cut -d= -f2
EOF
}

# The serial of the certificate a listener serves, as seen from the client container
served() {
  docker exec $PREFIX-client bash -c "openssl s_client -connect $1 -servername ${1%:*} -cert /tls/tls.crt -key /tls/tls.key -CAfile /tls/ca.crt </dev/null 2>/dev/null | openssl x509 -noout -serial | cut -d= -f2"
}

# Ports a container listens on, from /proc as the image has no netstat
listening() {
  docker exec "$1" bash -c 'for a in $(awk "NR>1 && \$4==\"0A\" {print \$2}" /proc/net/tcp /proc/net/tcp6); do echo $((16#${a##*:})); done | sort -un | tr "\n" " "'
}

# A Kafka CLI tool in the client container
tool() {
  docker exec $PREFIX-client timeout 90 /opt/kafka/bin/"$@"
}
# A Kafka CLI tool in a broker container, over INTERNAL, as the README's admin commands.
# Usage: admin [-i] TOOL ARGS...; -i passes stdin to the tool.
admin() {
  local -a stdin=()
  if [ "$1" = -i ]; then stdin=(-i); shift; fi
  local tool=$1
  shift
  docker exec "${stdin[@]}" $PREFIX-kafka-0 bash -c "/opt/kafka/bin/$tool --bootstrap-server \$(cat /etc/kafka/pod/internal-bootstrap) --command-config /etc/kafka/pod/internal-client.properties \"\$@\"" -- "$@"
}

wait_for_log() {
  local container=$1 pattern=$2 seconds=${3:-120}
  for _ in $(seq "$seconds"); do
    docker logs "$container" 2>&1 | grep -q "$pattern" && return 0
    sleep 1
  done
  return 1
}

# A new network, and the ConfigMaps as volumes
prepare() {
  cleanup
  docker network create $NET >/dev/null
  rm -rf "$WORK/configmap" "$WORK/jmx"
  mkdir -p "$WORK/configmap" "$WORK/jmx"
  for f in init.sh tls-reload.sh server.properties log4j2.yaml; do
    configmap_file "$ROOT/kafka/10broker-config.yml" $f > "$WORK/configmap/$f"
  done
  for f in agent.sh config.yaml; do
    configmap_file "$ROOT/prometheus/jmx-exporter.yaml" $f > "$WORK/jmx/$f"
  done
  volume_from configmap "$WORK/configmap"
  volume_from jmx-config "$WORK/jmx"
}

# Starts the three brokers, as the StatefulSet's pods, with the options in run_mode's locals
start_brokers() {
  local -a tls_mount=()
  if [ $tls = true ]; then
    echo "broker certificate serial: $(issue tls 'test kafka CA')"
    echo "a certificate from another CA: $(issue tls-other 'other CA')"
    tls_mount=(-v $PREFIX-tls:/etc/kafka/tls:ro)
  fi

  step "Init containers and brokers"
  for N in 0 1 2; do
    # kafka-2's hostname -f is outside the certificate, and it advertises a name inside
    local domain=$DOMAIN
    local -a advertise=()
    if [ $advertise_2 = true ] && [ $N = 2 ]; then
      domain=pod.test
      advertise=(-e ADVERTISE_ADDR=kafka-2.$DOMAIN)
    fi
    volume_empty pod-$N
    # The data volumeClaimTemplate, kept when a mode starts the brokers again
    docker volume inspect $PREFIX-data-$N >/dev/null 2>&1 || volume_empty data-$N
    local -a jmx_mount=()
    docker run --rm --name $PREFIX-init-$N --hostname kafka-$N --domainname $domain --network $NET "${advertise[@]}" \
      -e CLIENT_LISTENER=$client_listener -e PLAINTEXT_LISTENER=$plaintext_listener \
      -v $PREFIX-configmap:/etc/kafka-configmap:ro -v $PREFIX-pod-$N:/etc/kafka/pod "${tls_mount[@]}" \
      --entrypoint /bin/bash "$IMAGE" /etc/kafka-configmap/init.sh > "$WORK/init-$N.log"
    if [ $jmx != false ]; then
      volume_empty jmx-agent-$N
      local -a jmx_env=()
      # Refused at once, as where egress is blocked
      [ $jmx = true ] || jmx_env=(-e JMX_EXPORTER_URL=http://127.0.0.1:9/jmx_prometheus_javaagent.jar)
      docker run --rm --name $PREFIX-jmx-$N --network $NET "${jmx_env[@]}" \
        -v $PREFIX-jmx-config:/etc/jmx-exporter:ro -v $PREFIX-jmx-agent-$N:/opt/jmx-exporter -v $PREFIX-pod-$N:/etc/kafka/pod \
        --entrypoint /bin/bash "$IMAGE" /etc/jmx-exporter/agent.sh >> "$WORK/init-$N.log" 2>&1
      jmx_mount=(-v $PREFIX-jmx-config:/etc/jmx-exporter:ro -v $PREFIX-jmx-agent-$N:/opt/jmx-exporter)
    fi
    # As 50kafka.yml, with $voters: this base's, or by the FQDN that the certificate names
    docker run -d --name $PREFIX-kafka-$N --hostname kafka-$N --domainname $domain --network $NET \
      --network-alias kafka-$N.$DOMAIN --network-alias kafka-$N.kafka --network-alias $BOOTSTRAP_HOST \
      -v $PREFIX-data-$N:/var/lib/kafka/data --tmpfs /opt/kafka/config:uid=1000,gid=1000 \
      -v $PREFIX-configmap:/mnt/shared/config:ro -v $PREFIX-pod-$N:/etc/kafka/pod:ro "${tls_mount[@]}" "${jmx_mount[@]}" \
      -e CLUSTER_ID=eAY5rc0mTwiN7okQt3CW3Q -e KAFKA_CONTROLLER_QUORUM_VOTERS=$voters \
      -e KAFKA_DEFAULT_REPLICATION_FACTOR=3 -e KAFKA_MIN_INSYNC_REPLICAS=2 \
      -e KAFKA_OFFSETS_TOPIC_REPLICATION_FACTOR=3 -e KAFKA_TRANSACTION_STATE_LOG_REPLICATION_FACTOR=3 \
      -e KAFKA_TRANSACTION_STATE_LOG_MIN_ISR=2 -e KAFKA_SHARE_COORDINATOR_STATE_TOPIC_REPLICATION_FACTOR=3 \
      -e KAFKA_SHARE_COORDINATOR_STATE_TOPIC_MIN_ISR=2 -e KAFKA_GROUP_INITIAL_REBALANCE_DELAY_MS=0 \
      -e KAFKA_HEAP_OPTS='-Xmx400m -Xms400m' "${authorizer[@]}" \
      --entrypoint /bin/bash "$IMAGE" -ec '. /etc/kafka/pod/env && exec /etc/kafka/docker/run' >/dev/null
    if [ $tls = true ]; then
      # A pod's containers share its network and hostname
      docker run -d --name $PREFIX-reload-$N --network container:$PREFIX-kafka-$N --memory 250m \
        -e RELOAD_INTERVAL_SECONDS=5 -e KAFKA_HEAP_OPTS=-Xmx64m \
        -v $PREFIX-configmap:/etc/kafka-configmap:ro -v $PREFIX-pod-$N:/etc/kafka/pod:ro "${tls_mount[@]}" \
        --entrypoint /bin/bash "$IMAGE" /etc/kafka-configmap/tls-reload.sh >/dev/null
    fi
  done
  sed 's/^/  init.sh kafka-0: /' "$WORK/init-0.log"

  for N in 0 1 2; do
    if wait_for_log $PREFIX-kafka-$N 'Kafka Server started'; then
      pass "kafka-$N started"
    else
      docker logs --tail 30 $PREFIX-kafka-$N
      fail "kafka-$N did not start"
      return 1
    fi
  done
}

run_mode() {
  local voters=$FQDN_VOTERS n isr client_listener=false plaintext_listener=true tls=false jmx=false advertise_2=false
  local -a authorizer=()
  case $MODE in
    plaintext) ;;
    sasl-plaintext)
      client_listener=true jmx=failed-download
      authorizer=(-e KAFKA_AUTHORIZER_CLASS_NAME=org.apache.kafka.metadata.authorizer.StandardAuthorizer -e 'KAFKA_SUPER_USERS=User:ANONYMOUS;User:admin')
      ;;
    plaintext-to-tls) ;;
    sasl-ssl)
      client_listener=true plaintext_listener=false tls=true jmx=true advertise_2=true
      authorizer=(-e KAFKA_AUTHORIZER_CLASS_NAME=org.apache.kafka.metadata.authorizer.StandardAuthorizer -e 'KAFKA_SUPER_USERS=User:CN=kafka-broker;User:admin')
      ;;
    *) echo "Unknown mode $MODE" >&2; exit 1 ;;
  esac

  prepare

  volume_empty tls
  volume_empty tls-other
  docker run -d --name $PREFIX-client --network $NET -e KAFKA_HEAP_OPTS=-Xmx256m \
    -v $PREFIX-tls:/tls:ro -v $PREFIX-tls-other:/tls-other:ro --entrypoint sleep "$IMAGE" infinity >/dev/null

  if [ $MODE = plaintext-to-tls ]; then
    voters=$SHORT_VOTERS
    start_brokers || return 0
    step "Records written with PLAINTEXT everywhere"
    admin kafka-topics.sh --create --topic test.kept --partitions 3 --replication-factor 3 2>&1 | indent
    docker exec $PREFIX-client bash -c "seq 1 5 | /opt/kafka/bin/kafka-console-producer.sh --bootstrap-server $BOOTSTRAP_HOST:9092 --topic test.kept" 2>&1 | indent
    step "All brokers stopped, then started with TLS"
    docker stop -t 60 $PREFIX-kafka-0 $PREFIX-kafka-1 $PREFIX-kafka-2 >/dev/null
    docker rm $PREFIX-kafka-0 $PREFIX-kafka-1 $PREFIX-kafka-2 >/dev/null
    tls=true voters=$FQDN_VOTERS
    # As while clients without authentication still use PLAINTEXT
    authorizer=(-e KAFKA_AUTHORIZER_CLASS_NAME=org.apache.kafka.metadata.authorizer.StandardAuthorizer -e 'KAFKA_SUPER_USERS=User:CN=kafka-broker;User:ANONYMOUS;User:admin')
  fi
  start_brokers || return 0
  if docker logs $PREFIX-kafka-0 2>&1 | grep -q 'SASL is enabled\|SSL is enabled'; then
    fail "the image's configure script saw a listener named SSL or SASL_*"
  fi
  echo "  listener.security.protocol.map: $(docker logs $PREFIX-kafka-0 2>&1 | grep -m1 'listener.security.protocol.map =' | sed 's/.*= //')"
  if [ $advertise_2 = true ]; then
    local fqdn bootstrap
    fqdn=$(docker exec $PREFIX-kafka-2 hostname -f)
    bootstrap=$(docker exec $PREFIX-kafka-2 cat /etc/kafka/pod/internal-bootstrap)
    [ "$bootstrap" = kafka-2.$DOMAIN:9091 ] && [ "$fqdn" != kafka-2.$DOMAIN ] \
      && pass "kafka-2 with ADVERTISE_ADDR: internal-bootstrap $bootstrap, hostname -f $fqdn" \
      || fail "kafka-2 with ADVERTISE_ADDR: internal-bootstrap $bootstrap, hostname -f $fqdn"
  fi

  step "Listening ports"
  local expected="9091 9093"
  [ $plaintext_listener = false ] || expected="$expected 9092"
  [ $client_listener = false ] || expected="$expected 9095"
  [ $jmx != true ] || expected="$expected 5556"
  local ports
  ports=$(listening $PREFIX-kafka-0)
  echo "  kafka-0: $ports"
  for p in $expected; do
    case " $ports " in *" $p "*) pass "listens on $p" ;; *) fail "not listening on $p" ;; esac
  done
  case " $ports " in *" 5555 "*) fail "remote JMX on 5555" ;; esac
  if [ $jmx = failed-download ]; then
    case " $ports " in *" 5556 "*) fail "the agent runs though its download failed" ;; *) pass "no agent on 5556 after the failed download" ;; esac
    grep -q 'No JMX exporter agent: the download of .* failed' "$WORK/init-0.log" && pass "the init container logged the failed download" || fail "no log of the failed download"
  fi
  if [ $plaintext_listener = false ]; then
    case " $ports " in *" 9092 "*) fail "listens on 9092 with PLAINTEXT_LISTENER=false" ;; *) pass "no 9092" ;; esac
  fi

  step "The readiness probe's TCP connect to INTERNAL"
  local before after
  before=$(docker logs $PREFIX-kafka-0 2>&1 | grep -c 'Failed authentication' || true)
  for _ in 1 2 3; do
    docker exec $PREFIX-client bash -c "exec 3<>/dev/tcp/kafka-0.$DOMAIN/9091" && pass "connected to 9091" || fail "no connection to 9091"
  done
  sleep 2
  after=$(docker logs $PREFIX-kafka-0 2>&1 | grep -c 'Failed authentication' || true)
  [ "$before" = "$after" ] && pass "no failed authentication logged" || fail "$((after - before)) failed authentications logged for TCP connects"

  step "Admin over INTERNAL from inside a broker, replication over INTERNAL"
  admin kafka-topics.sh --create --topic test.replicated --partitions 3 --replication-factor 3 2>&1 | indent
  for _ in $(seq 30); do
    isr=$(admin kafka-topics.sh --describe --topic test.replicated 2>/dev/null | grep -o 'Isr: [0-9,]*' | tr '\n' ' ' || true)
    [ "$(echo "$isr" | grep -o 'Isr: [0-9],[0-9],[0-9]' | wc -l)" = 3 ] && break
    sleep 1
  done
  [ "$(echo "$isr" | grep -o 'Isr: [0-9],[0-9],[0-9]' | wc -l)" = 3 ] && pass "all replicas in sync: $isr" || fail "replicas not in sync: $isr"
  admin kafka-metadata-quorum.sh describe --status > "$WORK/quorum.txt" 2>&1 \
    && pass "quorum over INTERNAL: $(grep -E 'CurrentVoters' "$WORK/quorum.txt" | tr -s ' ' | cut -c1-120)" \
    || { cat "$WORK/quorum.txt"; fail "kafka-metadata-quorum.sh over INTERNAL"; }
  docker exec $PREFIX-kafka-0 bash -c "/opt/kafka/bin/kafka-metadata-quorum.sh --bootstrap-controller kafka-0.$DOMAIN:9093 --command-config /etc/kafka/pod/internal-client.properties describe --status" > "$WORK/quorum.txt" 2>&1 \
    && pass "quorum over CONTROLLER with internal-client.properties" \
    || { cat "$WORK/quorum.txt"; fail "kafka-metadata-quorum.sh over CONTROLLER"; }

  if [ $MODE = plaintext-to-tls ]; then
    step "Records written before the switch"
    n=$(docker exec $PREFIX-kafka-0 bash -c "/opt/kafka/bin/kafka-console-consumer.sh --bootstrap-server \$(cat /etc/kafka/pod/internal-bootstrap) --command-config /etc/kafka/pod/internal-client.properties --topic test.kept --from-beginning --max-messages 5 --timeout-ms 30000" 2>/dev/null | grep -cx '[0-9]*' || true)
    [ "$n" = 5 ] && pass "consumed the 5 records over INTERNAL with TLS" || fail "consumed $n of the 5 records"
    isr=$(admin kafka-topics.sh --describe --topic test.kept 2>/dev/null | grep -o 'Isr: [0-9,]*' | tr '\n' ' ' || true)
    [ "$(echo "$isr" | grep -o 'Isr: [0-9],[0-9],[0-9]' | wc -l)" = 3 ] && pass "all replicas in sync: $isr" || fail "replicas: $isr"
  fi

  if [ $plaintext_listener = true ]; then
    step "PLAINTEXT on 9092"
    docker exec $PREFIX-client bash -c "seq 1 5 | /opt/kafka/bin/kafka-console-producer.sh --bootstrap-server $BOOTSTRAP_HOST:9092 --topic test.replicated" 2>&1 | indent
    n=$(tool kafka-console-consumer.sh --bootstrap-server $BOOTSTRAP_HOST:9092 --topic test.replicated --from-beginning --max-messages 5 --timeout-ms 30000 2>/dev/null | grep -cx '[0-9]*' || true)
    [ "$n" = 5 ] && pass "produced and consumed 5" || fail "consumed $n of 5"
  fi

  if [ $client_listener = true ]; then
    local protocol=SASL_PLAINTEXT
    [ $tls = false ] || protocol=SASL_SSL
    step "CLIENT on 9095 as $protocol, SCRAM-SHA-512"
    admin kafka-configs.sh --alter --add-config 'SCRAM-SHA-512=[iterations=8192,password=app-secret]' --entity-type users --entity-name app | indent
    admin kafka-topics.sh --create --topic test.app --partitions 3 --replication-factor 3 2>&1 | indent
    admin kafka-acls.sh --add --allow-principal User:app --operation Read --operation Write --operation Describe --topic test.app >/dev/null
    admin kafka-acls.sh --add --allow-principal User:app --operation Read --resource-pattern-type prefixed --group test.app >/dev/null
    client_config() {
      echo "security.protocol=$protocol"
      echo "sasl.mechanism=SCRAM-SHA-512"
      echo "sasl.jaas.config=org.apache.kafka.common.security.scram.ScramLoginModule required username=\"app\" password=\"$1\";"
      if [ $tls = true ]; then
        echo "ssl.truststore.type=PEM"
        echo "ssl.truststore.location=/tls/ca.crt"
      fi
    }
    client_config app-secret | docker exec -i $PREFIX-client sh -c 'cat > /tmp/app.properties'
    client_config wrong | docker exec -i $PREFIX-client sh -c 'cat > /tmp/wrong.properties'
    docker exec $PREFIX-client bash -c "seq 1 10 | /opt/kafka/bin/kafka-console-producer.sh --bootstrap-server $BOOTSTRAP_HOST:9095 --command-config /tmp/app.properties --topic test.app" 2>&1 | indent
    n=$(tool kafka-console-consumer.sh --bootstrap-server $BOOTSTRAP_HOST:9095 --command-config /tmp/app.properties --group test.app.1 --topic test.app --from-beginning --max-messages 10 --timeout-ms 30000 2>/dev/null | grep -cx '[0-9]*' || true)
    [ "$n" = 10 ] && pass "app produced and consumed 10 through $BOOTSTRAP_HOST:9095" || fail "app consumed $n of 10"
    if tool kafka-topics.sh --bootstrap-server $BOOTSTRAP_HOST:9095 --command-config /tmp/wrong.properties --list > "$WORK/wrong.txt" 2>&1; then
      fail "a wrong password was accepted"
    else
      grep -q 'SaslAuthenticationException\|Authentication failed' "$WORK/wrong.txt" && pass "a wrong password is refused" || { tail -3 "$WORK/wrong.txt"; fail "a wrong password: unexpected error"; }
    fi
    tool kafka-console-consumer.sh --bootstrap-server $BOOTSTRAP_HOST:9095 --command-config /tmp/app.properties --group test.app.2 --topic test.replicated --from-beginning --max-messages 1 --timeout-ms 10000 > "$WORK/denied.txt" 2>&1 || true
    grep -q 'Not authorized to access topics\|TopicAuthorizationException' "$WORK/denied.txt" && pass "a topic without a grant is refused" || { tail -3 "$WORK/denied.txt"; fail "a topic without a grant"; }
  fi

  if [ $tls = true ]; then
    step "Mutual TLS on INTERNAL and CONTROLLER"
    docker exec -i $PREFIX-client sh -c 'cat > /tmp/no-cert.properties' <<EOF
security.protocol=SSL
ssl.truststore.type=PEM
ssl.truststore.location=/tls/ca.crt
EOF
    docker exec -i $PREFIX-client sh -c 'cat > /tmp/other-ca.properties' <<EOF
security.protocol=SSL
ssl.keystore.type=PEM
ssl.keystore.location=/tls-other/tls-combined.pem
ssl.truststore.type=PEM
ssl.truststore.location=/tls/ca.crt
EOF
    docker exec -i $PREFIX-client sh -c 'cat > /tmp/broker-cert.properties' <<EOF
security.protocol=SSL
ssl.keystore.type=PEM
ssl.keystore.location=/tls/tls-combined.pem
ssl.truststore.type=PEM
ssl.truststore.location=/tls/ca.crt
EOF
    local name
    for name in no-cert other-ca broker-cert; do
      local r9091=refused r9093=refused
      # Refused means refused by the TLS handshake, not any failure
      tool kafka-broker-api-versions.sh --bootstrap-server kafka-1.$DOMAIN:9091 --command-config /tmp/$name.properties > "$WORK/$name-9091.txt" 2>&1 && r9091=accepted \
        || grep -q 'SslAuthenticationException\|SSL handshake failed' "$WORK/$name-9091.txt" || r9091=failed
      tool kafka-metadata-quorum.sh --bootstrap-controller kafka-1.$DOMAIN:9093 --command-config /tmp/$name.properties describe --status > "$WORK/$name-9093.txt" 2>&1 && r9093=accepted \
        || grep -q 'SslAuthenticationException\|SSL handshake failed' "$WORK/$name-9093.txt" || r9093=failed
      local want=refused
      [ $name != broker-cert ] || want=accepted
      [ $r9091 = $want ] && pass "INTERNAL, $name: $r9091" || { tail -2 "$WORK/$name-9091.txt"; fail "INTERNAL, $name: $r9091"; }
      [ $r9093 = $want ] && pass "CONTROLLER, $name: $r9093" || { tail -2 "$WORK/$name-9093.txt"; fail "CONTROLLER, $name: $r9093"; }
    done
    grep -h -o -m1 'SslAuthenticationException[^.]*\|SSL handshake failed' "$WORK"/no-cert-909?.txt | sort -u | sed 's/^/  refused with: /' || true

    step "Certificate renewal and the tls-reload containers"
    for N in 0 1 2; do
      wait_for_log $PREFIX-reload-$N 'Reloaded' 120 && pass "kafka-$N tls-reload: $(docker logs $PREFIX-reload-$N 2>&1 | grep -m1 Reloaded | cut -c1-140)" || { docker logs --tail 20 $PREFIX-reload-$N; fail "kafka-$N tls-reload made no initial reload"; }
    done
    local old new tls_ports="9091 9093"
    [ $client_listener = false ] || tls_ports="9095 $tls_ports"
    local keystores
    keystores=$(docker exec $PREFIX-kafka-0 cat /etc/kafka/pod/keystores | cut -d. -f3 | tr '\n' ' ')
    if [ $client_listener = true ]; then
      [ "$keystores" = "client internal controller " ] && pass "reloads client, internal, controller" || fail "reloads $keystores"
    else
      [ "$keystores" = "internal controller " ] && pass "reloads internal, controller: no CLIENT without client-sasl" || fail "reloads $keystores"
    fi
    old=$(served kafka-0.$DOMAIN:9091)
    echo "  serving $old on 9091, $(served kafka-0.$DOMAIN:9093) on 9093"
    new=$(issue tls 'test kafka CA')
    echo "  renewed: $new"
    for N in 0 1 2; do
      for _ in $(seq 60); do
        [ "$(docker logs $PREFIX-reload-$N 2>&1 | grep -c Reloaded)" -ge 2 ] && break
        sleep 1
      done
    done
    local port
    for N in 0 1 2; do
      for port in $tls_ports; do
        local s
        # The broker applies the AlterConfigs when it reads it from the metadata log, a moment
        # after the request returns
        for _ in $(seq 30); do
          s=$(served kafka-$N.$DOMAIN:$port)
          [ "$s" != "$new" ] || break
          sleep 1
        done
        [ "$s" = "$new" ] && pass "kafka-$N:$port serves the renewed certificate" || fail "kafka-$N:$port serves $s, not the renewed $new"
      done
    done
    for N in 0 1 2; do
      [ "$(docker inspect -f '{{.State.Running}} {{.State.OOMKilled}} {{.RestartCount}}' $PREFIX-reload-$N)" = "true false 0" ] \
        && pass "kafka-$N tls-reload running within 250Mi" || fail "kafka-$N tls-reload: $(docker inspect -f '{{.State.Status}} OOMKilled={{.State.OOMKilled}}' $PREFIX-reload-$N)"
    done
    admin kafka-configs.sh --describe --entity-type brokers --entity-name 0 2>/dev/null | tr ' ' '\n' | grep '^listener.name.*keystore.location' | sed 's/^/  dynamic config: /' || true
    if [ $client_listener = true ]; then
      docker exec $PREFIX-client bash -c "seq 11 15 | /opt/kafka/bin/kafka-console-producer.sh --bootstrap-server $BOOTSTRAP_HOST:9095 --command-config /tmp/app.properties --topic test.app" 2>&1 | indent
      n=$(tool kafka-console-consumer.sh --bootstrap-server $BOOTSTRAP_HOST:9095 --command-config /tmp/app.properties --group test.app.3 --topic test.app --from-beginning --max-messages 15 --timeout-ms 30000 2>/dev/null | grep -cx '[0-9]*' || true)
      [ "$n" = 15 ] && pass "produced and consumed after the renewal" || fail "consumed $n of 15 after the renewal"
    fi
    # Admin tools and brokers in new connections, with the renewed certificate on both sides
    admin kafka-topics.sh --create --topic test.renewed --partitions 3 --replication-factor 3 2>&1 | indent
    admin -i kafka-console-producer.sh --topic test.renewed <<< "$(seq 1 5)" 2>&1 | indent
    n=$(admin kafka-console-consumer.sh --topic test.renewed --group test.renewed --from-beginning --max-messages 5 --timeout-ms 30000 2>/dev/null | grep -cx '[0-9]*' || true)
    [ "$n" = 5 ] && pass "produced and consumed over INTERNAL after the renewal" || fail "consumed $n of 5 over INTERNAL after the renewal"
    # A broker that starts again connects to the quorum and the leaders anew, and is out of the
    # ISR, from its controlled shutdown, until it has fetched from them
    docker restart -t 60 $PREFIX-kafka-1 >/dev/null
    local started=1 rejoined=false
    for _ in $(seq 120); do
      started=$(docker logs $PREFIX-kafka-1 2>&1 | grep -c 'Kafka Server started' || true)
      [ "$started" -ge 2 ] && break
      sleep 1
    done
    if [ "$started" -ge 2 ]; then
      for _ in $(seq 60); do
        isr=$(admin kafka-topics.sh --describe --topic test.renewed 2>/dev/null | grep -o 'Isr: [0-9,]*' | tr '\n' ' ' || true)
        [ "$(echo "$isr" | grep -o 'Isr: [0-9,]*1[0-9,]*' | wc -l)" = 3 ] && { rejoined=true; break; }
        sleep 1
      done
    fi
    [ $rejoined = true ] && pass "kafka-1 started again and is in every ISR: $isr" || fail "kafka-1 after its restart: started $started times, $isr"
  fi

  if [ $jmx = true ]; then
    step "JMX exporter agent"
    grep -q javaagent "$WORK/init-0.log" && pass "the agent is in KAFKA_OPTS" || fail "no agent: $(cat "$WORK/init-0.log" | tail -2)"
    # The wrong password went to whichever broker the bootstrap name resolved to
    for N in 0 1 2; do
      docker exec $PREFIX-client wget -q -O - http://kafka-$N.$DOMAIN:5556/metrics > "$WORK/metrics-$N.txt" || true
      echo "  kafka-$N: $(grep -vc '^#' "$WORK/metrics-$N.txt") samples"
    done
    cat "$WORK"/metrics-?.txt > "$WORK/metrics.txt"
    grep '^kafka_server_socket_server_metrics_failed_authentication{.*listener="CLIENT"' "$WORK/metrics.txt" | grep -v ' 0.0$' | sed 's/^/  /' || true
    local failed
    failed=$(grep '^kafka_server_socket_server_metrics_failed_authentication{.*listener="CLIENT"' "$WORK/metrics.txt" | awk '{s += $NF} END {print s + 0}' || true)
    [ "${failed%.*}" -ge 1 ] && pass "failed authentications on CLIENT: $failed" || fail "no failed authentications on CLIENT in the metrics"
    grep -m3 '^kafka_server_plugins_authorization_denied' "$WORK/metrics.txt" | sed 's/^/  /' || true
    grep -q '^kafka_server_plugins_authorization_denied_rate_per_minute{.*StandardAuthorizer' "$WORK/metrics.txt" && pass "authorizer metrics" || fail "no authorizer metrics"
    docker exec $PREFIX-kafka-0 /opt/kafka/bin/kafka-topics.sh --version >/dev/null 2>&1 && pass "tools in the broker container start without the agent" || fail "a tool in the broker container fails"
  fi
}

# The rendered YAML list item, such as a container, whose name is NAME. Keys are sorted,
# so name needn't be the item's first key.
item() {
  awk -v name="$1" '
    { line[NR] = $0 }
    END {
      for (i = 1; i <= NR; i++) {
        if (line[i] !~ "^ *(- )?name: " name "$") continue
        match(line[i], /^ */); k = RLENGTH
        if (line[i] ~ /^ *- /) { start = i; d = k } else {
          d = k - 2
          for (start = i; start > 0 && substr(line[start], 1, d + 2) != sprintf("%" d "s- ", ""); start--) ;
          if (start == 0) continue
        }
        print line[start]
        for (j = start + 1; j <= NR; j++) {
          if (line[j] ~ /^ *$/) continue
          match(line[j], /^ */)
          if (RLENGTH < d || (RLENGTH == d && line[j] ~ /^ *- /) || (RLENGTH == d && d == 0)) break
          print line[j]
        }
        exit
      }
    }
  '
}
# The StatefulSet of rendered YAML
statefulset() {
  awk '/^---$/ { if (sts) exit; doc = ""; next } { doc = doc $0 "\n" } /^kind: StatefulSet$/ { sts = 1 } END { if (sts) printf "%s", doc }'
}
has() {
  grep -q -- "$2" <<< "$1" && pass "$3" || fail "$3"
}

# init.sh's and agent.sh's failure cases, each in a container as its init container
script_checks() {
  MODE=scripts
  prepare
  local code elapsed
  # Usage: init_exit VOLUME_FILES... -- DOCKER_ARGS...; prints init.sh's exit code
  init_exit() {
    local -a mount=()
    docker volume rm $PREFIX-guard-tls >/dev/null 2>&1 || true
    if [ "$1" != -- ]; then
      volume_empty guard-tls
      docker run --rm -u 0 -v $PREFIX-guard-tls:/tls --entrypoint sh "$IMAGE" -c "cd /tls && touch $(sed 's/ --.*//' <<< "$*")"
      mount=(-v $PREFIX-guard-tls:/etc/kafka/tls:ro)
    fi
    while [ "$1" != -- ]; do shift; done
    shift
    docker volume rm $PREFIX-guard-pod >/dev/null 2>&1 || true
    volume_empty guard-pod
    docker run --rm --hostname kafka-0 --domainname $DOMAIN "$@" "${mount[@]}" \
      -v $PREFIX-configmap:/etc/kafka-configmap:ro -v $PREFIX-guard-pod:/etc/kafka/pod \
      --entrypoint /bin/bash "$IMAGE" /etc/kafka-configmap/init.sh > "$WORK/guard.log" 2>&1 && echo 0 || echo $?
  }

  step "init.sh refuses an incomplete certificate and unknown values"
  code=$(init_exit -- )
  [ "$code" = 0 ] && pass "the default config: exit 0" || { tail -3 "$WORK/guard.log"; fail "the default config: exit $code"; }
  code=$(init_exit ca.crt -- )
  [ "$code" != 0 ] && pass "certificate mount with ca.crt only: exit $code" || fail "certificate mount with ca.crt only: exit 0"
  code=$(init_exit tls-combined.pem -- )
  [ "$code" != 0 ] && pass "certificate mount with tls-combined.pem only: exit $code" || fail "certificate mount with tls-combined.pem only: exit 0"
  code=$(init_exit -- -e PLAINTEXT_LISTENER=no)
  [ "$code" != 0 ] && pass "PLAINTEXT_LISTENER=no: exit $code" || fail "PLAINTEXT_LISTENER=no: exit 0"
  code=$(init_exit -- -e CLIENT_LISTENER=1)
  [ "$code" != 0 ] && pass "CLIENT_LISTENER=1: exit $code" || fail "CLIENT_LISTENER=1: exit 0"

  step "init.sh with ADVERTISE_ADDR"
  code=$(init_exit -- -e ADVERTISE_ADDR=broker-0.example.net -e CLIENT_LISTENER=true)
  local got
  got=$(docker run --rm -v $PREFIX-guard-pod:/p --entrypoint cat "$IMAGE" /p/internal-bootstrap)
  [ "$code" = 0 ] && [ "$got" = broker-0.example.net:9091 ] && pass "internal-bootstrap: $got" || fail "internal-bootstrap: $got, exit $code"
  got=$(docker run --rm -v $PREFIX-guard-pod:/p --entrypoint grep "$IMAGE" ADVERTISED_LISTENERS /p/env)
  case "$got" in
    *"INTERNAL://broker-0.example.net:9091"*"CLIENT://broker-0.example.net:9095"*) [ "${got/kafka-0/}" = "$got" ] && pass "advertised at ADVERTISE_ADDR only: $got" || fail "the FQDN advertised: $got" ;;
    *) fail "not advertised at ADVERTISE_ADDR: $got" ;;
  esac

  step "The agent's init container leaves the broker without the agent when it can't have it"
  # A server that accepts and never answers, as a mirror that stalls
  docker run -d --name $PREFIX-silent --network $NET --network-alias silent --entrypoint sh "$IMAGE" \
    -c 'while true; do sleep 600 | nc -l -p 8080 >/dev/null; done' >/dev/null
  # Usage: agent_case NAME DOCKER_ARGS...
  agent_case() {
    local name=$1 start before after left
    shift
    init_exit -- >/dev/null
    docker volume rm $PREFIX-guard-agent >/dev/null 2>&1 || true
    volume_empty guard-agent
    before=$(docker run --rm -v $PREFIX-guard-pod:/p --entrypoint sha256sum "$IMAGE" /p/env)
    start=$(date +%s)
    docker run --rm --network $NET "$@" -v $PREFIX-jmx-config:/etc/jmx-exporter:ro \
      -v $PREFIX-guard-agent:/opt/jmx-exporter -v $PREFIX-guard-pod:/etc/kafka/pod \
      --entrypoint /bin/bash "$IMAGE" /etc/jmx-exporter/agent.sh > "$WORK/agent.log" 2>&1 && code=0 || code=$?
    elapsed=$(( $(date +%s) - start ))
    after=$(docker run --rm -v $PREFIX-guard-pod:/p --entrypoint sha256sum "$IMAGE" /p/env)
    left=$(docker run --rm -v $PREFIX-guard-agent:/a --entrypoint ls "$IMAGE" -A /a | tr '\n' ' ')
    # agent.sh gives up on the download after 30s
    [ "$code" = 0 ] && [ "$before" = "$after" ] && [ -z "$left" ] && [ $elapsed -le 45 ] \
      && pass "$name: exit 0 in ${elapsed}s, env unchanged, no file left: $(tail -n 1 "$WORK/agent.log")" \
      || { cat "$WORK/agent.log"; fail "$name: exit $code in ${elapsed}s, env $([ "$before" = "$after" ] && echo unchanged || echo changed), files: $left"; }
  }
  agent_case "JMX_EXPORTER_ENABLED=false" -e JMX_EXPORTER_ENABLED=false
  agent_case "a refused download" -e JMX_EXPORTER_URL=http://127.0.0.1:9/agent.jar
  agent_case "a download that stalls" -e JMX_EXPORTER_URL=http://silent:8080/agent.jar
  # wget -T 15 ends it, not a refused connection
  [ $elapsed -ge 10 ] && pass "the stalled download took ${elapsed}s" || fail "the stalled download ended in ${elapsed}s: did the server accept it?"
  agent_case "a sha256 that differs" -e JMX_EXPORTER_SHA256=0000000000000000000000000000000000000000000000000000000000000000
  grep -q 'not 0000' "$WORK/agent.log" && pass "the sha256 case logged the mismatch" || fail "the sha256 case didn't log the mismatch"
  init_exit -- >/dev/null
  code=$(docker run --rm -e JMX_EXPORTER_ENABLED=yes -v $PREFIX-jmx-config:/etc/jmx-exporter:ro -v $PREFIX-guard-pod:/etc/kafka/pod \
    --entrypoint /bin/bash "$IMAGE" /etc/jmx-exporter/agent.sh > "$WORK/agent.log" 2>&1 && echo 0 || echo $?)
  [ "$code" != 0 ] && grep -q 'must be true or false' "$WORK/agent.log" && pass "JMX_EXPORTER_ENABLED=yes: exit $code, $(cat "$WORK/agent.log")" || fail "JMX_EXPORTER_ENABLED=yes: exit $code"
  cleanup
}

# What the docker runs below set by hand, as the components render it
rendered_checks() {
  MODE=rendered
  step "The base and the components, rendered"
  local build=(kubectl kustomize)
  command -v kubectl >/dev/null || build=(kustomize build)
  mkdir -p "$WORK/repo/all" "$WORK/repo/agent" "$WORK/repo/readme" "$WORK/repo/no-bootstrap-base" "$WORK/repo/no-bootstrap"
  cp -r "$ROOT/kafka" "$ROOT/tls" "$ROOT/client-sasl" "$ROOT/prometheus" "$WORK/repo/"
  # The order of components is the consumer's, so not the order they need to run in
  printf 'resources:\n- ../kafka\ncomponents:\n- ../prometheus\n- ../client-sasl\n- ../tls\n' > "$WORK/repo/all/kustomization.yaml"
  printf 'resources:\n- ../kafka\ncomponents:\n- ../prometheus\n' > "$WORK/repo/agent/kustomization.yaml"
  # As README.md lists them
  printf 'resources:\n- ../kafka\ncomponents:\n- ../tls\n- ../client-sasl\n- ../prometheus\n' > "$WORK/repo/readme/kustomization.yaml"
  # A consumer that removed the bootstrap Service before it adds client-sasl
  printf 'resources:\n- ../kafka\npatches:\n- patch: |-\n    $patch: delete\n    apiVersion: v1\n    kind: Service\n    metadata:\n      name: bootstrap\n' > "$WORK/repo/no-bootstrap-base/kustomization.yaml"
  printf 'resources:\n- ../no-bootstrap-base\ncomponents:\n- ../client-sasl\n' > "$WORK/repo/no-bootstrap/kustomization.yaml"
  local base all
  base=$("${build[@]}" "$WORK/repo/kafka" | statefulset)
  all=$("${build[@]}" "$WORK/repo/all")
  ! grep -q 'JMX_PORT\|5555' <<< "$base" && pass "base: no JMX_PORT, no port 5555" || fail "base: JMX_PORT or port 5555"
  has "$(item broker <<< "$base" | grep -A2 readinessProbe)" 'port: 9091' "base: readiness on 9091"
  ! grep -q 'CLIENT_LISTENER\|/etc/kafka/tls\|javaagent' <<< "$base" && pass "base: no CLIENT, TLS or agent" || fail "base has an option"
  has "$(item init-config <<< "$all" | grep -A1 'name: CLIENT_LISTENER')" 'value: "true"' "client-sasl: CLIENT_LISTENER=true on init-config"
  [ "$(grep -c '^ *port: 9095$' <<< "$all")" = 2 ] && pass "client-sasl: 9095 on both Services" || fail "client-sasl: 9095 not on both Services"
  has "$(item init-config <<< "$all")" 'mountPath: /etc/kafka/tls' "tls: the certificate in init-config"
  has "$(item broker <<< "$all")" 'mountPath: /etc/kafka/tls' "tls: the certificate in the broker"
  has "$(item tls-reload <<< "$all")" 'tls-reload.sh' "tls: the tls-reload container"
  has "$all" 'secretName: kafka-broker-tls' "tls: the Secret kafka-broker-tls"
  # The order in which the components' patches list init containers decides theirs
  local init_order r
  for r in all agent readme; do
    init_order=$("${build[@]}" "$WORK/repo/$r" | awk '
      /^ *initContainers:$/ { match($0, /^ */); c = RLENGTH; on = 1; next }
      on && $0 !~ /^ *$/ {
        match($0, /^ */)
        if (RLENGTH < c || (RLENGTH == c && $0 !~ /^ *- /)) exit
        if ((RLENGTH == c && $0 ~ /^ *- name: /) || (RLENGTH == c + 2 && $0 ~ /^ *name: /)) { sub(/.*name: /, ""); printf "%s ", $0 }
      }')
    [ "$init_order" = "init-config jmx-exporter-agent " ] && pass "prometheus ($r): jmx-exporter-agent after init-config" || fail "prometheus ($r): init containers in the order $init_order"
  done
  has "$(item broker <<< "$all")" 'mountPath: /opt/jmx-exporter' "prometheus: the agent in the broker"
  # Only the agent's init container has it; item would find the volume of the same name first
  has "$(grep -A1 'name: JMX_EXPORTER_ENABLED' <<< "$all")" 'value: "true"' "prometheus: JMX_EXPORTER_ENABLED, true, to patch"
  local readme
  readme=$("${build[@]}" "$WORK/repo/readme")
  has "$(item init-config <<< "$readme")" 'mountPath: /etc/kafka/tls' "README order: the certificate in init-config"
  has "$(item init-config <<< "$readme" | grep -A1 'name: CLIENT_LISTENER')" 'value: "true"' "README order: CLIENT_LISTENER=true"
  local nb
  if nb=$("${build[@]}" "$WORK/repo/no-bootstrap" 2>&1); then
    ! grep -q '^  name: bootstrap$' <<< "$nb" && [ "$(grep -c '^ *port: 9095$' <<< "$nb")" = 1 ] \
      && pass "client-sasl without the bootstrap Service: builds, 9095 on the headless Service" || fail "client-sasl without the bootstrap Service: unexpected output"
  else
    echo "$nb" | tail -3
    fail "client-sasl without the bootstrap Service doesn't build"
  fi
  has "$("${build[@]}" "$ROOT/variants/sasl-ssl-cert-manager")" "0@kafka-0.kafka.kafka.svc.cluster.local:9093,1@kafka-1" "the example variant's voters by FQDN"
}

rendered_checks
script_checks
for MODE in $MODES; do
  run_mode
done
echo
if [ $FAILED -gt 0 ]; then
  echo "$FAILED checks failed"
  exit 1
fi
echo "All checks passed: $MODES"
