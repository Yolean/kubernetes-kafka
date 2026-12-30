# Authenticated and encrypted

A [kustomize component](https://kubectl.docs.kubernetes.io/guides/config_management/components/) for the brokers in [../kafka](../kafka/), as in [variants/scale-3](../variants/scale-3/):

| Listener | Port | For | |
| --- | --- | --- | --- |
| `CLIENT` | 9095 | clients | TLS, with a SASL SCRAM-SHA-512 user |
| `INTERNAL` | 9091 | replication and admin tools | mutual TLS |
| `CONTROLLER` | 9093 | the KRaft quorum | mutual TLS |

- There is no other listener, so nothing connects without a credential. All of them take TLS 1.3 only.
- A user can do only what an ACL allows. A denied operation is logged by its broker, with the principal and the resource.
- [server.properties](./server.properties) has every setting, and replaces the one in `../kafka`.

It needs [cert-manager](https://cert-manager.io/) with [additionalOutputFormats](https://cert-manager.io/docs/reference/annotations/#additional-output-formats), the JVM image except in [scale-1-native](#one-broker-on-the-native-image), and the namespace `kafka`: in another namespace, change the names in [certificates.yaml](./certificates.yaml).

[test.sh](./test.sh) creates the variant on a throwaway cluster, and checks the above.

## Change it

In a kustomization of your own. For example two settings and the brokers' size, where the settings are args that win over the file ([Changing settings](../kafka/README.md#changing-settings)):

```yaml
namespace: kafka
resources:
- github.com/Yolean/kubernetes-kafka/variants/scale-3/?ref=REF
patches:
- path: size.yaml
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
    - op: add
      path: /spec/template/spec/containers/0/args/-
      value: --override=super.users=User:CN=kafka-broker;User:admin
```

For one broker, use [variants/scale-1](../variants/scale-1/).

## One broker on the native image

[variants/scale-1-native](../variants/scale-1-native/), for local clusters. Listeners, logins and ACLs are the same. What differs:

- The native broker takes no `--override`, so the variant has a `server.properties` of its own. Keep it in step with the one here. `super.users` is the env `SUPER_USERS` of the broker container.
- Its image has no Kafka tools. Run them in the container `tls-reload`.
- It starts in about 2 seconds instead of 6, and holds about 200 MiB instead of 340. Encrypted traffic is slower, about 8 MB/s written instead of 32 with one producer, as the image doesn't use the CPU's AES instructions.

## A plaintext listener beside them

[variants/scale-1-plain](../variants/scale-1-plain/), for a local cluster whose clients don't all log in yet. It is [variants/scale-1](../variants/scale-1/) and a listener more, on the JVM image:

| Listener | Port | For | |
| --- | --- | --- | --- |
| `PLAINTEXT` | 9092 | clients without a login | no TLS, as `User:ANONYMOUS` |

- `User:ANONYMOUS` is a super user, so any client that reaches 9092 can do anything. The other listeners are as above.
- `super.users` is the env `SUPER_USERS` of the broker container, as on the native variant, with `User:ANONYMOUS` appended.
- Applying [variants/scale-1](../variants/scale-1/), or [variants/scale-1-native](../variants/scale-1-native/), to the same cluster removes the listener. The brokers restart and keep their data.

## Admin tools

Over `INTERNAL`, inside a broker container, or `-c tls-reload` when the broker is native:

```
kubectl -n kafka exec kafka-0 -c broker -- bash -c '/opt/kafka/bin/kafka-topics.sh \
  --bootstrap-server $(hostname -f):9091 --command-config /etc/kafka/internal-client.properties --list'
```

## Users

A user, with the password on stdin so that it isn't in the exec's arguments. The password can't contain `,`, `]` or `=`, which `--add-config` would read as syntax; `openssl rand -hex 24` makes one:

```
printf '%s\n' "$PASSWORD" | kubectl -n kafka exec -i kafka-0 -c broker -- bash -c 'IFS= read -r PASSWORD; \
  /opt/kafka/bin/kafka-configs.sh --bootstrap-server $(hostname -f):9091 \
  --command-config /etc/kafka/internal-client.properties \
  --alter --entity-type users --entity-name app --add-config "SCRAM-SHA-512=[iterations=8192,password=$PASSWORD]"'
```

Then its ACLs, with `kafka-acls.sh` in the same way. A client's config:

```
bootstrap.servers=bootstrap.kafka.svc.cluster.local:9095
security.protocol=SASL_SSL
sasl.mechanism=SCRAM-SHA-512
sasl.jaas.config=org.apache.kafka.common.security.scram.ScramLoginModule required username="app" password="...";
# The CA, ca.crt in the Secret kafka-broker-tls
ssl.truststore.type=PEM
ssl.truststore.location=/path/to/ca.crt
```

## The certificate

One certificate for all brokers, in the Secret `kafka-broker-tls`, from a CA that signs nothing else: brokers trust every certificate from it as a broker, and `super.users` has its subject. So don't use a shared `ClusterIssuer`.

Kafka reads a key store when it starts, not when the file changes. The `tls-reload` container checks it every `RELOAD_INTERVAL_SECONDS`, and asks its broker to reload the key stores when it has changed. New connections then get the renewed certificate, and established ones keep theirs. A renewed certificate must have the same subject and names, as Kafka refuses others; a change of names takes a restart. The reload leaves the key store locations as dynamic broker configs, so keep the mount path.

`ca.crt` is read only when a broker starts. A CA with a new key takes every pod restarted together, hence `rotationPolicy: Never` on the CA.
