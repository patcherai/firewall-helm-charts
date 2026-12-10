#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
chart="$root/chart"
example="$chart/values.example.yaml"
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/depthfirst-proxy-templates.XXXXXX")
trap 'rm -rf "$work_dir"' EXIT

render() {
  local out=$1
  shift
  helm template depthfirst-proxy "$chart" --namespace depthfirst-proxy --values "$example" "$@" >"$out"
}

assert_absent() {
  local flag=$1 pattern=$2 file=$3
  if grep "$flag" "$pattern" "$file"; then
    echo "FAIL: unexpected match for '$pattern' in $file" >&2
    exit 1
  fi
}

expect_fail() {
  local label=$1
  shift
  if helm template depthfirst-proxy "$chart" --namespace depthfirst-proxy "$@" >"$work_dir/fail.out" 2>&1; then
    echo "FAIL: expected failure for: $label" >&2
    exit 1
  fi
}

echo 'Linting chart...'
helm lint "$chart" --strict --values "$example"
helm lint "$chart" --strict --values "$example" \
  --set autoscaling.enabled=true \
  --set podDisruptionBudget.enabled=true

echo 'Testing default render...'
render "$work_dir/default.yaml"
grep -Fq 'replicas: 2' "$work_dir/default.yaml"
assert_absent -Fq 'kind: HorizontalPodAutoscaler' "$work_dir/default.yaml"
assert_absent -Fq 'kind: PodDisruptionBudget' "$work_dir/default.yaml"

echo 'Testing HorizontalPodAutoscaler...'
render "$work_dir/hpa-default.yaml" --set autoscaling.enabled=true
helm template depthfirst-proxy "$chart" --namespace depthfirst-proxy --values "$example" \
  --set autoscaling.enabled=true -s templates/deployment.yaml >"$work_dir/deploy-hpa.yaml"
assert_absent -Eq '^[[:space:]]*replicas:' "$work_dir/deploy-hpa.yaml"
grep -Fq 'apiVersion: autoscaling/v2' "$work_dir/hpa-default.yaml"
grep -Fq 'kind: HorizontalPodAutoscaler' "$work_dir/hpa-default.yaml"
grep -Fq 'minReplicas: 2' "$work_dir/hpa-default.yaml"
grep -Fq 'maxReplicas: 10' "$work_dir/hpa-default.yaml"
grep -Fq 'name: cpu' "$work_dir/hpa-default.yaml"
grep -Fq 'averageUtilization: 80' "$work_dir/hpa-default.yaml"
assert_absent -Fq 'name: memory' "$work_dir/hpa-default.yaml"

render "$work_dir/hpa-mem-behavior.yaml" \
  --set autoscaling.enabled=true \
  --set autoscaling.targetCPUUtilizationPercentage=null \
  --set autoscaling.targetMemoryUtilizationPercentage=75 \
  --set autoscaling.behavior.scaleDown.stabilizationWindowSeconds=300
assert_absent -Fq 'name: cpu' "$work_dir/hpa-mem-behavior.yaml"
grep -Fq 'name: memory' "$work_dir/hpa-mem-behavior.yaml"
grep -Fq 'averageUtilization: 75' "$work_dir/hpa-mem-behavior.yaml"
grep -Fq 'stabilizationWindowSeconds: 300' "$work_dir/hpa-mem-behavior.yaml"

render "$work_dir/hpa-both.yaml" \
  --set autoscaling.enabled=true \
  --set autoscaling.targetCPUUtilizationPercentage=70 \
  --set autoscaling.targetMemoryUtilizationPercentage=85
grep -Fq 'name: cpu' "$work_dir/hpa-both.yaml"
grep -Fq 'name: memory' "$work_dir/hpa-both.yaml"

echo 'Testing PodDisruptionBudget...'
render "$work_dir/pdb-default.yaml" --set podDisruptionBudget.enabled=true
grep -Fq 'apiVersion: policy/v1' "$work_dir/pdb-default.yaml"
grep -Fq 'kind: PodDisruptionBudget' "$work_dir/pdb-default.yaml"
grep -Fq 'minAvailable: 1' "$work_dir/pdb-default.yaml"
assert_absent -Fq 'maxUnavailable:' "$work_dir/pdb-default.yaml"

