# cantrip-member: the optional Linux member (docs/distributed-control-plane.md section 5).
# Build context: Clients/CantripGatewayMac/windows after `npm run build:member`.
# Multi-arch: docker buildx build --platform linux/amd64,linux/arm64 -f member/Dockerfile .
FROM node:22-alpine
RUN addgroup -S cantrip && adduser -S -G cantrip -h /data cantrip \
 && mkdir -p /data /opt/cantrip && chown cantrip:cantrip /data
COPY dist-member/cantrip-member.cjs /opt/cantrip/cantrip-member.cjs
USER cantrip
ENV CANTRIP_MEMBER_DIR=/data CANTRIP_MEMBER_PORT=7787 NODE_ENV=production
VOLUME ["/data"]
EXPOSE 7787
HEALTHCHECK --interval=30s --timeout=5s CMD wget -qO- http://127.0.0.1:7787/health >/dev/null || exit 1
ENTRYPOINT ["node", "/opt/cantrip/cantrip-member.cjs"]
CMD ["run"]
