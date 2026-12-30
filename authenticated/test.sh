#!/usr/bin/env bash
# Creates ../variants/scale-3 in namespace kafka, as ../kafka/README.md says, and checks what
# README.md says about it. For a throwaway cluster that has cert-manager: it deletes a broker's disk.
#
#   test.sh <kubectl context> [kustomization, default ../variants/scale-3]
#
# The kustomization needs a sibling with the suffix -format. Prints ok or FAIL per check.
set -euo pipefail
CONTEXT=${1:?kubectl context}; HERE=$(cd "$(dirname "$0")" && pwd)
VARIANT=${2:-$HERE/../variants/scale-3}; VARIANT=${VARIANT%/}
OUT=$(mktemp); trap 'rm -f "$OUT"' EXIT
k() { kubectl --context="$CONTEXT" -n kafka "$@"; }
check() { if [ "$2" = 0 ]; then echo "ok    $1"; else echo "FAIL  $1"; echo "$1" >> "$OUT"; fi; }
ADMIN='--command-config /etc/kafka/internal-client.properties'
# admin <script> <args>: a tool in pod 0 over INTERNAL. In tls-reload, as the native broker's image has none
admin() { local tool=$1; shift; k exec kafka-0 -c tls-reload -- bash -c "/opt/kafka/bin/$tool --bootstrap-server \$(hostname -f):9091 $ADMIN $*" 2>&1; }
in_sync() { local out; for _ in $(seq 60); do out=$(admin kafka-topics.sh --describe --under-replicated-partitions) && [ -z "$(grep Topic: <<< "$out")" ] && return 0; sleep 3; done; return 1; }

kubectl --context="$CONTEXT" create namespace kafka --dry-run=client -o yaml | kubectl --context="$CONTEXT" apply -f - > /dev/null
k apply -k "$VARIANT-format" > /dev/null
n=$(k get statefulset kafka -o jsonpath='{.spec.replicas}')
for _ in $(seq 60); do [ "$(k get pods -l app=kafka -o name | wc -l)" != "$n" ] || break; sleep 1; done
k wait --for=condition=Ready pod -l app=kafka --timeout=300s > /dev/null; check "$n brokers start from the -format sibling" $?
k apply -k "$VARIANT" > /dev/null; k rollout status statefulset/kafka --timeout=300s > /dev/null; check "they restart on the variant without -format" $?
[ -z "$(k get statefulset kafka -o jsonpath='{.spec.template.spec.initContainers}')" ]; check "which has no init container" $?
voters=$(k exec kafka-0 -c tls-reload -- bash -c "/opt/kafka/bin/kafka-metadata-quorum.sh --bootstrap-controller \$(hostname -f):9093 $ADMIN describe --status" | grep -c '"id"\|CurrentVoters') || true
[ "$voters" -ge 1 ]; check "the quorum answers over CONTROLLER with the broker certificate" $?

password=$(openssl rand -hex 24)
printf '%s\n' "$password" | k exec -i kafka-0 -c tls-reload -- bash -c "IFS= read -r P; /opt/kafka/bin/kafka-configs.sh --bootstrap-server \$(hostname -f):9091 $ADMIN --alter --entity-type users --entity-name app --add-config \"SCRAM-SHA-512=[iterations=8192,password=\$P]\"" > /dev/null
admin kafka-topics.sh --create --topic allowed --partitions 3 > /dev/null; admin kafka-topics.sh --create --topic other --partitions 1 > /dev/null
rf=$(admin kafka-topics.sh --describe --topic allowed | grep -o 'ReplicationFactor: [0-9]*' | head -1); [ "$rf" = "ReplicationFactor: $n" ]; check "a topic gets a replica on every broker" $?
admin kafka-acls.sh --add --allow-principal User:app --producer --consumer --group app --topic allowed > /dev/null

# A client: a pod in another namespace, with the CA and its password only
kubectl --context="$CONTEXT" create namespace kafka-client --dry-run=client -o yaml | kubectl --context="$CONTEXT" apply -f - > /dev/null
c() { kubectl --context="$CONTEXT" -n kafka-client "$@"; }
image=$(k get statefulset kafka -o jsonpath='{.spec.template.spec.containers[?(@.name=="tls-reload")].image}')
BOOTSTRAP=${BOOTSTRAP:-bootstrap.kafka.svc.cluster.local:9095}
c create secret generic client --dry-run=client -o yaml --from-literal=ca.crt="$(k get secret kafka-broker-tls -o jsonpath='{.data.ca\.crt}' | base64 -d)" \
  --from-literal=client.properties="security.protocol=SASL_SSL
