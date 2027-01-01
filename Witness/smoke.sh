#!/bin/sh
# Starts a cantrip-witness image and checks that it runs without root, that its store program runs there, that root
# certificates are installed for HTTPS, and what it says about itself: smoke.sh IMAGE ARCH. It joins nothing. Used by
# .github/workflows/cantrip-witness.yml.
set -eu
image=$1
arch=$2
name="cantrip-witness-smoke-$arch"
[ "$(docker image inspect --format '{{.Architecture}}' "$image")" = "$arch" ] || { echo "the image isn't $arch"; exit 1; }
[ "$(docker image inspect --format '{{.Config.User}}' "$image")" = cantrip ] || { echo "the image runs as root"; exit 1; }
docker run --rm --platform "linux/$arch" --entrypoint /opt/cantrip/rqlited "$image" -version 2>&1 | grep -q 'rqlited v' || { echo "the store doesn't run"; exit 1; }
docker run -d --name "$name" --platform "linux/$arch" "$image" >/dev/null
trap 'docker rm -f "$name" >/dev/null' EXIT
tries=0
until health=$(docker exec "$name" bash -c 'exec 3<>/dev/tcp/127.0.0.1/7787; printf "GET /health HTTP/1.0\r\n\r\n" >&3; cat <&3' 2>/dev/null) && [ -n "$health" ]; do
  tries=$((tries + 1))
  [ "$tries" -lt 60 ] || { docker logs "$name"; echo "no answer on /health"; exit 1; }
  sleep 1
done
echo "$health"
echo "$health" | grep -q '"protocol": *1' || { echo "/health doesn't report its protocol"; exit 1; }
echo "$health" | grep -q 'witness' || { echo "/health doesn't say it is a witness"; exit 1; }
docker exec "$name" grep -q 'BEGIN CERTIFICATE' /etc/ssl/certs/ca-certificates.crt 2>/dev/null || { echo "root certificates are missing"; exit 1; }
