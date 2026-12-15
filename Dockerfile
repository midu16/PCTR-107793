# Generic PCTR-107793 replicator image.
# Build: podman build -t <registry>/pctr107793-replicator:latest -f Dockerfile .
FROM registry.access.redhat.com/ubi9/ubi-minimal:latest

RUN microdnf update -y && microdnf install -y python3 && microdnf clean all && \
    rm -rf /var/cache/dnf

WORKDIR /app
COPY traffic_gen.py node_tracer.py /app/
RUN chmod +x /app/traffic_gen.py /app/node_tracer.py

# Default path (plain UDP + IP_TTL) needs NO capabilities -> works under the
# 'restricted' SCC. The tracer only reads /proc (needs hostPID).
USER 1001
ENTRYPOINT ["python3", "/app/traffic_gen.py"]
CMD ["server"]
