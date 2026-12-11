#!/usr/bin/env bash
# Checks everything ArgoCD would read from this repo, without touching a cluster:
#   1. helm lint and helm template for each chart, once per environment that deploys it
#   2. kubeconform (schema validation) on the rendered output and on the plain manifests
# Needs helm and kubeconform. Run from anywhere: scripts/validate.sh
set -euo pipefail
cd "$(dirname "$0")/.."

KUBERNETES_VERSION=1.36.0

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/rendered"

# Charts are copied so that downloading subcharts leaves the checkout clean,
# and the helm repo list stays in the temp dir instead of the user's config.
cp -r charts argocd/platform-infra/clustersecretstores "$work/"
export HELM_REPOSITORY_CONFIG="$work/repositories.yaml"
export HELM_REPOSITORY_CACHE="$work/repository-cache"
helm repo add bitnami https://charts.bitnami.com/bitnami > /dev/null
# `build` installs the versions locked in Chart.lock and fails if it is out of date.
helm dependency build "$work/charts/flights-api" > /dev/null

# render <release> <namespace> <chart dir> [helm flags...]
# Release name, namespace and flags mirror the ArgoCD Application of that name.
render() {
  local release=$1 namespace=$2 chart=$3
  shift 3
  echo "== $release"
  helm lint "$chart" --namespace "$namespace" --quiet "$@"
  helm template "$release" "$chart" --namespace "$namespace" "$@" > "$work/rendered/$release.yaml"
}

api="$work/charts/flights-api"
web="$work/charts/flights-web"
worker="$work/charts/flights-worker"
stores="$work/clustersecretstores"

# Homelab (argocd/appsets/ and argocd/apps/)
render flights-api-staging    staging    "$api"    -f "$api/values-staging.yaml"
render flights-api-production production "$api"    -f "$api/values-production.yaml"
render flights-web-staging    staging    "$web"    -f "$web/values-homelab.yaml"
render flights-worker-staging staging    "$worker" -f "$worker/values-homelab.yaml"
render clustersecretstores    external-secrets "$stores" \
  --set aws.enabled=false --set kubernetes.enabled=true

# EKS (argocd/eks/apps/)
render flights-api-eks    flights "$api"    -f "$api/values-eks.yaml"
render flights-web-eks    flights "$web"    -f "$web/values-eks.yaml"
render flights-worker-eks flights "$worker" -f "$worker/values-eks.yaml"
mv "$work/rendered/clustersecretstores.yaml" "$work/rendered/clustersecretstores-homelab.yaml"
render clustersecretstores    external-secrets "$stores" \
  --set fake.enabled=false --set aws.serviceAccountAuth=false

echo "== kubeconform"
# Built-in Kubernetes schemas first, then the community catalog for CRDs
# (ArgoCD, Istio, External Secrets, Prometheus). -strict rejects unknown fields.
# The chart under argocd/platform-infra holds templates, not YAML: it is
# validated above, once rendered.
find argocd mesh monitoring "$work/rendered" -name '*.yaml' \
  -not -path 'argocd/platform-infra/*' -print0 |
  xargs -0 kubeconform -strict -summary \
    -kubernetes-version "$KUBERNETES_VERSION" \
    -schema-location default \
    -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
