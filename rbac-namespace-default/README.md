## Minimum RBAC

If your cluster requires RBAC, apply this folder to enable additional features in [kafka](../kafka/) broker-config.

It has the `pod-labler` Role, with which init-config labels its pod `kafka-broker-id`, which [../outside-services](../outside-services/) select, and `kafka-broker-rack`. Reading nodes, for an `OUTSIDE` address from the node, is in [../outside-node-address](../outside-node-address/).
