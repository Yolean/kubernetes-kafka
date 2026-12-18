# Clients with SASL

A [kustomize component](https://kubectl.docs.kubernetes.io/guides/config_management/components/) that adds the `CLIENT` listener on 9095, for clients that authenticate with SASL SCRAM-SHA-512. It sets `CLIENT_LISTENER=true` on `init-config`, where `init.sh` in [../kafka/10broker-config.yml](../kafka/10broker-config.yml) adds the listener, and adds port 9095 to the broker container and to the `bootstrap` and `kafka` Services.

With [../tls](../tls/) the listener is `SASL_SSL`. Without it, `SASL_PLAINTEXT`: SCRAM never sends the password, but records travel in clear and a party on the path can take over an authenticated connection.

## Use

List it under `components`, in the kustomization that lists the base under `resources`:

```yaml
resources:
- github.com/Yolean/kubernetes-kafka/kafka/?ref=REF
components:
- github.com/Yolean/kubernetes-kafka/tls/?ref=REF
- github.com/Yolean/kubernetes-kafka/client-sasl/?ref=REF
```

## Users

A user, created from inside a broker, with the password on stdin so that it isn't in the exec's arguments. The password can't contain `,`, `]` or `=`, which `--add-config` would read as syntax; `openssl rand -hex 24` makes one. With [../tls](../tls/), over `INTERNAL`:

```
printf '%s\n' "$PASSWORD" | kubectl -n kafka exec -i kafka-0 -c broker -- bash -c 'IFS= read -r PASSWORD; \
  /opt/kafka/bin/kafka-configs.sh --bootstrap-server $(hostname -f):9091 \
  --command-config /etc/kafka/internal-client.properties \
  --alter --entity-type users --entity-name app --add-config "SCRAM-SHA-512=[iterations=8192,password=$PASSWORD]"'
```

Without it, `--bootstrap-server localhost:9092` and no `--command-config`.

A client's config:

```
security.protocol=SASL_SSL
sasl.mechanism=SCRAM-SHA-512
sasl.jaas.config=org.apache.kafka.common.security.scram.ScramLoginModule required username="app" password="...";
# With SASL_SSL: the CA, ca.crt in the certificate's Secret
ssl.truststore.type=PEM
ssl.truststore.location=/path/to/ca.crt
```

## Authorization

The base has no authorizer, so an authenticated user may do anything, as may every client of `PLAINTEXT` and `OUTSIDE`. With the `StandardAuthorizer`, `super.users` must include the brokers themselves: `User:CN=kafka-broker`, the certificate's subject, with [../tls](../tls/). Without it the brokers are `User:ANONYMOUS`, which is then also everyone on `PLAINTEXT`, `OUTSIDE` and `CONTROLLER`. With the JVM image:

```yaml
patches:
- target:
    kind: StatefulSet
    name: kafka
  patch: |-
    - op: add
      path: /spec/template/spec/containers/0/args/-
      value: --override
    - op: add
      path: /spec/template/spec/containers/0/args/-
      value: authorizer.class.name=org.apache.kafka.metadata.authorizer.StandardAuthorizer
    - op: add
      path: /spec/template/spec/containers/0/args/-
      value: --override
    - op: add
      path: /spec/template/spec/containers/0/args/-
      value: super.users=User:CN=kafka-broker
```

Then grant users access with `kafka-acls.sh`, over `INTERNAL` as above.
