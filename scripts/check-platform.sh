#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
k8s=1.34.0
istio=https://blob.istio.io/istio-release/charts
prom=https://prometheus-community.github.io/helm-charts
chart="$tmp/carsharing"
cp -R deploy/carsharing "$chart"
helm dependency build "$chart"
for dir in infra/terraform infra/platform; do
  terraform -chdir="$dir" init -backend=false
  terraform -chdir="$dir" validate
done
for env in dev prod; do
  terraform -chdir=infra/terraform test -var-file="envs/$env.tfvars"
  values="$chart/values-$env.yaml"
  helm lint "$chart" -f "$values"
  helm template fleet "$chart" -n fleet --kube-version "$k8s" -f "$values" > "$tmp/apps.yaml"
  kubeconform -strict -summary -kubernetes-version "$k8s" -schema-location default \
    -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' "$tmp/apps.yaml"
  for release in base istiod gateway; do
    ns=istio-system
    flags=()
    if [[ $release != base ]]; then flags=(-f "infra/platform/$release-values-$env.yaml"); fi
    if [[ $release == gateway ]]; then ns=istio-ingress; fi
    helm template "$release" "$release" --repo "$istio" --version 1.31.2 -n "$ns" \
      --kube-version "$k8s" "${flags[@]}" > "$tmp/$release"
  done
  helm template monitoring kube-prometheus-stack --repo "$prom" --version 79.1.1 -n monitoring \
    --include-crds --kube-version "$k8s" -f "infra/platform/monitoring-values-$env.yaml" > "$tmp/monitoring"
  python3 - "$tmp" "$env" <<'PY'
import sys
from pathlib import Path
import yaml
folder, env = Path(sys.argv[1]), sys.argv[2]
prod = env == "prod"


def objects(name):
    with (folder / name).open() as stream:
        return [obj for obj in yaml.load_all(stream, Loader=yaml.BaseLoader) if obj]


apps = objects("apps.yaml")
kinds = [obj["kind"] for obj in apps]
assert kinds.count("Deployment") == 2
assert kinds.count("HorizontalPodAutoscaler") == (1 if prod else 0)
assert kinds.count("PodDisruptionBudget") == (2 if prod else 0)

monitor = objects("monitoring")
names = {obj["metadata"]["name"] for obj in monitor if obj["kind"] == "CustomResourceDefinition"}
for kind in ("prometheuses", "servicemonitors", "podmonitors", "prometheusrules"):
    assert kind + ".monitoring.coreos.com" in names, kind
assert any(obj["kind"] == "Deployment" and "operator" in obj["metadata"]["name"] for obj in monitor)
prometheus = next(obj["spec"] for obj in monitor if obj["kind"] == "Prometheus")
volume = prometheus["storage"]["volumeClaimTemplate"]["spec"]
assert int(prometheus["replicas"]) == (2 if prod else 1)
assert volume["resources"]["requests"]["storage"] == ("50Gi" if prod else "10Gi")

for release, replicas in (("gateway", 9), ("istiod", 3)):
    deploy = next(obj for obj in objects(release) if obj["kind"] == "Deployment")
    assert int(deploy["spec"]["replicas"]) == (replicas if prod else 1), release
print(env, "OK")
PY
done
helm template metrics-server metrics-server --repo https://kubernetes-sigs.github.io/metrics-server/ \
  --version 3.12.2 -n kube-system -f infra/platform/metrics-values.yaml --kube-version "$k8s" > "$tmp/metrics"
