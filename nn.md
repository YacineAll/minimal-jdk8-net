# Kafka toolbox (DEV / TEST), two clusters: legacy + on-premise

A pod with every Kafka CLI tool already set up for **both** of your SASL_SSL clusters.
Each cluster has its own bootstrap servers, SASL user, keystore, truststore and key password.
Use it to inject test data, read topics and check consumer lag on either cluster.

## 1. Build and push

Build for your cluster's architecture (amd64), even from an Apple Silicon Mac:

```bash
docker build --pull --no-cache --platform linux/amd64 \
  --build-arg CP_VERSION=8.4.1-3-ubi9 \
  -t docker.artifactory-dogen.group.echonet/<your-repo>/pds-kafka-tools:1.1.0 .

jf docker scan docker.artifactory-dogen.group.echonet/<your-repo>/pds-kafka-tools:1.1.0 \
  --watches "watche-docker-malicious,<full CVE watch name>"

docker push docker.artifactory-dogen.group.echonet/<your-repo>/pds-kafka-tools:1.1.0
```

## 2. Configure the two clusters

Everything is in `k8s/kafka-toolbox.yaml`:

| What | legacy | on-premise |
|---|---|---|
| Name used by `kt` | `legacy` | `onprem` |
| Settings prefix | `LEGACY_...` | `ONPREM_...` |
| Bootstrap servers | `LEGACY_BOOTSTRAP_SERVERS` | `ONPREM_BOOTSTRAP_SERVERS` |
| SASL mechanism | `LEGACY_SASL_MECHANISM` | `ONPREM_SASL_MECHANISM` |
| Certificate files | Secret `kafka-toolbox-legacy-certs` mounted at `/etc/kafka/secrets/legacy` | Secret `kafka-toolbox-onprem-certs` mounted at `/etc/kafka/secrets/onprem` |
| User and passwords | Secret `kafka-toolbox-legacy-credentials` | Secret `kafka-toolbox-onprem-credentials` |

- `KAFKA_CLUSTERS: "legacy onprem"` lists the clusters.
- `KT_DEFAULT_CLUSTER` picks the cluster `kt` uses when you don't say.
- If both clusters use the **same** certificates, point both `*_LOCATION` settings at the same
  files and mount only one Secret.

### Available settings per cluster (replace `X` with `LEGACY` or `ONPREM`)

| Setting | Default | Meaning |
|---|---|---|
| `X_BOOTSTRAP_SERVERS` | required | Broker list |
| `X_SECURITY_PROTOCOL` | `SASL_SSL` | Security protocol |
| `X_SASL_MECHANISM` | `SCRAM-SHA-512` | `PLAIN`, `SCRAM-SHA-256` or `SCRAM-SHA-512` |
| `X_SASL_USERNAME` / `X_SASL_PASSWORD` | required | SASL user (or give a full `X_SASL_JAAS_CONFIG`) |
| `X_SSL_TRUSTSTORE_LOCATION` / `_PASSWORD` / `_TYPE` | type `JKS` | Truststore |
| `X_SSL_KEYSTORE_LOCATION` / `_PASSWORD` / `_TYPE` | type `JKS` | Keystore (client certificate) |
| `X_SSL_KEY_PASSWORD` | keystore password | Key password |
| `X_SSL_ENDPOINT_IDENTIFICATION_ALGORITHM` | not set | Set to `""` only if broker certificates don't match their hostnames (dev only) |
| `X_KAFKA_EXTRA_PROPERTIES` | empty | Any extra client properties, one per line |

### Adding a third cluster later

Add its name to `KAFKA_CLUSTERS` (for example `"legacy onprem cloud"`), add the `CLOUD_...`
settings, its Secrets and volume. You don't need to change the image.

## 3. Deploy and connect

```bash
kubectl apply -f k8s/kafka-toolbox.yaml
kubectl -n dev logs deploy/kafka-toolbox     # shows "Cluster 'legacy' ready" / "Cluster 'onprem' ready"
kubectl -n dev exec -it deploy/kafka-toolbox -- bash
kt check-all
```

## 4. Choosing the cluster

Every command first prints the cluster it runs on, for example
`>>> cluster: legacy (legacy-kafka-1...:9093)`. Check it before producing data.

| Goal | Command |
|---|---|
| List clusters (`*` = current) | `kt clusters` |
| Switch the current cluster | `kt use legacy` |
| Run one command on another cluster | `kt -c onprem topics` |
| Test both clusters | `kt check-all` |

## 5. Everyday commands

They all run on the current cluster, or on the one you give with `-c`.

| Goal | Command |
|---|---|
| Test connection/auth | `kt check` |
| List topics | `kt -c legacy topics` |
| Topic details | `kt describe orders` |
| Count messages | `kt offsets orders` |
| Type messages by hand | `kt -c onprem produce orders` |
| Messages with keys | `kt produce orders -k '\|'` then `key\|{"json":1}` |
| Inject a file | `kt -c onprem produce-file orders /data/orders.jsonl` |
| Watch new messages live | `kt -c legacy consume orders` |
| Last 20 from start | `kt consume orders -b -n 20` |
| Read at an offset | `kt consume orders -p 0 -o 1500 -n 10` |
| Did my app consume it? | `kt -c onprem lag my-app-group` |
| Load test | `kt perf orders-test 100000 1024 5000` |

## Testing a pipeline that crosses both clusters

For example, when data goes from legacy to on-premise through a replicator or a bridge app:

```bash
kt -c onprem consume orders-replicated &           # 1. watch the target on onprem
kt -c legacy produce-file orders /data/orders.jsonl  # 2. inject on legacy
kt -c onprem lag my-bridge-group                     # 3. check the consumer that moves the data
kt -c legacy offsets orders; kt -c onprem offsets orders-replicated   # 4. compare counts
```

## Safety rules

- Use DEV/TEST credentials only, with a separate ACL user per cluster.
- Look at the `>>> cluster:` line before producing.
- Never consume with `-g <your-app-group>`. That steals partitions from your app.
- Scale to 0 when you don't need it: `kubectl -n dev scale deploy/kafka-toolbox --replicas=0`.
