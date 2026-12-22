# Kafka toolbox (DEV / TEST)

A pod with every Kafka CLI tool already set up for your SASL_SSL cluster
(keystore + truststore + key password). Use it to inject test data, read topics,
and check consumer lag while you test a new development end to end.

## 1. Build and push

```bash
docker build \
  --build-arg REGISTRY=artifactory.mycompany.com/docker \
  --build-arg CP_VERSION=7.9.0 \
  -t artifactory.mycompany.com/docker/dev/kafka-toolbox:1.0.0 .
docker push artifactory.mycompany.com/docker/dev/kafka-toolbox:1.0.0
```

Use a `CP_VERSION` tag that exists under `confluentinc/cp-kafka/` in Artifactory.
Pick the same major version as your brokers if you can.

## 2. Deploy

Edit `k8s/kafka-toolbox.yaml` (bootstrap servers, SASL mechanism, image, secrets), then run:

```bash
kubectl apply -f k8s/kafka-toolbox.yaml
kubectl -n dev exec -it deploy/kafka-toolbox -- bash
kt check
```

## 3. Everyday commands

| Goal | Command |
|---|---|
| Test connection/auth | `kt check` |
| List topics | `kt topics` |
| Topic details | `kt describe orders` |
| Count messages | `kt offsets orders` |
| Type messages by hand | `kt produce orders` |
| Messages with keys | `kt produce orders -k '\|'` then `key\|{"json":1}` |
| Inject a file | `kt produce-file orders /data/orders.jsonl` |
| Inject with keys | `kt produce-file orders /data/orders-with-keys.txt -k '\|'` |
| Watch new messages live | `kt consume orders` |
| Last 20 from start | `kt consume orders -b -n 20` |
| Read at an offset | `kt consume orders -p 0 -o 1500 -n 10` |
| Did my app consume it? | `kt lag my-app-group` |
| Load test | `kt perf orders-test 100000 1024 5000` |

Copy a test file into the pod:
`kubectl -n dev cp ./payload.jsonl kafka-toolbox-xxxx:/tmp/payload.jsonl`

## Full pipeline test (example)

```bash
kt consume orders-out &            # 1. watch the OUTPUT topic of your app
kt produce-file orders-in /data/orders.jsonl   # 2. inject into the INPUT topic
kt lag my-new-service              # 3. lag back to 0 = your app consumed everything
```

## Safety rules

- Use DEV/TEST credentials only, and an ACL user limited to test topics.
- Never consume with `-g <your-app-group>`. That steals partitions from your app
  and moves its offsets. Leaving `-g` out gives a throwaway group.
- Scale the pod to 0 when you don't need it:
  `kubectl -n dev scale deploy/kafka-toolbox --replicas=0`


rm -rf rpmdb

docker build --no-cache --progress=plain - <<'EOF'
FROM docker.artifactory-dogen.group.echonet/confluentinc/cp-kafka:8.4.1-3-ubi9 AS target
FROM docker.artifactory-dogen.group.echonet/ubi9/ubi:9.5
COPY --from=target / /target
RUN echo "Packages: $(rpm --root /target -qa | wc -l)"; \
    rpm --root /target -qa | grep -i brotli || echo "NO BROTLI RPM REGISTERED"
EOF
