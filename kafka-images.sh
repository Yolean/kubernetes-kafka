#!/usr/bin/env bash
# Publishes REGISTRY/kafka:[version]-[entrypoint] images, from apache/kafka at the version
# that kafka/50kafka.yml runs, as solsson/kafka's -kafka-server-start did:
# the entrypoint is the java command that bin/kafka-run-class.sh would exec, with no shell
# in between, so that the pod spec shows how Kafka starts and args are Kafka's own.
# The native image (apache/kafka-native) has only the broker, so only kafka-server-start gets a -native variant.
#
# The images follow github.com/Yolean/docker-base's nonroot convention:
# user nonroot, uid 65532, group nogroup, gid 65534, with home /home/nonroot.
# The apache images' own user (appuser, uid 1000) is left in place but not used.
#
# Usage: ./kafka-images.sh ghcr.io/yolean
# Needs bash, GNU tar, crane and jq, and push credentials for the registry as crane reads them.

[ -z "$DEBUG" ] || set -x
set -eo pipefail

REGISTRY=$1
[ -z "$REGISTRY" ] && echo "First argument should be the target registry, for example ghcr.io/yolean" && exit 1
cd "$(dirname "$0")"

VERSION=$(sed -n 's|^ *image: .*/kafka:\([0-9][0-9.]*\)-kafka-server-start.*|\1|p' kafka/50kafka.yml | head -n 1)
[ -z "$VERSION" ] && echo "Found no kafka:[version]-kafka-server-start image in kafka/50kafka.yml" && exit 1

TARGET=$REGISTRY/kafka
JVM=apache/kafka:$VERSION@$(crane digest "apache/kafka:$VERSION")
NATIVE=apache/kafka-native:$VERSION@$(crane digest "apache/kafka-native:$VERSION")
echo "# From $JVM and $NATIVE" >&2

# Each entrypoint is a bin/*.sh script name, followed by the arguments that become the image's CMD
ENTRYPOINTS=(
  "kafka-server-start /etc/kafka/server.properties"
  "kafka-storage"
  "kafka-topics"
  "kafka-configs"
  "kafka-consumer-groups"
  "kafka-reassign-partitions"
  "kafka-leader-election"
  "kafka-metadata-quorum"
)

# Values for kafka-run-class.sh's env, in place of its defaults.
# Heap: none, so the JVM sizes it from the container's memory limit; set JDK_JAVA_OPTIONS to override.
# JMX: none. The image's default enables the agent without a port, and remote JMX needs explicit config anyway.
# GC log: not to a file (EXTRA_ARGS without -loggc).
# Log4j: the broker reads /etc/kafka/log4j2.yaml, the tools keep the image's tools-log4j2.yaml.
GEN_ENV=(
  JAVA_HOME=/opt/java/openjdk
  KAFKA_HEAP_OPTS=" "
  KAFKA_JMX_OPTS=" "
)
SERVER_ENV=(
  EXTRA_ARGS="-name kafkaServer"
  KAFKA_LOG4J_OPTS="-Dlog4j2.configurationFile=/etc/kafka/log4j2.yaml"
)
NONROOT_PASSWD='nonroot:x:65532:65534:nonroot:/home/nonroot:/usr/sbin/nologin'
NONROOT_USER=65532:65534

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

function platforms {
  crane manifest "$1" | jq -r '.manifests[].platform | select(.os != "unknown")
    | .os + "/" + .architecture + (if .variant then "/" + .variant else "" end)'
}

# A layer per base and platform: the base's /etc/passwd with nonroot, and nonroot's home
function nonroot_layer {
  local base=$1 platform=$2 dir
  dir=$WORK/nonroot/$(echo "$base $platform" | sha256sum | cut -c1-12)
  [ -f "$dir.tar" ] || {
    mkdir -p "$dir/etc" "$dir/home/nonroot"
    crane export --platform "$platform" "$base" - | tar -x -O etc/passwd > "$dir/etc/passwd"
    grep -q '^nonroot:x:65532:' "$dir/etc/passwd" || echo "$NONROOT_PASSWD" >> "$dir/etc/passwd"
    tar -c -C "$dir" --sort=name --mtime=@0 --numeric-owner --owner=0 --group=0 --mode=u=rw,go=r etc/passwd > "$dir.tar"
    tar -r -C "$dir" --mtime=@0 --numeric-owner --owner=65532 --group=65534 --mode=u=rwx,go=rx --no-recursion home/nonroot -f "$dir.tar"
  }
  echo "$dir.tar"
}

