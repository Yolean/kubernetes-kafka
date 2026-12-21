#!/usr/bin/env bash
# Publishes REGISTRY/kafka:[version]-[entrypoint] images, from apache/kafka at the version
# that kafka/50kafka.yml runs, and moves [major.minor]-[entrypoint] and [major]-[entrypoint] to them.
# All tags are overwritten on every run, to get the apache images' rebuilds.
# Like solsson/kafka's -kafka-server-start did,
# the entrypoint is the java command that bin/kafka-run-class.sh would exec, with no shell
# in between, so that the pod spec shows how Kafka starts and args are Kafka's own.
# The native image (apache/kafka-native) has only the broker, so only kafka-server-start gets a -native variant.
#
# Because the command is resolved here, at build time, the KAFKA_*_OPTS env that
# kafka-run-class.sh reads has no effect at runtime. Use JDK_JAVA_OPTIONS instead.
#
# The images follow github.com/Yolean/docker-base's nonroot convention:
# user nonroot, uid 65532, gid 65534, with home /home/nonroot.
# The apache images' own user (appuser, uid 1000) is left in place but not used.
#
# Usage: ./kafka-images.sh ghcr.io/yolean
# Needs bash 4.4+, GNU tar, crane and jq, and push credentials for the registry as crane reads them.

[ -z "${DEBUG:-}" ] || set -x
set -euo pipefail

function die { echo "$*" >&2; exit 1; }

# Without this a failure inside $(...) goes unnoticed
shopt -s inherit_errexit 2>/dev/null || die "Needs bash 4.4+"
[[ $(tar --version 2>/dev/null) == *"GNU tar"* ]] || die "Needs GNU tar as tar"

REGISTRY=${1:-}
[ -n "$REGISTRY" ] || die "First argument should be the target registry, for example ghcr.io/yolean"
cd "$(dirname "$0")"

VERSION=$(sed -n 's|^ *image: .*/kafka:\([0-9][0-9.]*\)-kafka-server-start.*|\1|p' kafka/50kafka.yml | head -n 1)
[ -n "$VERSION" ] || die "Found no kafka:[version]-kafka-server-start image in kafka/50kafka.yml"

SOURCE=https://github.com/Yolean/kubernetes-kafka
TARGET=$REGISTRY/kafka
JVM=docker.io/apache/kafka:$VERSION
JVM=$JVM@$(crane digest "$JVM")
NATIVE=docker.io/apache/kafka-native:$VERSION
NATIVE=$NATIVE@$(crane digest "$NATIVE")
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
# JMX: none. The script's default enables the agent without a port, so nothing could connect anyway.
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

