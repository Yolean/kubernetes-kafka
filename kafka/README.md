## Kafka manifests

This setup runs the official [apache/kafka](https://hub.docker.com/r/apache/kafka) image, in KRaft mode without ZooKeeper. Each pod is both broker and controller, with a static quorum of all pods. [../native](../native/) switches brokers to [apache/kafka-native](https://hub.docker.com/r/apache/kafka-native).

Config is a `ConfigMap` that the image's own entrypoint reads at `/mnt/shared/config`, plus `KAFKA_*` env that it appends as properties: `KAFKA_NUM_PARTITIONS=1` is `num.partitions=1`. Settings that depend on the number of brokers, including the voter list, are env in [50kafka.yml](./50kafka.yml). An init container adds the pod's broker id, listeners and rack, see [10broker-config.yml](./10broker-config.yml) and [Rack awareness](#rack-awareness).

A caveat is that the `ConfigMap` isn't part of the `StatefulSet`s [rollout](https://kubernetes.io/docs/reference/generated/kubectl/kubectl-commands#rollout).

Reference docs for the version we use: [operations](https://kafka.apache.org/44/operations/), including [KRaft](https://kafka.apache.org/44/operations/kraft/), and the [Docker images](https://kafka.apache.org/44/getting-started/docker/).

## Listeners

| Listener | Port | Protocol | For |
|---|---|---|---|
| `INTERNAL` | 9091 | `SSL` with client certificates required with [../tls](../tls/), else `PLAINTEXT` | replication between brokers (`inter.broker.listener.name`), admin tools inside a broker pod |
| `PLAINTEXT` | 9092 | `PLAINTEXT` | clients without authentication; on by default, see [Without PLAINTEXT](#without-plaintext) |
| `CONTROLLER` | 9093 | as `INTERNAL` | the KRaft quorum |
| `OUTSIDE` | 9094 | `PLAINTEXT` | optional, see `OUTSIDE_HOST` in [10broker-config.yml](./10broker-config.yml), [../outside-node-address](../outside-node-address/) and [../outside-services](../outside-services/) |
| `CLIENT` | 9095 | `SASL_SSL` with [../tls](../tls/), else `SASL_PLAINTEXT`; SCRAM-SHA-512 | clients that authenticate, with [../client-sasl](../client-sasl/) |

`init.sh` in [10broker-config.yml](./10broker-config.yml) writes `listeners`, `advertised.listeners`, `listener.security.protocol.map` and the listeners' TLS and SASL settings from env on the `init-config` container, so these can't be set as env on the broker. `PLAINTEXT`, `INTERNAL` and `CLIENT` are advertised at the pod's FQDN, or `ADVERTISE_ADDR`, and `OUTSIDE` at `OUTSIDE_HOST`. `CONTROLLER` isn't advertised: the quorum uses the names in `controller.quorum.voters`. The readiness probe connects to `INTERNAL`, which every configuration has.

The brokers have no remote JMX: they don't set `JMX_PORT`. See [Metrics](#metrics).

## Rack awareness

`broker.rack` is the zone of the pod's node: the pod's `topology.kubernetes.io/zone` label, which the `init-config` container reads through the downward API, with no RBAC. Kubernetes copies that label from the node to the pod at binding from 1.35, where the feature gate `PodTopologyLabelsAdmission` ([KEP-4742](https://kep.k8s.io/4742)) is on by default; 1.33 and 1.34 have it as alpha. Without the label a broker starts without `broker.rack`, and `init-config` logs that. `replica.selector.class` is `RackAwareReplicaSelector`, so a consumer that sets `client.rack` fetches from a replica in its own zone where it has one.

Earlier revisions read the zone from the node object, which took `node-reader` from [../rbac-namespace-default](../rbac-namespace-default/). A cluster that has the label gets the same `broker.rack` as before. Nothing in the base reads nodes now: an `OUTSIDE` address from the node takes the component [../outside-node-address](../outside-node-address/), which has `node-reader` and `NODE_NAME`. A cluster that set `OUTSIDE_NODE_ADDRESS_TYPE` lists that component when it upgrades, or init-config logs that it has no `NODE_NAME` and the broker starts without `OUTSIDE`.

### Admin tools

Inside a broker container, over `INTERNAL`, with the client config that `init.sh` writes. It has the broker certificate when [../tls](../tls/) is used, so the same command works with and without TLS:

```
kubectl -n kafka exec kafka-0 -c broker -- bash -c '/opt/kafka/bin/kafka-topics.sh \
  --bootstrap-server $(cat /etc/kafka/pod/internal-bootstrap) --command-config /etc/kafka/pod/internal-client.properties --list'
```

`internal-bootstrap` holds the pod's `INTERNAL` address, `ADVERTISE_ADDR` or the pod's FQDN, port 9091. `kafka-metadata-quorum.sh describe --status` takes the same options. With `--bootstrap-controller` instead, give a name from `controller.quorum.voters`, port 9093: with [../tls](../tls/) the certificate covers those names.

## Options

The options are [kustomize components](https://kubectl.docs.kubernetes.io/guides/config_management/components/) and env on the StatefulSet. List the components under `components`, in the same kustomization that lists this base, or a variant of it, under `resources`:

```yaml
resources:
- github.com/Yolean/kubernetes-kafka/rbac-namespace-default/?ref=REF
- github.com/Yolean/kubernetes-kafka/kafka/?ref=REF
components:
- github.com/Yolean/kubernetes-kafka/tls/?ref=REF
- github.com/Yolean/kubernetes-kafka/client-sasl/?ref=REF
- github.com/Yolean/kubernetes-kafka/prometheus/?ref=REF
```

[../variants/sasl-ssl-cert-manager](../variants/sasl-ssl-cert-manager/) is an example with certificates from cert-manager. [test/listeners-docker.sh](./test/listeners-docker.sh) checks the rendered components and runs four combinations in Docker.

### Clients with SASL

[../client-sasl](../client-sasl/) sets `CLIENT_LISTENER=true` on `init-config`, which adds the `CLIENT` listener on 9095, and adds port 9095 to the broker container and to the `bootstrap` and `kafka` Services, where they exist. Clients authenticate with SCRAM-SHA-512. Without [../tls](../tls/) the listener is `SASL_PLAINTEXT`: SCRAM never sends the password, but records travel in clear and a party on the path can take over an authenticated connection.

A user, created from inside a broker, with the password on stdin so that it isn't in the exec's arguments. The password can't contain `,`, `]` or `=`, which `--add-config` would read as syntax; `openssl rand -hex 24` makes one:

```
printf '%s\n' "$PASSWORD" | kubectl -n kafka exec -i kafka-0 -c broker -- bash -c 'IFS= read -r PASSWORD; \
  /opt/kafka/bin/kafka-configs.sh --bootstrap-server $(cat /etc/kafka/pod/internal-bootstrap) \
  --command-config /etc/kafka/pod/internal-client.properties \
  --alter --entity-type users --entity-name app --add-config "SCRAM-SHA-512=[iterations=8192,password=$PASSWORD]"'
```

A client's config:

```
security.protocol=SASL_SSL
sasl.mechanism=SCRAM-SHA-512
sasl.jaas.config=org.apache.kafka.common.security.scram.ScramLoginModule required username="app" password="...";
# With SASL_SSL: the CA, ca.crt in the certificate's Secret
ssl.truststore.type=PEM
ssl.truststore.location=/path/to/ca.crt
```

This base has no authorizer, so an authenticated user may do anything. With the `StandardAuthorizer`, as env on the broker container, `super.users` must include the brokers themselves: `User:CN=kafka-broker`, the certificate's subject, with [../tls](../tls/), and `User:ANONYMOUS` without, which is then also everyone on `INTERNAL`, `CONTROLLER` and `PLAINTEXT`:

```yaml
        - name: KAFKA_AUTHORIZER_CLASS_NAME
          value: org.apache.kafka.metadata.authorizer.StandardAuthorizer
        - name: KAFKA_SUPER_USERS
          value: User:CN=kafka-broker
```

### TLS

[../tls](../tls/) mounts the Secret `kafka-broker-tls` at `/etc/kafka/tls` in `init-config` and the broker, and adds the `tls-reload` container. With the certificate there, `init.sh` makes `INTERNAL` and `CONTROLLER` `SSL`, with client certificates required, and `CLIENT` `SASL_SSL`.

The Secret is what a cert-manager `Certificate` writes, see [../variants/sasl-ssl-cert-manager/certificates.yaml](../variants/sasl-ssl-cert-manager/certificates.yaml):

- `tls-combined.pem`, from `additionalOutputFormats: [{type: CombinedPEM}]`: the private key, PKCS#8 (`privateKey.encoding: PKCS8`), followed by the certificate chain. It is the brokers' key store as it is.
- `ca.crt`: the CA that brokers and controllers require of each other, and that clients trust.
- One certificate for all brokers, as they mount the same Secret. Its `dnsNames` cover each broker's advertised name, `*.kafka.NAMESPACE.svc.cluster.local`, and the bootstrap names clients use.
- `usages` with both `server auth` and `client auth`: brokers present it as clients to each other and to the controllers.
- Its subject, such as `CN=kafka-broker`, is the brokers' principal.

Brokers verify the controllers' names against the certificate, so `KAFKA_CONTROLLER_QUORUM_VOTERS` must name them by a name it covers, such as `0@kafka-0.kafka.kafka.svc.cluster.local:9093`, not this base's `kafka-0.kafka`.

Kafka reads a key store when it starts, not when the file changes. `tls-reload` checks the mounted `tls-combined.pem` every minute (`RELOAD_INTERVAL_SECONDS`) and, when it has changed, and once when it starts, asks its broker to reload the key stores of `CLIENT`, `INTERNAL` and `CONTROLLER`: an AlterConfigs of each listener's `ssl.keystore.location` to the same path, over `INTERNAL`. The broker applies it when it reads the change from the metadata log, within seconds, and from then on new connections get the renewed certificate; established ones keep theirs. A renewed certificate must have the same subject and names, as Kafka refuses others (`ssl.allow.dn.changes`, `ssl.allow.san.changes`); a change of names takes a restart. The reload leaves `listener.name.*.ssl.keystore.location` as dynamic broker configs, so keep the mount path.

`ca.crt` is read only when the broker starts. Known gap: a CA with a new key needs every pod restarted together, and this repository has no procedure for it. The example's CA `Certificate` therefore keeps its key when cert-manager renews it (`rotationPolicy: Never`).

Switching a running cluster between `PLAINTEXT` and TLS changes the protocol of the quorum and of replication: during a rolling update the restarted pods can't reach the others. Restart all pods together instead, for example `kubectl -n kafka scale statefulset kafka --replicas=0`, wait for the pods to go, and apply, with the voters as FQDNs (see above). With the static quorum the topics and records stay, as [test/listeners-docker.sh](./test/listeners-docker.sh) `plaintext-to-tls` shows, with this base's voters before and FQDN voters after.

### Without PLAINTEXT

`PLAINTEXT_LISTENER=false` on `init-config` removes the listener on 9092, for when every client uses `CLIENT`:

```yaml
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: kafka
spec:
  template:
    spec:
      initContainers:
      - name: init-config
        env:
        - name: PLAINTEXT_LISTENER
          value: "false"
```

The `bootstrap` Service still has port 9092, with no listener behind it.

### Metrics

[../prometheus](../prometheus/) runs Prometheus' [JMX exporter](https://github.com/prometheus/jmx_exporter) as a Java agent in the broker, which reads the broker's metrics inside the JVM, and serves them on port 5556, named `metrics`, at `/metrics`. Among them are failed authentications per listener and network thread, `kafka_server_socket_server_metrics_failed_authentication{listener="CLIENT"}`, a counter, and the authorizer's denials, `kafka_server_plugins_authorization_denied_rate_per_minute{class="StandardAuthorizer",role="broker"}`. A Prometheus Operator `PodMonitor` selects `app: kafka` with `podMetricsEndpoints: [{port: metrics}]`. The pods also have the `prometheus.io/scrape` and `prometheus.io/port` annotations.

The agent's jar isn't in the image. The init container `jmx-exporter-agent` downloads it from the project's GitHub release and checks its sha256; set `JMX_EXPORTER_URL` and `JMX_EXPORTER_SHA256` on it to use a mirror. When the download fails, or takes more than 30 seconds, or the sha256 differs, it logs why and the broker starts without the agent. A cluster without egress turns the agent off, with no download, by `JMX_EXPORTER_ENABLED=false` on that init container:

```yaml
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: kafka
spec:
  template:
    spec:
      initContainers:
      - name: jmx-exporter-agent
        env:
        - name: JMX_EXPORTER_ENABLED
          value: "false"
```

The `metrics` port and the `prometheus.io/scrape` annotations stay, so a scrape then shows the brokers' targets down, as after a failed download.

The exporter's config is `config.yaml` in the ConfigMap `jmx-exporter`. Only on the JVM image, not [../native](../native/).

### Upgrading from an earlier revision

Earlier revisions of this base replicate over `PLAINTEXT` on 9092; this one over `INTERNAL` on 9091. Upgrading a running cluster from an earlier revision isn't covered.
