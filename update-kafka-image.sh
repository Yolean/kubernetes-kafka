#!/bin/bash
set -eo pipefail

IMAGE=$1
[ -z "$IMAGE" ] && echo "First argument should be the image to set, apache/kafka:TAG@sha256:DIGEST or apache/kafka-native:TAG@sha256:DIGEST" && exit 1

case "$IMAGE" in
  apache/kafka:*@sha256:*) PATTERN='apache/kafka:' ;;
  apache/kafka-native:*@sha256:*) PATTERN='apache/kafka-native:' ;;
  *) echo "Should be the full image identifier, with a digest" && exit 1 ;;
esac

# Keep apache/kafka and apache/kafka-native at the same Kafka version
for F in kafka/*.yml kafka/test/*.yml native/*.yaml tls/*.yaml prometheus/*.yaml; do
  sed "s|image: $PATTERN.*|image: $IMAGE|" "$F" > "$F.tmp" && mv "$F.tmp" "$F"
done
