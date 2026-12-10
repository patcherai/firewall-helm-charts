#!/usr/bin/env bash
set -euo pipefail

if [[ ${1:-} == --help ]]; then
  echo 'Usage: KEEP_CLUSTER=1 ./scripts/test-kind.sh'
  echo 'Requires Docker, kind (0.33+ recommended), Helm, kubectl, and OpenSSL.'
  echo 'Creates its own cluster and kubeconfig; KEEP_CLUSTER=1 retains them for inspection.'
  exit 0
fi
[[ $# == 0 ]] || { echo 'Unknown argument; use --help.' >&2; exit 2; }
case ${KEEP_CLUSTER:-0} in 0|1) ;; *) echo 'KEEP_CLUSTER must be 0 or 1.' >&2; exit 2 ;; esac

missing=()
for tool in docker kind helm kubectl openssl; do
  command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
done
if [[ ${#missing[@]} != 0 ]]; then
  echo "Missing required tools: ${missing[*]}. Install them and rerun this script." >&2
  exit 2
fi
docker info >/dev/null
if ! docker image save --help | grep -q -- '--platform'; then
  echo 'Docker image save --platform support is required (Docker API 1.48+).' >&2
  exit 2
fi

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/depthfirst-proxy-kind.XXXXXX")
cluster_name="df-proxy-$(date +%s)-$$"
cluster_owned=0
export KUBECONFIG="$work_dir/kubeconfig"
export KIND_EXPERIMENTAL_PROVIDER=docker
namespace=proxy-test
proxy_host="proxy.$namespace.svc.cluster.local"
mock_host="mock-firewall.$namespace.svc.cluster.local"
helm_values=(--values "$root/tests/values.yaml" --set-string "internalDomain=$proxy_host" --set-string "upstream.host=$mock_host")

cleanup() {
  result=$?
  trap - EXIT
  if [[ $result != 0 && $cluster_owned == 1 ]]; then
    kubectl get pods -A >"$work_dir/pods.log" 2>&1 || true
    kubectl -n "$namespace" describe pods >"$work_dir/describe.log" 2>&1 || true
    kubectl -n "$namespace" logs -l app.kubernetes.io/instance=proxy --all-containers --prefix --tail=1000 >"$work_dir/proxy.log" 2>&1 || true
    kind export logs "$work_dir/cluster-logs" --name "$cluster_name" || true
  fi
  if [[ ${KEEP_CLUSTER:-0} == 1 && $cluster_owned == 1 ]]; then
    echo "Retained cluster: $cluster_name"
    echo "Inspect with: KUBECONFIG=$KUBECONFIG kubectl get pods -A"
  else
    if [[ $cluster_owned == 1 ]]; then kind delete cluster --name "$cluster_name" || true; fi
    if [[ $result == 0 ]]; then rm -rf "$work_dir"; else echo "Diagnostics: $work_dir"; fi
  fi
  exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo 'Linting and rendering the chart...'
helm lint "$root/chart" --strict "${helm_values[@]}"
helm template proxy "$root/chart" --namespace "$namespace" "${helm_values[@]}" >"$work_dir/rendered.yaml"
image=$(awk '$1 == "image:" { gsub(/"/, "", $2); print $2; exit }' "$work_dir/rendered.yaml")
[[ -n $image ]] || { echo 'Could not determine the chart image.' >&2; exit 1; }
docker image inspect "$image" >/dev/null 2>&1 || docker pull "$image"
existing_clusters=$(kind get clusters)
if printf '%s\n' "$existing_clusters" | grep -Fxq "$cluster_name"; then
  echo "Refusing to reuse existing cluster $cluster_name" >&2
  exit 1
fi
cluster_owned=1
kind create cluster --name "$cluster_name" --config "$root/tests/kind.yaml" --kubeconfig "$KUBECONFIG" --wait 120s
kubectl -n kube-system rollout status deployment/coredns --timeout=120s
node_platform=$(kubectl get nodes -o jsonpath='{.items[0].status.nodeInfo.operatingSystem}/{.items[0].status.nodeInfo.architecture}')
docker image save --platform "$node_platform" --output "$work_dir/nginx.tar" "$image"
kind load image-archive "$work_dir/nginx.tar" --name "$cluster_name"
for ns in "$namespace" proxy-allowed proxy-blocked; do kubectl create namespace "$ns"; done

echo 'Creating short-lived test certificates and dummy Secrets...'
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=depthfirst-proxy-kind \
  -addext "subjectAltName=DNS:$proxy_host,DNS:$mock_host" \
  -keyout "$work_dir/tls.key" -out "$work_dir/tls.crt" >"$work_dir/openssl.log" 2>&1
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=untrusted-kind-ca \
  -keyout "$work_dir/untrusted.key" -out "$work_dir/untrusted.crt" >>"$work_dir/openssl.log" 2>&1
kubectl -n "$namespace" create secret tls proxy-tls --cert="$work_dir/tls.crt" --key="$work_dir/tls.key"
kubectl -n "$namespace" create secret generic depthfirst-token --from-literal=token=kind-test-token --save-config
kubectl -n "$namespace" create secret generic upstream-ca --from-file=ca.crt="$work_dir/tls.crt" --save-config
kubectl -n "$namespace" create configmap mock-firewall --from-file=default.conf="$root/tests/mock-nginx.conf"
kubectl apply -f - <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: mock-firewall, namespace: $namespace}
spec:
  replicas: 1
  selector: {matchLabels: {app: mock-firewall}}
  template:
    metadata: {labels: {app: mock-firewall}}
    spec:
      automountServiceAccountToken: false
      containers:
        - name: nginx
          image: $image
          imagePullPolicy: Never
          ports: [{containerPort: 9443, name: https}]
          volumeMounts:
            - {name: config, mountPath: /etc/nginx/conf.d, readOnly: true}
            - {name: tls, mountPath: /etc/nginx/tls, readOnly: true}
      volumes:
        - name: config
          configMap: {name: mock-firewall}
        - name: tls
          secret: {secretName: proxy-tls}
---
apiVersion: v1
kind: Service
metadata: {name: mock-firewall, namespace: $namespace}
spec:
  selector: {app: mock-firewall}
  ports: [{port: 443, targetPort: https}]
EOF
kubectl -n "$namespace" rollout status deployment/mock-firewall --timeout=120s
helm upgrade --install proxy "$root/chart" --namespace "$namespace" "${helm_values[@]}" --wait --timeout 120s

for ns in proxy-allowed proxy-blocked; do
  kubectl -n "$ns" create configmap proxy-checks \
    --from-file=ca.crt="$work_dir/tls.crt" --from-file=assertions.sh="$root/tests/assertions.sh"
  kubectl apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata: {name: client, namespace: $ns}
spec:
  automountServiceAccountToken: false
  containers:
    - name: client
      image: $image
      imagePullPolicy: Never
      command: [sh, -c, 'sleep 3600']
      volumeMounts: [{name: checks, mountPath: /test, readOnly: true}]
  volumes:
    - name: checks
      configMap: {name: proxy-checks}
EOF
  kubectl -n "$ns" wait --for=condition=Ready pod/client --timeout=120s
done

wait_for_proxy() {
  kubectl -n proxy-allowed exec client -- curl --fail --silent --show-error \
    --retry 10 --retry-connrefused --retry-delay 1 --retry-max-time 20 --max-time 5 \
    --cacert /test/ca.crt "https://$proxy_host/healthz" >/dev/null
}
restart_proxy() {
  kubectl -n "$namespace" rollout restart deployment/proxy
  kubectl -n "$namespace" rollout status deployment/proxy --timeout=120s
  wait_for_proxy
}

echo 'Testing the installed relay from an allowed namespace...'
wait_for_proxy
kubectl -n proxy-allowed exec client -- env INTERNAL_DOMAIN="$proxy_host" MOCK_HOST="$mock_host" \
  EXPECTED_TOKEN=kind-test-token sh /test/assertions.sh

echo 'Checking that NetworkPolicy denies the other namespace...'
kubectl -n proxy-blocked exec client -- curl --fail --silent --show-error --max-time 10 \
  --cacert /test/ca.crt -H 'Authorization: Bearer kind-test-token' "https://$mock_host/checks/auth" >/dev/null
denied=0
for _ in 1 2 3 4 5; do
  # shellcheck disable=SC2016
  if kubectl -n proxy-blocked exec client -- sh -c '
    code=$(curl --silent --show-error --max-time 3 --cacert /test/ca.crt --output /dev/null --write-out "%{http_code}" "https://$1/healthz") && exit 1
    result=$?
    [ "$code" = 000 ] && { [ "$result" = 7 ] || [ "$result" = 28 ]; }
  ' sh "$proxy_host"; then denied=1; break; fi
  sleep 1
done
[[ $denied == 1 ]] || { echo 'NetworkPolicy is not denying traffic. Use a kind CNI with policy enforcement.' >&2; exit 1; }

echo 'Checking credential rotation...'
kubectl -n "$namespace" create secret generic depthfirst-token \
  --from-literal=token=rotated-kind-test-token --dry-run=client -o yaml | kubectl apply -f -
restart_proxy
kubectl -n proxy-allowed exec client -- env INTERNAL_DOMAIN="$proxy_host" MOCK_HOST="$mock_host" \
  EXPECTED_TOKEN=rotated-kind-test-token sh /test/assertions.sh

echo 'Checking artifact streaming mode (artifactStreaming: true)...'
helm upgrade --install proxy "$root/chart" --namespace "$namespace" "${helm_values[@]}" --set artifactStreaming=true --wait --timeout 120s
wait_for_proxy
kubectl -n proxy-allowed exec client -- env INTERNAL_DOMAIN="$proxy_host" MOCK_HOST="$mock_host" \
  EXPECTED_TOKEN=rotated-kind-test-token EXPECTED_DELIVERY=depthfirst-proxy sh /test/assertions.sh

echo 'Checking HorizontalPodAutoscaler and PodDisruptionBudget...'
helm upgrade --install proxy "$root/chart" --namespace "$namespace" "${helm_values[@]}" \
  --set artifactStreaming=true \
  --set autoscaling.enabled=true \
  --set autoscaling.minReplicas=1 \
  --set autoscaling.maxReplicas=3 \
  --set podDisruptionBudget.enabled=true \
  --set podDisruptionBudget.maxUnavailable=1 \
  --wait --timeout 120s
kubectl -n "$namespace" get hpa proxy >/dev/null
kubectl -n "$namespace" get pdb proxy >/dev/null

echo 'Checking that an untrusted upstream certificate fails closed...'
kubectl -n "$namespace" create secret generic upstream-ca \
  --from-file=ca.crt="$work_dir/untrusted.crt" --dry-run=client -o yaml | kubectl apply -f -
restart_proxy
status=$(kubectl -n proxy-allowed exec client -- curl --silent --show-error --max-time 10 \
  --cacert /test/ca.crt --output /dev/null --write-out '%{http_code}' "https://$proxy_host/checks/auth")
[[ $status == 502 ]] || { echo "Expected upstream TLS failure to return 502, got $status" >&2; exit 1; }
kubectl -n "$namespace" create secret generic upstream-ca \
  --from-file=ca.crt="$work_dir/tls.crt" --dry-run=client -o yaml | kubectl apply -f -
restart_proxy
kubectl -n proxy-allowed exec client -- curl --fail --silent --show-error --max-time 10 \
  --cacert /test/ca.crt "https://$proxy_host/checks/auth" >/dev/null
echo 'PASS: chart deployment, routing, metadata, auth, namespace isolation, rotation, and upstream TLS verification.'
