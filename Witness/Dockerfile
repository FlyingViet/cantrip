# cantrip-witness in a container (docs/distributed-control-plane.md section 5.1), for a NAS or a home server.
# Build context: .build/cluster-store/witness after `Scripts/cluster-store --witness linux-amd64 linux-arm64`.
# Its own address isn't one the other voters can reach, so CANTRIP_WITNESS_ADDRESS names the host's (address:7788),
# or the container uses the host's network.
FROM debian:12-slim
ARG TARGETARCH
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates && rm -rf /var/lib/apt/lists/*
RUN useradd --system --home-dir /data cantrip && mkdir /data && chown cantrip /data
COPY linux-${TARGETARCH}/cantrip-witness linux-${TARGETARCH}/rqlited /opt/cantrip/
USER cantrip
ENV CANTRIP_WITNESS_DIR=/data
VOLUME ["/data"]
EXPOSE 7787 7788
HEALTHCHECK --interval=30s --timeout=5s CMD ["bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/7787"]
ENTRYPOINT ["/opt/cantrip/cantrip-witness"]
CMD ["run"]
