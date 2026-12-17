#!/usr/bin/env bash
# Gives "Deploy to Production" (.github/workflows/build-deploy-k8s-prod-scaleway.yml) its access to production-v4.
# Run it yourself, in a terminal, signed in to gh (admin of the repository) and to scw (an IAM manager of the
# Organization). It shows what exists, asks before each change, and can be run again.
#
#   1. the Scaleway application alkemio-documentation-production-v4-deploy, this repository's own identity
#   2. its membership of alkemio-production-v4-deployer, and of no other group
#   3. the GitHub environment production-v4, limited to the branch main, with its variables
#   4. an API key of the application, put in the environment as SCW_ACCESS_KEY and SCW_SECRET_KEY. The key is made
#      here and goes straight to GitHub: it is never shown or written to a file.
#
# Afterwards, in infrastructure-provisioning: add the application to scaleway/production-v4/access-principals.json
# and import the membership into the Terraform state (scaleway/docs/V3_CLUSTER_ACCESS_RUNBOOK.md).
#
# usage: seed-production-v4-environment.sh [<owner>/<repository>]
set -euo pipefail

repository=${1:-alkem-io/documentation}
environment=production-v4
application_name=alkemio-documentation-production-v4-deploy
group=843e2ef5-443d-4eb7-a0a9-e2902326f2f8 # alkemio-production-v4-deployer
cluster=92a8c41d-1b69-4da5-9950-4a29775b2c9b
project=fa8dd1ed-06b7-4f75-8b1a-c25df3c025d3
organization=464be3f3-a29c-4b7b-8bfe-2c85e2be4d94
region=nl-ams

[[ -t 0 ]] || { echo "run this in a terminal: it asks before each change" >&2; exit 2; }
for tool in gh scw jq; do command -v "$tool" >/dev/null || { echo "$tool is not installed" >&2; exit 1; }; done
gh auth status >/dev/null 2>&1 || { echo "gh is not signed in" >&2; exit 1; }
confirm() {
  local answer
  read -r -p "   $1 [y/N] " answer
  [[ $answer == [yY] ]]
}
stop() { echo "   stopped: $1" >&2; exit 1; }

echo "== 1. application $application_name"
applications=$(scw iam application list organization-id="$organization" -o json)
application=$(jq -r --arg name "$application_name" '.[] | select(.name == $name) | .id' <<<"$applications")
[[ $application != *$'\n'* ]] || stop "more than one application has this name"
if [[ -n $application ]]; then
  echo "   exists: $application"
else
  confirm "It does not exist. Create it?" || stop "there is no application"
  application=$(scw iam application create name="$application_name" organization-id="$organization" \
    description="GitHub Actions of $repository: deploys the documentation to production-v4" -o json | jq -r .id)
  [[ $application =~ ^[0-9a-f-]{36}$ ]] || stop "the application was not created"
  echo "   created: $application"
fi

echo "== 2. membership of alkemio-production-v4-deployer"
groups_of() {
  scw iam group list organization-id="$organization" -o json |
    jq -r --arg id "$application" '[.[] | select((.application_ids // []) | index($id)) | .id] | join(" ")'
}
groups=$(groups_of)
if [[ -z $groups ]]; then
  confirm "It is in no group. Add it?" || stop "without the group the application may do nothing"
  scw iam group add-member "$group" application-id="$application" >/dev/null
  groups=$(groups_of)
fi
[[ $groups == "$group" ]] || stop "the application must be in that group alone; it is in: ${groups:-none}"
echo "   in that group alone"

echo "== 3. GitHub environment $environment of $repository"
api=repos/$repository/environments/$environment
confirm "Create or update it, limited to the branch main?" || stop "the environment is as it was"
gh api --method PUT "$api" \
  -F 'deployment_branch_policy[protected_branches]=false' \
  -F 'deployment_branch_policy[custom_branch_policies]=true' >/dev/null
policies() { gh api "$api/deployment-branch-policies" --jq '[.branch_policies[] | "\(.type):\(.name)"] | sort | join(" ")'; }
[[ -n $(policies) ]] || gh api --method POST "$api/deployment-branch-policies" -f name=main -f type=branch >/dev/null
allowed=$(policies)
[[ $allowed == branch:main ]] || stop "it allows deployments from: $allowed. Remove all but the branch main first"
set_variable() { gh variable set "$1" --repo "$repository" --env "$environment" --body "$2"; }
set_variable SCW_APPLICATION_ID "$application"
set_variable SCW_CLUSTER_ID "$cluster"
set_variable SCW_PROJECT_ID "$project"
set_variable SCW_ORGANIZATION_ID "$organization"
set_variable SCW_REGION "$region"

echo "== 4. API key"
have=$(gh api "$api/secrets" --jq '[.secrets[].name] | join(" ")')
echo "   the environment has the secrets: ${have:-none}"
echo "   keys of the application:"
scw iam api-key list bearer-id="$application" organization-id="$organization" -o json |
  jq -r '(. // [])[] | "     made \(.created_at), expires \(.expires_at // "never")"'
confirm "Make a new key, valid for a year, and put it in the environment?" ||
  { echo "   no key made"; exit 0; }
expires=$(date -u -d '+1 year' +%Y-%m-%dT00:00:00Z)
key=$(scw iam api-key create application-id="$application" default-project-id="$project" expires-at="$expires" \
  description="GitHub Actions deploy key for $repository $environment" -o json)
# From standard input: a value is on no command line.
jq -j .access_key <<<"$key" | gh secret set SCW_ACCESS_KEY --repo "$repository" --env "$environment"
jq -j .secret_key <<<"$key" | gh secret set SCW_SECRET_KEY --repo "$repository" --env "$environment"
unset key
echo
echo "$environment is ready. The key expires on ${expires%T*}: run this again before then, and delete the older key."
