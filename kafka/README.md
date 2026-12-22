## Kafka manifests

The broker runs the image's entrypoint, a plain `java` command (see [../kafka-images.sh](../kafka-images.sh)), on the `server.properties` of the ConfigMap `broker-config` as it is: no init container and no script prepares it. The values that differ per pod come from the broker container's env through Kafka's env config provider, `${env:NAME}`: `node.id` from the `apps.kubernetes.io/pod-index` label, `broker.rack` from the zone label, and `OUTSIDE`'s address and port.

The ConfigMap isn't part of the `StatefulSet`'s [rollout](https://kubernetes.io/docs/reference/generated/kubectl/kubectl-commands#rollout), and the broker reads it only when it starts: after a change, restart the brokers with `kubectl rollout restart statefulset/kafka`. That goes for a `configMapGenerator` with `behavior: merge` too, as the name stays `broker-config`, without a hash suffix. In return `kubectl diff` shows the changed lines, not a new ConfigMap.

## Rack awareness

`broker.rack` is the zone of the pod's node: the pod's `topology.kubernetes.io/zone` label, which the broker container reads through the downward API, with no RBAC. Kubernetes copies that label from the node to the pod at binding from 1.35, where the feature gate `PodTopologyLabelsAdmission` ([KEP-4742](https://kep.k8s.io/4742)) is on by default; 1.33 and 1.34 have it as alpha. Without the label `broker.rack` is empty. `replica.selector.class` is `RackAwareReplicaSelector`, so a consumer that sets `client.rack` fetches from a replica in its own zone where it has one.

## Changing settings

Two ways, as the comment at the top of `server.properties` says:

- **Replace the file:** the `server.properties` key of `broker-config`, with a complete file of your own. Works with both images.
- **`--override=key=value` args** appended to the broker container, which win over the file. The last value of a key wins, so a later patch's replaces an earlier one's. The JVM image only: the native broker refuses `--override`.

For example `num.partitions=6`, appended with a JSON patch:

```yaml
resources:
- github.com/Yolean/kubernetes-kafka/kafka/?ref=REF
patches:
- target:
    kind: StatefulSet
    name: kafka
  patch: |-
    - op: test
      path: /spec/template/spec/containers/0/name
      value: broker
    - op: add
      path: /spec/template/spec/containers/0/args/-
      value: --override=num.partitions=6
```

The variants [scale-1](../variants/scale-1/), [scale-2](../variants/scale-2/) and [dev-small](../variants/dev-small/), and the components [../tls](../tls/) and [../client-sasl](../client-sasl/), append theirs the same way, so they work with the JVM image only. [../native](../native/) takes the base, or a file of your own. A kustomization's own `patches` apply after its `components`, so yours come last.

The `test` stops the build if container 0 isn't the broker. A strategic merge patch moves the containers it names to the front, so one that adds a container must list `- name: broker` first.

An arg can use `${env:NAME}` too, with `NAME` in the broker container's env. A `NAME` whose value refers to `$(POD_INDEX)` must come after it in the env list: a strategic merge patch that sets one lists `- name: POD_INDEX` first. And [../format](../format/) needs every `NAME` that `server.properties` refers to.

The ConfigMap and the args are no place for a secret, nor is the broker container's env, which `${env:...}` reads by any name.

Earlier refs read the ConfigMap `broker-config-overrides`. It is no longer read, and nothing fails if it is still there: move its lines to `--override` args or a file of your own.

## Formatting

A KRaft broker needs a formatted log directory: `meta.properties` with the cluster's id and the broker's `node.id`. The plain base and variants don't format: a broker with an empty volume stops with `No readable meta.properties files found`, and restarts until someone acts. [../format](../format/) is a component that adds the init container `storage-format`, which runs `kafka-storage format --ignore-formatted` on `server.properties` and so formats an empty volume and leaves a formatted one as it is.

Every base and variant has a `-format` sibling with the component: [../kafka-format](../kafka-format/), [../native-format](../native-format/), and `variants/*-format`. To create a cluster:

1. Set `CLUSTER_ID` on `storage-format` to your own, from `kafka-storage.sh random-uuid`.
2. Apply the `-format` sibling, and wait for the quorum.
3. Apply the plain variant. Removing the init container changes the pod template, so the brokers restart once, one at a time.

`storage-format` reads `server.properties` only, not `--override` args: `log.dirs`, `node.id` and `process.roles` must be in the file. So must `controller.quorum.voters` with more than three brokers, as format refuses a `node.id` that isn't among the voters.

The `-format` siblings have the update strategy `OnDelete`: applied to a running cluster they restart nothing, and only a pod that you delete gets the init container.

### A broker that lost its disk

Only while the other brokers are up and in sync, as the broker rejoins the quorum with an empty metadata log:

1. Apply the `-format` sibling, with the cluster's own `CLUSTER_ID`.
2. Delete that broker's pod. Wait until `kafka-topics.sh --describe --under-replicated-partitions` lists nothing.
3. Apply the plain variant. Only that pod restarts, as the others already run its template.

### Staying on the `-format` sibling

Don't: changes then don't roll out, and an empty volume is formatted without a question: a broker whose disk was lost rejoins the static quorum as a voter with an empty metadata log, and a volume mounted empty by mistake on a one-broker cluster becomes a new, empty cluster with the same id. With the plain variant both stop at the missing `meta.properties`. [scale-1-ephemeral](../variants/scale-1-ephemeral/) has an `emptyDir` and includes the component, as it has to format at every start, with `RollingUpdate`.
