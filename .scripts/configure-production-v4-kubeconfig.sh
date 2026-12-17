#!/usr/bin/env bash
set -euo pipefail
#
# Generate a kubeconfig for the Scaleway production-v4 cluster (it serves alkem.io) on the runner.
#
# Mirrors .scripts/configure-acceptance-v3-kubeconfig.sh. Keep the two in step:
# they differ only in their pinned target UUIDs, profile filename and the application id: here it is the
# variable SCW_APPLICATION_ID of the GitHub environment (seed-production-v4-environment.sh sets it), and the
# credential must belong to it.
#
# WHY auth-method=cli AND NOT legacy: these clusters issue credentials through
# an `exec` plugin that shells out to the scw CLI. An earlier revision of this
# script asked for `auth-method=legacy` to get a self-contained static-token
# kubeconfig instead. That endpoint rejects the Project-scoped
# KubernetesReadOnly policy the deployer application carries:
#
#   scw k8s kubeconfig get … auth-method=legacy
#     -> insufficient permissions
#
# so the deploy failed before reaching the cluster. This script installs the
# CLI and a job-local mode-0600 profile instead, which makes the generated
# kubeconfig portable for the lifetime of the runner job without asking
# Scaleway for a privileged legacy kubeconfig.
#
# TARGET FENCE: the cluster, Project, region and deployer group are pinned below and asserted before anything
# is applied, so an environment that names something else fails closed.
#
# Secrets are consumed from the environment and never echoed. Do not add
# `set -x` here, and do not print $HOME/.kube/config.

: "${RUNNER_TEMP:?RUNNER_TEMP is required}"
: "${HOME:?HOME is required}"
: "${GITHUB_PATH:?GITHUB_PATH is required}"
: "${SCW_ACCESS_KEY:?SCW_ACCESS_KEY is required}"
: "${SCW_SECRET_KEY:?SCW_SECRET_KEY is required}"
: "${SCW_APPLICATION_ID:?SCW_APPLICATION_ID is required}"
: "${SCW_CLUSTER_ID:?SCW_CLUSTER_ID is required}"
: "${SCW_PROJECT_ID:?SCW_PROJECT_ID is required}"
: "${SCW_ORGANIZATION_ID:?SCW_ORGANIZATION_ID is required}"
: "${SCW_REGION:?SCW_REGION is required}"

readonly target_cluster=92a8c41d-1b69-4da5-9950-4a29775b2c9b
readonly target_project=fa8dd1ed-06b7-4f75-8b1a-c25df3c025d3
readonly target_region=nl-ams
readonly target_endpoint=https://92a8c41d-1b69-4da5-9950-4a29775b2c9b.api.k8s.nl-ams.scw.cloud:6443
readonly target_deployer_group=scaleway:group:843e2ef5-443d-4eb7-a0a9-e2902326f2f8
readonly target_admin_group=scaleway:group:5a40c725-d36c-408d-952f-2a7be410018c
readonly kubectl_request_timeout=30s
# scaleway-cli v2.59.0 linux/amd64 — same pin as infrastructure-operations.
readonly scw_cli_sha256=e9606386ddbf7885f06d5d585d04356559039c55252bf2abd99e55b69f3d94f6

# Fail before touching any cluster if the environment points somewhere else.
[[ $SCW_CLUSTER_ID == "$target_cluster" ]] || {
  echo "FAIL: cluster id $SCW_CLUSTER_ID is not $target_cluster" >&2
  exit 1
}
[[ $SCW_PROJECT_ID == "$target_project" ]] || {
  echo "FAIL: project id $SCW_PROJECT_ID is not $target_project" >&2
  exit 1
}
[[ $SCW_REGION == "$target_region" ]] || {
  echo "FAIL: region $SCW_REGION is not $target_region" >&2
  exit 1
}

umask 077
mkdir -p "$RUNNER_TEMP/bin" "$HOME/.kube"
curl --fail --location --silent --show-error \
  --connect-timeout 10 --max-time 120 \
  --retry 3 --retry-connrefused --retry-delay 2 \
  --output "$RUNNER_TEMP/bin/scw" \
  https://github.com/scaleway/scaleway-cli/releases/download/v2.59.0/scaleway-cli_2.59.0_linux_amd64
echo "$scw_cli_sha256  $RUNNER_TEMP/bin/scw" | sha256sum --check
chmod 700 "$RUNNER_TEMP/bin/scw"
echo "$RUNNER_TEMP/bin" >> "$GITHUB_PATH"
export PATH="$RUNNER_TEMP/bin:$PATH"

# Keep the API key in a job-local profile. Unset the environment variables
# before generating the kubeconfig: otherwise scw copies the token into the
# kubeconfig instead of emitting the intended exec-credential reference.
readonly scw_config="$RUNNER_TEMP/scw-documentation-production-v4.yaml"
printf 'access_key: %s\nsecret_key: %s\ndefault_organization_id: %s\ndefault_project_id: %s\ndefault_region: %s\ndefault_zone: %s\n' \
  "$SCW_ACCESS_KEY" \
  "$SCW_SECRET_KEY" \
  "$SCW_ORGANIZATION_ID" \
  "$SCW_PROJECT_ID" \
  "$SCW_REGION" \
  nl-ams-1 >"$scw_config"
