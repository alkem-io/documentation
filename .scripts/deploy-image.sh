#!/usr/bin/env bash
# Moves the documentation site to an image and waits for it. A new pod that does not come up is taken back to the
# image that ran before; the old pod serves until the new one is ready. Uses the current kubectl context.
#
# usage: deploy-image.sh <image>
set -euo pipefail

image=${1:?usage: deploy-image.sh <image>}
deployment=alkemio-documentation-deployment
container=alkemio-documentation
k() { kubectl --request-timeout=30s -n default "$@"; }
# The wait has its own limit, longer than that of a request.
rollout() { kubectl -n default rollout status "deployment/$deployment" --timeout=5m; }

before=$(k get deployment "$deployment" -o jsonpath="{.spec.template.spec.containers[?(@.name=='$container')].image}")
[[ -n $before ]] || { echo "no container $container in $deployment" >&2; exit 1; }
echo "$before -> $image"

k set image "deployment/$deployment" "$container=$image"
if ! rollout; then
  echo "the new image did not come up" >&2
  k get pods -l app=alkemio-documentation >&2 || true
  k describe pods -l app=alkemio-documentation | sed -n '/^Events:/,/^Name:/p' >&2 || true
  k logs -l app=alkemio-documentation --tail=50 --prefix >&2 || true
  echo "back to $before" >&2
  k set image "deployment/$deployment" "$container=$before"
  rollout || true
  exit 1
fi