declare -A PLATFORMS
function platforms {
  local base=$1
  if [ -z "${PLATFORMS[$base]:-}" ]; then
    PLATFORMS[$base]=$(crane manifest "$base" | jq -r '.manifests[].platform | select(.os != "unknown")
      | .os + "/" + .architecture + (if .variant then "/" + .variant else "" end)')
    [ -n "${PLATFORMS[$base]}" ] || die "Found no platforms in $base"
  fi
}

function nonroot_layer {
  local base=$1 platform=$2 dir passwd
  dir=$WORK/nonroot/$(tr -c 'A-Za-z0-9.\n' _ <<< "$base $platform")
  passwd=$dir/etc/passwd
  if [ ! -f "$dir.tar" ]; then
    mkdir -p "$dir/etc" "$dir/home/nonroot"
    crane export --platform "$platform" "$base" - | tar -x -O etc/passwd > "$passwd"
    # The layer replaces the base's file, so it must have the base's users
    grep -q '^root:x:0:' "$passwd" || die "Found no root user in $base's /etc/passwd for $platform"
    if grep -q '^nonroot:' "$passwd"; then
      grep -qxF "$NONROOT_PASSWD" "$passwd" || die "$base for $platform has a nonroot user that isn't $NONROOT_PASSWD"
    else
      echo "$NONROOT_PASSWD" >> "$passwd"
    fi
    tar -c -C "$dir" --sort=name --mtime=@0 --numeric-owner --owner=0 --group=0 --mode=u=rw,go=r etc/passwd > "$dir.tar"
    tar -r -C "$dir" --mtime=@0 --numeric-owner --owner=65532 --group=65534 --mode=u=rwx,go=rx --no-recursion home/nonroot -f "$dir.tar"
  fi
  echo "$dir.tar"
}

# The scripts and the jar names are the same on every platform
mkdir "$WORK/jvm"
crane export --platform linux/amd64 "$JVM" - | tar -x -C "$WORK/jvm" opt/kafka/bin opt/kafka/libs
RUN_CLASS=$WORK/jvm/opt/kafka/bin/kafka-run-class.sh
# Print each argument on a line instead of exec'ing (-i with a suffix works with GNU and BSD sed)
sed -i.orig 's|^\( *\)exec |\1printf "%s\\n" |' "$RUN_CLASS"
grep -q '^ *printf "%s\\n" "$JAVA"' "$RUN_CLASS" || die "kafka-run-class.sh no longer ends with exec \"\$JAVA\""
# The classpath becomes libs/*, which also loads the jars that kafka-run-class.sh skips
SKIP_REGEX=$(sed -n 's/^regex="\(.*\)"$/\1/p' "$RUN_CLASS")
[ -n "$SKIP_REGEX" ] || die "kafka-run-class.sh no longer has the regex= of jars to skip"
SKIPPED=$(ls "$WORK/jvm/opt/kafka/libs" | grep -E "$SKIP_REGEX" || true)
[ -z "$SKIPPED" ] || echo "# Note: with libs/* the JVM classpath also has" $SKIPPED >&2

function generate {
  env -i PATH="$PATH" "${GEN_ENV[@]}" "$@" \
    | sed "s|$WORK/jvm||g; s|/opt/kafka/bin/\.\./|/opt/kafka/|g" \
    | jq -R . | jq -s '
      map(if test("^/opt/kafka/libs/[^/:]+(:/opt/kafka/libs/[^/:]+)*$") then "/opt/kafka/libs/*" else . end)'
}

# crane mutate takes one platform at a time, so each is pushed by digest and then indexed
function build {
  local base=$1 name=$2 entrypoint=$3 cmd=$4
  local tag=$TARGET:$VERSION-$name commas flags platform layer digest alias manifests=()
  echo "# $tag" >&2
  echo "  entrypoint: $(jq -c . <<< "$entrypoint")" >&2
  echo "  cmd: $(jq -c . <<< "$cmd")" >&2
  # crane's list flags are parsed as CSV
  commas=$(jq -s -r 'add | map(select(test("[,\"]"))) | .[]' <<< "$entrypoint $cmd")
  [ -z "$commas" ] || die "crane would split these words at commas or quotes: $commas"
  flags=(
    --user "$NONROOT_USER"
    --entrypoint "$(jq -r 'join(",")' <<< "$entrypoint")"
    --cmd "$(jq -r 'join(",")' <<< "$cmd")"
    --label "org.opencontainers.image.source=$SOURCE"
    --label "org.opencontainers.image.base.name=${base%@*}"
    --label "org.opencontainers.image.base.digest=${base#*@}"
  )
  platforms "$base"
  for platform in ${PLATFORMS[$base]}; do
    layer=$(nonroot_layer "$base" "$platform")
    digest=$(crane mutate --platform "$platform" "$base" "${flags[@]}" --append "$layer" --repo "$TARGET")
    manifests+=(-m "$digest")
  done
  crane index append "${manifests[@]}" -t "$tag" >&2
  digest=$(crane digest "$tag")
  for alias in "${VERSION%.*}" "${VERSION%%.*}"; do
    crane tag "$TARGET@$digest" "$alias-$name" >&2
  done
  echo "$tag@$digest"
}

for e in "${ENTRYPOINTS[@]}"; do
  read -r -a words <<< "$e"
  name=${words[0]}
  args=("${words[@]:1}")
  cmd=$(jq -n '$ARGS.positional' --args -- "${args[@]}")
  env=()
  [ "$name" != kafka-server-start ] || env=("${SERVER_ENV[@]}")

  command=$(generate "${env[@]}" "$WORK/jvm/opt/kafka/bin/$name.sh" "${args[@]}")
  # The CMD words end the generated command; the rest is the entrypoint
  entrypoint=$(jq -n --argjson c "$command" --argjson a "$cmd" '
    if $c[($c|length)-($a|length):] == $a then $c[0:($c|length)-($a|length)] else null end')
  [ "$entrypoint" != null ] || die "The generated $name command doesn't end with its args: $command"
  build "$JVM" "$name" "$entrypoint" "$cmd"

  [ "$name" = kafka-server-start ] || continue
  # kafka-run-class.sh's own native mode: kafka.Kafka start --config [file] [options].
  # The native binary takes -D and -X options anywhere, so --config moves last and the file becomes CMD.
  command=$(generate "${env[@]}" KAFKA_MODE=native "$WORK/jvm/opt/kafka/bin/$name.sh" "${args[@]}")
  entrypoint=$(jq -n --argjson c "$command" --argjson a "$cmd" '
    if $c[0:3] == ["/opt/kafka/kafka.Kafka", "start", "--config"] and $c[3:3+($a|length)] == $a
    then ($c - $a - ["--config"]) + ["--config"] else null end')
  [ "$entrypoint" != null ] || die "The generated native command isn't kafka.Kafka start --config [file]: $command"
  build "$NATIVE" "$name-native" "$entrypoint" "$cmd"
done
