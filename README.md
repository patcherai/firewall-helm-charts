<p align="center"><img src="docs/header.png" alt="Dependency Firewall Proxy" width="1024"/></p>

# Dependency Firewall proxy

The [Helm chart](chart/README.md) runs an internal HTTPS registry relay using stock NGINX. Clients use one internal URL; the depthfirst registry token stays in a Kubernetes Secret. The chart covers public registries. Private-registry credentials and routing are outside its scope.

## Deploy in 5 minutes

You need a Kubernetes cluster with a NetworkPolicy-enforcing CNI, Helm, kubectl, a depthfirst registry token, and a TLS certificate for an internal hostname that your build machines already trust.

### What to change

Every value below is a placeholder. Replace it with your own before you start:

| Placeholder | Replace with |
| --- | --- |
| `packages.customer.example` | The internal hostname clients will use. It must match the TLS certificate. |
| `depthfirst-token.txt` | A file containing your depthfirst registry token, with no trailing newline. |
| `tls.crt`, `tls.key` | The certificate and private key for that hostname. |
| `[ci, builds]` | The namespaces whose pods may use the proxy. Pods in any other namespace are denied. |

Leave everything else at its default. Set `artifactStreaming: true` if clients have no direct egress to public registries or CDNs (off by default; approved artifacts redirect to public CDNs). `upstream.host`, `replicaCount`, `autoscaling`, `podDisruptionBudget`, `podAnnotations`, `image`, and `resources` are also optional; see [`chart/values.yaml`](chart/values.yaml).

### 1. Create the namespace and Secrets

```sh
kubectl create namespace depthfirst-proxy
printf '%s' "$DEPTHFIRST_TOKEN" > depthfirst-token.txt
kubectl -n depthfirst-proxy create secret generic depthfirst-token --from-file=token=./depthfirst-token.txt
kubectl -n depthfirst-proxy create secret tls internal-registry-tls --cert=./tls.crt --key=./tls.key
rm depthfirst-token.txt
```

### 2. Write your values file

Create `customer-values.yaml` using the values from the table above (or inspect all defaults with `helm show values oci://ghcr.io/patcherai/firewall-helm-charts/depthfirst-proxy`):

```yaml
internalDomain: packages.customer.example
depthfirstTokenSecret: depthfirst-token
tlsCertificateSecret: internal-registry-tls
networkPolicy:
  allowedNamespaces: [ci, builds]
```

To let the chart manage a `HorizontalPodAutoscaler` (`autoscaling/v2`) and `PodDisruptionBudget` (`policy/v1`) for you, add `autoscaling` and `podDisruptionBudget` to `customer-values.yaml`:

```yaml
autoscaling:
  enabled: true
  minReplicas: 2
  maxReplicas: 10
  targetCPUUtilizationPercentage: 80
  # targetMemoryUtilizationPercentage: 80

podDisruptionBudget:
  enabled: true
  minAvailable: 1
  # or maxUnavailable: 1 (integer or percentage string like "50%"; set only one)
```

When `autoscaling.enabled` is `true`, `replicaCount` is omitted from the Deployment so `helm upgrade` does not fight the HPA. Autoscaling requires a metrics server in your cluster.

### 3. Install the chart

Install directly from the published OCI chart on GitHub Container Registry (pin `--version` in production):

```sh
helm upgrade --install depthfirst-proxy \
  oci://ghcr.io/patcherai/firewall-helm-charts/depthfirst-proxy \
  --version 0.3.0 \
  --namespace depthfirst-proxy \
  --values customer-values.yaml --wait --timeout 5m
```

Packaged `.tgz` archives and SHA-256 checksums are also attached to [GitHub Releases](https://github.com/patcherai/firewall-helm-charts/releases), or you can install from a local clone (`./chart`).

### 4. Point DNS at the Service

```sh
kubectl -n depthfirst-proxy get service depthfirst-proxy -o jsonpath='{.spec.clusterIP}'
```

Create an internal DNS record from your hostname to that IP. Clients outside the cluster need an internal load balancer or gateway in front of the Service instead.

### 5. Point a client at it and verify

From a pod in an allowed namespace, or a machine routed to the Service:

```sh
curl https://packages.customer.example/healthz   # prints "ok"
npm view lodash version --registry https://packages.customer.example/npm/
```

Then update each package manager's registry setting. The [client endpoints table](chart/README.md#client-endpoints) lists the URL for npm, pip, uv, Go, Maven, RubyGems, and Cargo. Clients never need the depthfirst token.

To rotate the token or certificate later, see [Rotate a credential or certificate](chart/README.md#rotate-a-credential-or-certificate).

## Test

Run the chart lint, schema, and template checks (requires Helm; runs `kubeconform` if installed):

```sh
./scripts/test-templates.sh
```

### Test with kind

Prerequisites: a running Docker daemon with `docker image save --platform` support (API 1.48+), kind (0.33 or newer recommended), Helm, kubectl, and OpenSSL. The script checks for these tools and does not install them.

From this folder:

```sh
./scripts/test-kind.sh
```

The script creates a uniquely named local cluster and a separate kubeconfig. It does not use your current Kubernetes context. It loads the chart's NGINX image, creates short-lived TLS certificates and dummy credentials, and installs the real chart against a mock HTTPS firewall. It needs access to container registries to obtain images, but makes no requests to the live depthfirst firewall.

Checks cover:

- Header injection and removal of client-supplied upstream credentials.
- Existing and future ecosystem paths, encoded paths, metadata URL rewrites, Cargo configuration, redirects, and upstream errors.
- Unmodified binary/plain-text responses and their validators; blocked control/admin paths.
- Requests from allowed and denied namespaces, token rotation, and rejection of an untrusted upstream certificate.

The namespace test checks actual NetworkPolicy enforcement and fails if the cluster's CNI does not enforce the policy. It does not silently skip that check.

The cluster is deleted when the test exits. Failed runs print a diagnostics directory. To retain the cluster, its kubeconfig, and the test files:

```sh
KEEP_CLUSTER=1 ./scripts/test-kind.sh
```

The script prints the cluster name and an inspection command. Delete a retained cluster with `kind delete cluster --name <printed-name>`.

These are local relay integration checks. They do not validate a customer's DNS, CA distribution, live firewall policies, private registries, or installs with each real package manager.
