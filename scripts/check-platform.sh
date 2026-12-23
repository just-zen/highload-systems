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

for name in base istiod gateway; do
  if [[ -n ${ISTIO_CHARTS_DIR:-} ]]; then
    path=$name
    if [[ $name == istiod ]]; then path=istio-control/istio-discovery; fi
    cp -R "$ISTIO_CHARTS_DIR/$path" "$tmp/$name"
    grep -qx 'version: 1.31.2' "$tmp/$name/Chart.yaml"
  else
    helm pull "$name" --repo "$istio" --version 1.31.2 --untar --untardir "$tmp"
  fi
done
helm pull kube-prometheus-stack --repo "$prom" --version 79.1.1 --untar --untardir "$tmp"
helm pull metrics-server --repo https://kubernetes-sigs.github.io/metrics-server/ \
  --version 3.12.2 --untar --untardir "$tmp"

mkdir "$tmp/cache" "$tmp/schemas"
python3 scripts/prepare-checks.py "$tmp" "$k8s"
validate_manifests() {
  kubeconform -strict -summary -kubernetes-version "$k8s" -cache "$tmp/cache" \
    -schema-location "$tmp/schemas/{{.ResourceKind}}.json" -schema-location default \
    -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' "$@"
}
validate_manifests deploy/argocd monitoring
promtool check rules --lint-fatal "$tmp/rules.yaml"
cp scripts/tests/map.test.yaml "$tmp/"
promtool test rules "$tmp/map.test.yaml"

check_release() {
  local release=$1 path=$2 ns=$3
  shift 3
  helm lint "$path" --kube-version "$k8s" -n "$ns" "$@"
  helm template "$release" "$path" --kube-version "$k8s" -n "$ns" --include-crds "$@" > "$out/$release.yaml"
}

for env in dev prod; do
  terraform -chdir=infra/terraform test -var-file="envs/$env.tfvars"
  out="$tmp/$env"
  mkdir "$out"
  check_release fleet "$chart" fleet -f "$chart/values-$env.yaml"
  check_release fleet-ingress "$chart" istio-ingress -f "$chart/values-$env.yaml"
  if [[ $env == prod ]]; then
    check_release fleet-standby "$chart" fleet -f "$chart/values-prod.yaml" -f "$chart/values-standby.yaml"
  fi
  check_release base "$tmp/base" istio-system
  check_release istiod "$tmp/istiod" istio-system -f "infra/platform/istiod-values-$env.yaml"
  check_release gateway "$tmp/gateway" istio-ingress -f "infra/platform/gateway-values-$env.yaml"
  check_release monitoring "$tmp/kube-prometheus-stack" monitoring -f "infra/platform/monitoring-values-$env.yaml"
  check_release metrics-server "$tmp/metrics-server" kube-system -f infra/platform/metrics-values.yaml
  validate_manifests "$out"
  python3 - "$out" "$env" <<'PY'
import sys
from pathlib import Path
import yaml
folder, env = Path(sys.argv[1]), sys.argv[2]
prod = env == "prod"


def objects(name):
    with (folder / name).open() as stream:
        return [obj for obj in yaml.load_all(stream, Loader=yaml.BaseLoader) if obj]


apps = objects("fleet.yaml")
kinds = [obj["kind"] for obj in apps]
assert kinds.count("Deployment") == 2
assert kinds.count("HorizontalPodAutoscaler") == (1 if prod else 0)
assert kinds.count("PodDisruptionBudget") == (2 if prod else 0)

monitor = objects("monitoring.yaml")
names = {obj["metadata"]["name"] for obj in monitor if obj["kind"] == "CustomResourceDefinition"}
for kind in ("prometheuses", "servicemonitors", "podmonitors", "prometheusrules"):
    assert kind + ".monitoring.coreos.com" in names, kind
assert any(obj["kind"] == "Deployment" and "operator" in obj["metadata"]["name"] for obj in monitor)
prometheus = next(obj["spec"] for obj in monitor if obj["kind"] == "Prometheus")
assert prometheus["retention"] == ("35d" if prod else "1d")
for selector in ("podMonitorSelector", "ruleSelector"):
    assert prometheus[selector]["matchLabels"] == {"release": "monitoring"}
assert prometheus["alerting"]["alertmanagers"][0]["name"] == "alertmanager"
volume = prometheus["storage"]["volumeClaimTemplate"]["spec"]
assert int(prometheus["replicas"]) == (2 if prod else 1)
assert volume["resources"]["requests"]["storage"] == ("50Gi" if prod else "10Gi")

for release, replicas in (("gateway", 9), ("istiod", 3)):
    deploy = next(obj for obj in objects(release + ".yaml") if obj["kind"] == "Deployment")
    assert int(deploy["spec"]["replicas"]) == (replicas if prod else 1), release
groups = [group for obj in monitor if obj["kind"] == "PrometheusRule" for group in obj["spec"]["groups"]]
with (folder / "platform-rules.yaml").open("w") as stream:
    yaml.safe_dump({"groups": groups}, stream)
PY
  # В чарте четыре правила с одним именем разделены по кодам 2xx, 3xx, 4xx и 5xx.
  promtool check rules --lint=none "$out/platform-rules.yaml"
  echo "$env OK"
done
