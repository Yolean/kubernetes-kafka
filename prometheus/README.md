# Export metrics to Prometheus

A [kustomize component](https://kubectl.docs.kubernetes.io/guides/config_management/components/) that runs Prometheus' [JMX exporter](https://github.com/prometheus/jmx_exporter) as a Java agent in the broker, with metrics on port 5556. The brokers have no remote JMX. `JMX_EXPORTER_ENABLED=false` on the init container `jmx-exporter-agent` turns the agent and its download off, for a cluster without egress. The `metrics` port and the scrape annotations stay, so scrapes then show the targets down. See [../kafka/README.md](../kafka/README.md#metrics).

## Consumer lag monitoring

See [Burrow](../linkedin-burrow)
or [Kafka Minion](../kminion/)

## Prometheus Operator

A `PodMonitor` that selects `app: kafka`, with `podMetricsEndpoints: [{port: metrics}]`.
