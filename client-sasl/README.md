# Clients with SASL

A [kustomize component](https://kubectl.docs.kubernetes.io/guides/config_management/components/) that adds the `CLIENT` listener on 9095, `SASL_SSL`, for clients that authenticate with SASL SCRAM-SHA-512. It includes [../tls](../tls/), so list only this one. It appends the listener's settings to the broker's args as `--override`s, after tls's ([../kafka/README.md](../kafka/README.md#changing-settings)), so it works with the JVM image only. It adds port 9095 to the broker container and to the `bootstrap` and `kafka` Services, and `CLIENT`'s key store to `tls-reload`'s.

## Use

List it under `components`, in the kustomization that lists the base under `resources`:

```yaml
resources:
- github.com/Yolean/kubernetes-kafka/kafka/?ref=REF
- certificates.yaml
components:
- github.com/Yolean/kubernetes-kafka/client-sasl/?ref=REF
```

`certificates.yaml` as in [../tls](../tls/README.md#the-certificate).

## Users

A user, created from inside a broker over `INTERNAL`, with the password on stdin so that it isn't in the exec's arguments. The password can't contain `,`, `]` or `=`, which `--add-config` would read as syntax; `openssl rand -hex 24` makes one:

```
printf '%s\n' "$PASSWORD" | kubectl -n kafka exec -i kafka-0 -c broker -- bash -c 'IFS= read -r PASSWORD; \
  /opt/kafka/bin/kafka-configs.sh --bootstrap-server $(hostname -f):9091 \
  --command-config /etc/kafka/internal-client.properties \
  --alter --entity-type users --entity-name app --add-config "SCRAM-SHA-512=[iterations=8192,password=$PASSWORD]"'
```

A client's config:

```
security.protocol=SASL_SSL
sasl.mechanism=SCRAM-SHA-512
sasl.jaas.config=org.apache.kafka.common.security.scram.ScramLoginModule required username="app" password="...";
# The CA, ca.crt in the certificate's Secret
ssl.truststore.type=PEM
ssl.truststore.location=/path/to/ca.crt
```

## Authorization

The base has no authorizer, so an authenticated user may do anything, as may every client of `PLAINTEXT` and `OUTSIDE`. With the `StandardAuthorizer`, `super.users` must include the brokers themselves: `User:CN=kafka-broker`, the certificate's subject. As `--override`s or in your own `server.properties` ([../kafka/README.md](../kafka/README.md#changing-settings)):

```
authorizer.class.name=org.apache.kafka.metadata.authorizer.StandardAuthorizer
super.users=User:CN=kafka-broker
```

Then grant users access with `kafka-acls.sh`, over `INTERNAL` as above.
