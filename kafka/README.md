## Kafka manifests

This setup runs the official [apache/kafka](https://hub.docker.com/r/apache/kafka) image, in KRaft mode without ZooKeeper. Each pod is both broker and controller, with a static quorum of all pods. [../native](../native/) switches brokers to [apache/kafka-native](https://hub.docker.com/r/apache/kafka-native).

Config is a `ConfigMap` that the image's own entrypoint reads at `/mnt/shared/config`, plus `KAFKA_*` env that it appends as properties: `KAFKA_NUM_PARTITIONS=1` is `num.partitions=1`. Settings that depend on the number of brokers, including the voter list, are env in [50kafka.yml](./50kafka.yml). An init container adds the pod's broker id, listeners and rack, see [10broker-config.yml](./10broker-config.yml).

A caveat is that the `ConfigMap` isn't part of the `StatefulSet`s [rollout](https://kubernetes.io/docs/reference/generated/kubectl/kubectl-commands#rollout).

Reference docs for the version we use: [operations](https://kafka.apache.org/44/operations/), including [KRaft](https://kafka.apache.org/44/operations/kraft/), and the [Docker images](https://kafka.apache.org/44/getting-started/docker/).
