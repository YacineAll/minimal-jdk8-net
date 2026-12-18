# Kafka toolbox image for DEV / TEST only.
# Built FROM your internal Artifactory copy of confluentinc/cp-kafka,
# which already contains every kafka-* CLI tool (console producer/consumer,
# topics, consumer-groups, configs, perf tests...).
#
# Build:
#   docker build \
#     --build-arg REGISTRY=artifactory.mycompany.com/docker \
#     --build-arg CP_VERSION=7.9.0 \
#     -t artifactory.mycompany.com/docker/dev/kafka-toolbox:1.0.0 .

ARG REGISTRY=artifactory.mycompany.com/docker
ARG CP_VERSION=7.9.0
FROM ${REGISTRY}/confluentinc/cp-kafka:${CP_VERSION}

USER root

# Optional extras. Ignored if your network blocks the UBI package repos.
RUN (command -v microdnf >/dev/null 2>&1 \
      && microdnf install -y jq less \
      && microdnf clean all) \
    || echo "Skipping optional packages (jq, less)"

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
COPY kt            /usr/local/bin/kt
RUN chmod 0755 /usr/local/bin/entrypoint.sh /usr/local/bin/kt

# Keep the JVM small: CLI tools only, no broker.
ENV KAFKA_HEAP_OPTS="-Xms64m -Xmx512m" \
    KAFKA_CLIENT_CONFIG=/tmp/kafka/client.properties

# appuser (uid 1000) already exists in Confluent images
USER appuser
WORKDIR /tmp

# IMPORTANT: override the cp-kafka entrypoint, otherwise it tries to start a broker.
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["sleep", "infinity"]