sasl.mechanism=SCRAM-SHA-512
sasl.jaas.config=org.apache.kafka.common.security.scram.ScramLoginModule required username=\"app\" password=\"$password\";
ssl.truststore.type=PEM
ssl.truststore.location=/client/ca.crt
request.timeout.ms=8000
default.api.timeout.ms=10000
" | c apply -f - > /dev/null
c delete pod client --ignore-not-found > /dev/null
c run client --image="$image" --restart=Never --overrides='{"spec":{"containers":[{"name":"client","image":"'"$image"'","command":["sleep","3600"],"volumeMounts":[{"name":"client","mountPath":"/client"}]}],"volumes":[{"name":"client","secret":{"secretName":"client"}}]}}' > /dev/null
c wait --for=condition=Ready pod/client --timeout=120s > /dev/null
client() { c exec -i client -- timeout 40 bash -c "$1" 2>&1; }
B=/opt/kafka/bin; P=/client/client.properties
out=$(echo "hello $password" | sha256sum | cut -c1-12 | client "$B/kafka-console-producer.sh --bootstrap-server $BOOTSTRAP --command-config $P --topic allowed"; client "$B/kafka-console-consumer.sh --bootstrap-server $BOOTSTRAP --command-config $P --topic allowed --group app --from-beginning --max-messages 1 --timeout-ms 20000") || true
grep -q "$(echo "hello $password" | sha256sum | cut -c1-12)" <<< "$out"; check "a user with an ACL writes and reads its topic" $? || true
refused() { local out; out=$(client "$2") && { check "$1" 1; return; }; grep -qE "$3" <<< "$out"; check "$1" $?; }
set +e
refused "the same user can't write another topic" "echo x | $B/kafka-console-producer.sh --bootstrap-server $BOOTSTRAP --command-config $P --topic other --sync 2>&1 | grep Authorization; false" 'AuthorizationException'
log=$(for i in $(seq 0 $((n - 1))); do k logs "kafka-$i" -c broker --since=2m; done); grep -q 'Principal = User:app is Denied operation' <<< "$log"; check "and a broker logs the denial" $?
refused "a wrong password is refused" "sed 's/password=\"[^\"]*/password=\"wrong/' $P > /tmp/wrong; $B/kafka-topics.sh --bootstrap-server $BOOTSTRAP --command-config /tmp/wrong --list" 'SaslAuthenticationException' &
refused "TLS 1.2 is refused" "{ cat $P; echo ssl.enabled.protocols=TLSv1.2; echo ssl.protocol=TLSv1.2; } > /tmp/old; $B/kafka-topics.sh --bootstrap-server $BOOTSTRAP --command-config /tmp/old --list" 'SslAuthenticationException|protocol_version' &
wait
host=kafka-0.kafka.kafka.svc.cluster.local
for port in 9092 9094; do client "timeout 5 bash -c '</dev/tcp/$host/$port'" > /dev/null; [ $? != 0 ]; check "nothing answers on $port" $?; done
client "timeout 5 bash -c '</dev/tcp/$host/9095'" > /dev/null; check "9095 answers there, the control for the two before" $?
for port in 9091 9093; do client "timeout 5 bash -c '</dev/tcp/$host/$port'" > /dev/null; [ $? != 0 ]; check "the NetworkPolicy keeps clients from $port, where the cluster enforces it" $?; done

# A lost disk: README of ../kafka, A broker that lost its disk
if [ "$n" -gt 2 ]; then
  in_sync; k delete pvc data-kafka-1 --wait=false > /dev/null; k delete pod kafka-1 > /dev/null
  stopped=1; for _ in $(seq 40); do k logs kafka-1 -c broker 2> /dev/null | grep -q 'No readable meta.properties' && { stopped=0; break; }; sleep 3; done
  check "a broker with an empty disk stops" $stopped
  before=$(k get pods kafka-0 kafka-2 -o jsonpath='{.items[*].metadata.uid}')
  k apply -k "$VARIANT-format" > /dev/null; k delete pod kafka-1 > /dev/null; sleep 5
  k wait --for=condition=Ready pod/kafka-1 --timeout=180s > /dev/null; in_sync; check "-format brings it back in sync" $?
  k apply -k "$VARIANT" > /dev/null; k rollout status statefulset/kafka --timeout=300s > /dev/null; in_sync; check "and the variant without -format after it" $?
  [ "$before" = "$(k get pods kafka-0 kafka-2 -o jsonpath='{.items[*].metadata.uid}')" ]; check "without a restart of the other brokers" $?
fi
[ ! -s "$OUT" ] && echo "all ok" || { echo "some checks failed"; exit 1; }
