# TLS

A [kustomize component](https://kubectl.docs.kubernetes.io/guides/config_management/components/) that encrypts the brokers' traffic with the certificate in the Secret `kafka-broker-tls`:

- `INTERNAL` on 9091, for replication and admin tools, and `CONTROLLER` on 9093, the KRaft quorum, are `SSL` with client certificates required: brokers and controllers accept only peers with a certificate from the same CA.
- `CLIENT` on 9095, with [../client-sasl](../client-sasl/), is `SASL_SSL`.
- `PLAINTEXT` on 9092 and `OUTSIDE` on 9094 stay as they are, see [Without unauthenticated listeners](#without-unauthenticated-listeners).

The component mounts the Secret at `/etc/kafka-tls` and appends the listeners' settings to the broker's args as `--override`s ([../kafka/README.md](../kafka/README.md#changing-settings)), so it works with the JVM image only, not with [../native](../native/).

## Use

List it under `components`, in the kustomization that lists the base under `resources`, together with a `Certificate`. [../client-sasl](../client-sasl/) includes this component: list one of them, as listing both can put this one's listeners last.

```yaml
namespace: kafka
resources:
- github.com/Yolean/kubernetes-kafka/kafka/?ref=REF
- certificates.yaml
components:
- github.com/Yolean/kubernetes-kafka/tls/?ref=REF
```

## The certificate

The Secret is what a cert-manager `Certificate` writes, for example `certificates.yaml` with a CA of its own:

The brokers trust every certificate their CA signs, as a broker and controller, and with an authorizer as a super user if its subject is the brokers'. So the CA must sign nothing but the brokers' certificate: not a shared `ClusterIssuer`.

```yaml
apiVersion: cert-manager.io/v1
kind: Issuer
metadata:
  name: kafka-selfsigned
spec:
  selfSigned: {}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: kafka-ca
spec:
  isCA: true
  commonName: kafka-ca
  secretName: kafka-ca
  duration: 87600h
  privateKey:
    algorithm: ECDSA
    size: 256
    # Brokers read ca.crt only when they start
    rotationPolicy: Never
  issuerRef:
    name: kafka-selfsigned
    kind: Issuer
---
apiVersion: cert-manager.io/v1
kind: Issuer
metadata:
  name: kafka-ca
spec:
  ca:
    secretName: kafka-ca
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: kafka-broker
spec:
  secretName: kafka-broker-tls
  commonName: kafka-broker
  dnsNames:
  # The names in controller.quorum.voters
  - kafka-0.kafka
  - kafka-1.kafka
  - kafka-2.kafka
  # The advertised INTERNAL and CLIENT names, the pods' FQDNs
  - "*.kafka.kafka.svc.cluster.local"
  - bootstrap.kafka.svc.cluster.local
  - bootstrap.kafka
  usages:
  - digital signature
  - key encipherment
  - server auth
  - client auth
  privateKey:
    algorithm: ECDSA
    size: 256
    encoding: PKCS8
    rotationPolicy: Always
  additionalOutputFormats:
  - type: CombinedPEM
  issuerRef:
    name: kafka-ca
    kind: Issuer
```

What the brokers need of it:

- `tls-combined.pem`, from `additionalOutputFormats: [{type: CombinedPEM}]`, the PKCS#8 key and the chain. It is the brokers' key store as it is.
- `ca.crt`, the CA that brokers and controllers require of each other, and that clients trust.
- One certificate for all pods, as they mount the same Secret, with both `server auth` and `client auth`: brokers present it as clients to each other and to the controllers.
- Its subject, here `CN=kafka-broker`, is the brokers' principal, for `super.users` with an authorizer, see [../client-sasl](../client-sasl/).
- `dnsNames` with every name in `controller.quorum.voters`, `kafka-N.kafka` in this base and its variants, and each pod's FQDN under the `kafka` Service in the namespace, at which `INTERNAL` and `CLIENT` are advertised.

## Admin tools

Over `INTERNAL`, inside a broker container, with `internal-client.properties`, which this component adds to the ConfigMap `broker-config`:

```
kubectl -n kafka exec kafka-0 -c broker -- bash -c '/opt/kafka/bin/kafka-topics.sh \
  --bootstrap-server $(hostname -f):9091 --command-config /etc/kafka/internal-client.properties --list'
```

## Renewal

Kafka reads a key store when it starts, not when the file changes. The `tls-reload` container checks `tls-combined.pem` every `RELOAD_INTERVAL_SECONDS`, and when it has changed, and once when it starts, asks its broker over `INTERNAL` to reload the key stores of its listeners: an AlterConfigs of each `listener.name.*.ssl.keystore.location` in its env `CONFIGS` to the path it already has. [../client-sasl](../client-sasl/) adds `CLIENT`'s. New connections then get the renewed certificate on `INTERNAL`, `CONTROLLER` and `CLIENT`. Established ones keep theirs.

A renewed certificate must have the same subject and names, as Kafka refuses others; a change of names takes a restart. The reload leaves the key store locations as dynamic broker configs, so keep the mount path.

`ca.crt` is read only when a broker starts. A CA with a new key takes every pod restarted together, hence `rotationPolicy: Never` on the CA above.

## Only TLS 1.3

Kafka allows TLS 1.2 and 1.3. `ssl.enabled.protocols=TLSv1.3`, as an `--override` or in your own `server.properties` ([../kafka/README.md](../kafka/README.md#changing-settings)), limits every listener to 1.3.

## Without unauthenticated listeners

Your own `--override`s of the three listener settings, after the component's, remove `PLAINTEXT` on 9092 and `OUTSIDE` on 9094. Clients then use `CLIENT` from [../client-sasl](../client-sasl/):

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
      value: listeners=CONTROLLER://:9093,INTERNAL://:9091,CLIENT://:9095
    - op: add
      path: /spec/template/spec/containers/0/args/-
      value: --override
    - op: add
      path: /spec/template/spec/containers/0/args/-
      value: advertised.listeners=INTERNAL://:9091,CLIENT://:9095
    - op: add
      path: /spec/template/spec/containers/0/args/-
      value: --override
    - op: add
      path: /spec/template/spec/containers/0/args/-
      value: listener.security.protocol.map=CONTROLLER:SSL,INTERNAL:SSL,CLIENT:SASL_SSL
```

The readiness probe is on `INTERNAL` with this component. The `bootstrap` and `kafka` Services keep port 9092, with no listener behind it.

## Switching a running cluster

With TLS the quorum and replication change protocol and port, so during a rolling update the restarted pods can't reach the others. Scale the StatefulSet to 0, wait for the pods to go, and apply with the component.
