## Kafka manifests

This setup is designed for an image that contains an unaltered [Kafka distribution](https://kafka.apache.org/downloads). It uses a `ConfigMap` + init container instead of a custom image entrypoint script.

A caveat is that the `ConfigMap` isn't part of the `StatefulSet`s [rollout](https://kubernetes.io/docs/reference/generated/kubectl/kubectl-commands#rollout). To remedy this, once your're happy with your init script ([outside service names](./outside-services/) etc.) build your own kafka image that uses your script as entry point and remove the init container.

## Rack awareness

`broker.rack` is the zone of the pod's node: the pod's `topology.kubernetes.io/zone` label, which the `init-config` container reads through the downward API, with no RBAC. Kubernetes copies that label from the node to the pod at binding from 1.35, where the feature gate `PodTopologyLabelsAdmission` ([KEP-4742](https://kep.k8s.io/4742)) is on by default; 1.33 and 1.34 have it as alpha. Without the label a broker starts without `broker.rack`. `replica.selector.class` is `RackAwareReplicaSelector`, so a consumer that sets `client.rack` fetches from a replica in its own zone where it has one.

## Overrides

If the ConfigMap `broker-config-overrides` exists, `init.sh` appends each of its `*.properties` files to `server.properties`, in the order of their names. The last value of a key wins, so a file's values replace the base's, and a later file's replace an earlier one's. The `init-config` container's log names each key that replaces an earlier value. It works the same with [../native](../native/), which takes no `--override` args.

From a file next to your kustomization, for example `overrides.properties` with `num.partitions=6`:

```yaml
resources:
- github.com/Yolean/kubernetes-kafka/kafka/?ref=REF
configMapGenerator:
- name: broker-config-overrides
  files:
  - overrides.properties
```

The generator's hash suffix on the ConfigMap's name makes a changed file roll the brokers. The ConfigMap is no place for a secret.

The variants [scale-1](../variants/scale-1/), [scale-2](../variants/scale-2/) and [dev-small](../variants/dev-small/) have their files in it, named `10-...` and `20-...`. On top of one of them add yours with `behavior: merge`, named with a letter first, so that it comes after the variant's:

```yaml
resources:
- github.com/Yolean/kubernetes-kafka/variants/scale-1/?ref=REF
configMapGenerator:
- name: broker-config-overrides
  behavior: merge
  files:
  - overrides.properties
```

`init-config` fails, and names the file and line, on:

- a line that is neither `key=value`, a comment nor empty: Java's other separators, `:` and space, are refused;
- a key with other characters than letters, digits, `.`, `-` and `_`;
- a line that ends with `\`, which would continue on the next line;
- a key that `init.sh` sets: `node.id`, `listeners`, `advertised.listeners`, `listener.security.protocol.map` and `inter.broker.listener.name`. The listeners follow `init-config`'s env, `ADVERTISE_ADDR`, `OUTSIDE_HOST`, `OUTSIDE_PORT` and `PLAINTEXT_LISTENER`, and the components [../tls](../tls/) and [../client-sasl](../client-sasl/).

Values are read as Java reads them, where `\` escapes the next character.
