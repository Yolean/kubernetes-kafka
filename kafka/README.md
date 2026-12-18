## Kafka manifests

This setup is designed for an image that contains an unaltered [Kafka distribution](https://kafka.apache.org/downloads). It uses a `ConfigMap` + init container instead of a custom image entrypoint script.

A caveat is that the `ConfigMap` isn't part of the `StatefulSet`s [rollout](https://kubernetes.io/docs/reference/generated/kubectl/kubectl-commands#rollout). To remedy this, once your're happy with your init script ([outside service names](./outside-services/) etc.) build your own kafka image that uses your script as entry point and remove the init container.

## Rack awareness

`broker.rack` is the zone of the pod's node: the pod's `topology.kubernetes.io/zone` label, which the `init-config` container reads through the downward API, with no RBAC. Kubernetes copies that label from the node to the pod at binding from 1.35, where the feature gate `PodTopologyLabelsAdmission` ([KEP-4742](https://kep.k8s.io/4742)) is on by default; 1.33 and 1.34 have it as alpha. Without the label a broker starts without `broker.rack`. `replica.selector.class` is `RackAwareReplicaSelector`, so a consumer that sets `client.rack` fetches from a replica in its own zone where it has one.
