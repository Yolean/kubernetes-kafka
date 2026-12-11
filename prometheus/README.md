# Export metrics to Prometheus

A [kustomize component](https://kubectl.docs.kubernetes.io/guides/config_management/components/) that runs Prometheus' [JMX exporter](https://github.com/prometheus/jmx_exporter) as a Java agent in the broker, with metrics on port 5556. The brokers have no remote JMX. See [../kafka/README.md](../kafka/README.md#metrics).

## Consumer lag monitoring

See [Burrow](../linkedin-burrow)
or [Kafka Minion](../kminion/)

## Prometheus Operator

A `PodMonitor` that selects `app: kafka`, with `podMetricsEndpoints: [{port: metrics}]`.