render "$work_dir/pdb-max.yaml" \
  --set podDisruptionBudget.enabled=true \
  --set podDisruptionBudget.maxUnavailable=1
grep -Fq 'maxUnavailable: 1' "$work_dir/pdb-max.yaml"
assert_absent -Fq 'minAvailable:' "$work_dir/pdb-max.yaml"

render "$work_dir/pdb-pct.yaml" \
  --set podDisruptionBudget.enabled=true \
  --set podDisruptionBudget.minAvailable=50%
grep -Fq 'minAvailable: "50%"' "$work_dir/pdb-pct.yaml"

render "$work_dir/pdb-zero.yaml" \
  --set podDisruptionBudget.enabled=true \
  --set podDisruptionBudget.minAvailable=0
grep -Fq 'minAvailable: 0' "$work_dir/pdb-zero.yaml"

echo 'Testing podAnnotations...'
render "$work_dir/pod-annotations.yaml" \
  --set-string 'podAnnotations.cluster-autoscaler\.kubernetes\.io/safe-to-evict=true' \
  --set-string 'podAnnotations.example\.com/team=platform' \
  --set-string 'podAnnotations.checksum/config=ignored'
grep -Fq 'cluster-autoscaler.kubernetes.io/safe-to-evict: "true"' "$work_dir/pod-annotations.yaml"
grep -Fq 'example.com/team: platform' "$work_dir/pod-annotations.yaml"
grep -Fq 'checksum/config:' "$work_dir/pod-annotations.yaml"
assert_absent -Fq 'checksum/config: ignored' "$work_dir/pod-annotations.yaml"

echo 'Testing schema and template validation errors...'
expect_fail 'missing required values'
expect_fail 'minReplicas > maxReplicas' --values "$example" \
  --set autoscaling.enabled=true \
  --set autoscaling.minReplicas=5 \
  --set autoscaling.maxReplicas=2
expect_fail 'autoscaling enabled without CPU or memory target' --values "$example" \
  --set autoscaling.enabled=true \
  --set autoscaling.targetCPUUtilizationPercentage=null \
  --set autoscaling.targetMemoryUtilizationPercentage=null
expect_fail 'targetCPUUtilizationPercentage > 100' --values "$example" \
  --set autoscaling.targetCPUUtilizationPercentage=101
expect_fail 'unknown autoscaling property' --values "$example" \
  --set autoscaling.unknown=true
expect_fail 'PDB both minAvailable and maxUnavailable' --values "$example" \
  --set podDisruptionBudget.enabled=true \
  --set podDisruptionBudget.minAvailable=1 \
  --set podDisruptionBudget.maxUnavailable=1
expect_fail 'PDB invalid percentage' --values "$example" \
  --set podDisruptionBudget.enabled=true \
  --set podDisruptionBudget.minAvailable=150%
expect_fail 'non-string podAnnotation value' --values "$example" \
  --set podAnnotations.bad=123

echo 'Testing helm package...'
helm package "$chart" --destination "$work_dir" >/dev/null

if command -v kubeconform >/dev/null 2>&1; then
  echo 'Validating rendered Kubernetes manifests with kubeconform...'
  render "$work_dir/full.yaml" \
    --set artifactStreaming=true \
    --set autoscaling.enabled=true \
    --set autoscaling.targetMemoryUtilizationPercentage=80 \
    --set podDisruptionBudget.enabled=true \
    --set podDisruptionBudget.minAvailable=50% \
    --set-string 'podAnnotations.cluster-autoscaler\.kubernetes\.io/safe-to-evict=true'
  kubeconform -strict -summary "$work_dir/default.yaml" "$work_dir/full.yaml"
fi

echo 'PASS: chart lint, schema validation, HPA/PDB template rendering, and packaging.'