chmod 600 "$scw_config"
unset SCW_ACCESS_KEY SCW_SECRET_KEY

scw --config "$scw_config" k8s kubeconfig get "$SCW_CLUSTER_ID" \
  region="$target_region" auth-method=cli \
  > "$HOME/.kube/config"

# Fail if a future CLI change embeds a token or loses the job-local profile.
[[ -z $(kubectl config view --minify --raw -o jsonpath='{.users[0].user.token}') ]] || {
  echo "FAIL: generated kubeconfig embeds a bearer token" >&2
  exit 1
}
[[ $(kubectl config view --minify --raw -o jsonpath='{.users[0].user.exec.command}') == scw ]] || {
  echo "FAIL: generated kubeconfig has no scw exec credential" >&2
  exit 1
}
exec_args=$(kubectl config view --minify --raw -o jsonpath='{.users[0].user.exec.args}')
[[ $exec_args == *"$scw_config"* ]] || {
  echo "FAIL: generated kubeconfig does not use the job-local scw profile" >&2
  exit 1
}

generated_context="$(kubectl config current-context)"
target_context="production-v4-$SCW_CLUSTER_ID"
if [[ $generated_context != "$target_context" ]]; then
  kubectl config rename-context "$generated_context" "$target_context" >/dev/null
fi

# Target fence: assert what was actually generated, not what we asked for.
current_context="$(kubectl config current-context)"
current_endpoint="$(kubectl config view --minify --raw -o jsonpath='{.clusters[0].cluster.server}')"
[[ $current_context == "$target_context" ]] || {
  echo "FAIL: context $current_context is not $target_context" >&2
  exit 1
}
[[ $current_endpoint == "$target_endpoint" ]] || {
  echo "FAIL: endpoint $current_endpoint is not $target_endpoint" >&2
  exit 1
}

# Fence the credential as well as the target. The API key must belong to the
# documentation application, carry the deployer group, and carry no broad or
# admin path. ROLE is an IAM/RBAC property; an access-key name cannot downscope
# a more privileged application.
actual_username=$(kubectl auth whoami --request-timeout="$kubectl_request_timeout" -o jsonpath='{.status.userInfo.username}')
[[ $actual_username == "scaleway:bearer:$SCW_APPLICATION_ID" ]] || {
  echo "FAIL: credential bearer $actual_username is not the documentation deployer application" >&2
  exit 1
}
read -r -a actual_groups <<<"$(kubectl auth whoami --request-timeout="$kubectl_request_timeout" -o jsonpath='{.status.userInfo.groups[*]}')"
has_group() {
  local expected=$1
  local group
  for group in "${actual_groups[@]}"; do
    [[ $group == "$expected" ]] && return 0
  done
  return 1
}

has_group "$target_deployer_group" || {
  echo "FAIL: credential is not in the production-v4 deployer group" >&2
  exit 1
}
if has_group scaleway:cluster-write || has_group system:masters || has_group "$target_admin_group"; then
  echo "FAIL: credential has broad or administrator access" >&2
  exit 1
fi

can_i() {
  local result
  result=$(kubectl auth can-i --request-timeout="$kubectl_request_timeout" "$@" 2>/dev/null || true)
  [[ $result == yes || $result == no ]] || {
    echo "FAIL: unexpected authorization result for kubectl auth can-i $*" >&2
    exit 1
  }
  printf '%s\n' "$result"
}

expect_can_i() {
  local expected=$1
  shift
  local actual
  actual=$(can_i "$@")
  [[ $actual == "$expected" ]] || {
    echo "FAIL: expected '$expected' for kubectl auth can-i $*, got '$actual'" >&2
    exit 1
  }
}

expect_can_i yes get pods -n default
expect_can_i yes patch deployments.apps -n default
expect_can_i yes create jobs.batch -n default
expect_can_i yes patch services -n default
expect_can_i no get secrets -n default
expect_can_i no list secrets -n default
expect_can_i no watch secrets -n default
expect_can_i no create secrets -n default
expect_can_i no patch secrets -n default
expect_can_i no update secrets -n default
expect_can_i no delete secrets -n default
expect_can_i no deletecollection secrets -n default
expect_can_i no delete deployments.apps -n default
expect_can_i no create pods/exec -n default
expect_can_i no patch deployments.apps -n kube-system
expect_can_i no create clusterrolebindings.rbac.authorization.k8s.io

# Bound the request: kubectl's default --request-timeout is 0 (no timeout), so
# an unresponsive control plane would hang the deploy job with no diagnostic.
kubectl get --raw=/readyz --request-timeout="$kubectl_request_timeout"
