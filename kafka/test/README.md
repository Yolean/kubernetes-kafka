## An ad-hoc testing pattern

Tests are based on the [kube-test](https://github.com/Yolean/kube-test) concept.
Like the rest of this repo they have `kubectl` as the only local dependency.

Run self-tests or not. They do generate some load, but indicate if the platform is working or not.
 * To include tests, replace `apply -f` with `apply -R -f` in your `kubectl`s above.
 * Anything that isn't READY in `kubectl get pods -l test-type=readiness --namespace=test-kafka` is a failed test.

## Listeners in Docker

[listeners-docker.sh](./listeners-docker.sh) needs `docker` and `kubectl`, not a cluster. It checks what the components render, then runs three brokers the way the StatefulSet runs them, with `init.sh` and the scripts from the ConfigMaps, once for each option: the default, [../../client-sasl](../../client-sasl/) without TLS, and with [../../tls](../../tls/), its certificate reload and [../../prometheus](../../prometheus/), and a cluster switched from the default to TLS by stopping all brokers. It checks produce and consume, replication, the listeners' protocols, that `INTERNAL` and `CONTROLLER` refuse a client without the brokers' certificate, and that a renewed certificate is served after the reload.