# The scripts and the jar names are the same on every platform
mkdir "$WORK/jvm"
crane export --platform linux/amd64 "$JVM" - | tar -x -C "$WORK/jvm" opt/kafka/bin opt/kafka/libs
# Print each argument on a line instead of exec'ing
sed -i 's|^\( *\)exec |\1printf "%s\\n" |' "$WORK/jvm/opt/kafka/bin/kafka-run-class.sh"
grep -q '^ *printf "%s\\n" "$JAVA"' "$WORK/jvm/opt/kafka/bin/kafka-run-class.sh" \
  || { echo "kafka-run-class.sh no longer ends with exec \"\$JAVA\"" >&2; exit 1; }

# Prints the command as a JSON array, with paths as in the image and the classpath as libs/*
function generate {
  env -i PATH="$PATH" "${GEN_ENV[@]}" "$@" \
    | sed "s|$WORK/jvm||g; s|/opt/kafka/bin/\.\./|/opt/kafka/|g" \
    | jq -R . | jq -s '
      map(if test("^/opt/kafka/libs/[^/:]+(:/opt/kafka/libs/[^/:]+)*$") then "/opt/kafka/libs/*" else . end)'
}

# crane mutate takes one platform at a time, so each is pushed by digest and then indexed
function build {
  local base=$1 tag=$2 entrypoint=$3 cmd=$4 platform manifests=()
  echo "# $tag" >&2
  echo "  entrypoint: $(jq -c . <<< "$entrypoint")" >&2
  echo "  cmd: $(jq -c . <<< "$cmd")" >&2
  # crane's list flags split on commas
  ! jq -e 'any(.[]; contains(","))' <<< "$entrypoint $cmd" >/dev/null \
    || { echo "An entrypoint or cmd word contains a comma" >&2; exit 1; }
  local flags=(--user "$NONROOT_USER" --entrypoint "$(jq -r 'join(",")' <<< "$entrypoint")")
  if [ "$(jq length <<< "$cmd")" = 0 ]; then
    flags+=(--cmd "")
  else
    flags+=(--cmd "$(jq -r 'join(",")' <<< "$cmd")")
  fi
  for platform in $(platforms "$base"); do
    manifests+=(-m "$(crane mutate --platform "$platform" "$base" "${flags[@]}" \
      --append "$(nonroot_layer "$base" "$platform")" --repo "$TARGET")")
  done
  crane index append "${manifests[@]}" -t "$tag" >&2
  echo "$tag@$(crane digest "$tag")"
}

for e in "${ENTRYPOINTS[@]}"; do
  read -r -a words <<< "$e"
  name=${words[0]}
  cmd=$(printf '%s\n' "${words[@]:1}" | jq -R . | jq -s 'map(select(. != ""))')
  env=()
  [ "$name" != kafka-server-start ] || env=("${SERVER_ENV[@]}")

  command=$(generate "${env[@]}" "$WORK/jvm/opt/kafka/bin/$name.sh" "${words[@]:1}")
  # The CMD words end the generated command; the rest is the entrypoint
  [ "$(jq -n --argjson c "$command" --argjson a "$cmd" '$c[($c|length)-($a|length):] == $a')" = true ] \
    || { echo "The generated $name command doesn't end with its args: $command" >&2; exit 1; }
  entrypoint=$(jq -n --argjson c "$command" --argjson a "$cmd" '$c[0:($c|length)-($a|length)]')
  build "$JVM" "$TARGET:$VERSION-$name" "$entrypoint" "$cmd"

  [ "$name" = kafka-server-start ] || continue
  # kafka-run-class.sh's own native mode: kafka.Kafka start --config [file] [options].
  # The native binary takes -D and -X options anywhere, so --config moves last and the file becomes CMD.
  command=$(generate "${env[@]}" KAFKA_MODE=native "$WORK/jvm/opt/kafka/bin/$name.sh" "${words[@]:1}")
  entrypoint=$(jq -n --argjson c "$command" --argjson a "$cmd" '($c - $a - ["--config"]) + ["--config"]')
  build "$NATIVE" "$TARGET:$VERSION-$name-native" "$entrypoint" "$cmd"
done
