#!/bin/sh
# Starts a cantrip-member image and checks what it says about itself: smoke.sh IMAGE ARCH (amd64 or arm64).
# It joins nothing: no coordinator address is given. Used by .github/workflows/cantrip-member.yml.
set -eu
image=$1
arch=$2
name="cantrip-member-smoke-$arch"

built=$(docker image inspect --format '{{.Architecture}}' "$image")
[ "$built" = "$arch" ] || { echo "the image is $built, not $arch"; exit 1; }
[ "$(docker image inspect --format '{{.Config.User}}' "$image")" = cantrip ] || { echo "the image runs as root"; exit 1; }

probe=$(docker run --rm --platform "linux/$arch" "$image" probe)
echo "$probe"
echo "$probe" | grep -q "\"arch\": *\"$arch\"" || { echo "the probe doesn't say $arch"; exit 1; }
echo "$probe" | grep -q '"build": *"[^"]' || { echo "the probe doesn't name its build"; exit 1; }

docker run -d --name "$name" --platform "linux/$arch" "$image" >/dev/null
trap 'docker rm -f "$name" >/dev/null' EXIT
tries=0
until health=$(docker exec "$name" wget -qO- http://127.0.0.1:7787/health 2>/dev/null); do
  tries=$((tries + 1))
  [ "$tries" -lt 60 ] || { docker logs "$name"; echo "no answer on /health"; exit 1; }
  sleep 1
done
echo "$health"
echo "$health" | grep -q '"protocol": *1' || { echo "/health doesn't report its protocol"; exit 1; }
