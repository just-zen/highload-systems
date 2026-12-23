#!/usr/bin/env bash
set -euo pipefail
umask 077
context=${1:?Kubernetes context required}
dir=${2:?Directory with credentials and CA files required}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
k=(kubectl --context "$context")
for file in city-service.env payment-worker.env hosts.json issuer.crt issuer.key devices-ca.crt; do
  test -s "$dir/$file" || { echo "Missing $file" >&2; exit 1; }
done

# Ключ издателя остаётся на машине, с которой запускают скрипт.
issue_gateway_cert() {
  local name=$1 host=$2
  openssl req -new -newkey rsa:2048 -nodes -subj "/CN=$host" \
    -keyout "$tmp/$name.key" -out "$tmp/$name.csr"
  openssl x509 -req -in "$tmp/$name.csr" -CA "$dir/issuer.crt" -CAkey "$dir/issuer.key" \
    -set_serial "0x$(openssl rand -hex 16)" -days 90 -out "$tmp/$name.crt" \
    -extfile <(printf 'subjectAltName=DNS:%s\nextendedKeyUsage=serverAuth\n' "$host")
  cat "$dir/issuer.crt" >> "$tmp/$name.crt"
}
issue_gateway_cert public "${API_HOST:-api.carsharing.example}"
issue_gateway_cert board "${BOARD_HOST:-board.carsharing.example}"

python3 -c 'import json,sys; print("DB_HOSTS_JSON=" + json.dumps(json.load(sys.stdin)))' \
  < "$dir/hosts.json" > "$tmp/hosts.env"
for app in city-service payment-worker; do
  "${k[@]}" -n fleet create secret generic "$app-config" --dry-run=client -o yaml \
    --from-env-file="$dir/$app.env" --from-env-file="$tmp/hosts.env" |
    "${k[@]}" -n fleet apply --server-side -f -
done
"${k[@]}" -n istio-ingress create secret tls public-tls --dry-run=client -o yaml \
  --cert="$tmp/public.crt" --key="$tmp/public.key" |
  "${k[@]}" -n istio-ingress apply --server-side -f -
"${k[@]}" -n istio-ingress create secret generic board-tls --dry-run=client -o yaml \
  --from-file=tls.crt="$tmp/board.crt" --from-file=tls.key="$tmp/board.key" \
  --from-file=ca.crt="$dir/devices-ca.crt" |
  "${k[@]}" -n istio-ingress apply --server-side -f -
