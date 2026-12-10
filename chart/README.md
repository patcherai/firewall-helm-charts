# depthfirst proxy chart

Run an internal HTTPS endpoint for Dependency Firewall. NGINX adds the depthfirst registry token and rewrites firewall URLs in metadata so subsequent requests return through the internal endpoint. By default, approved artifact downloads redirect clients to public registries/CDNs; set `artifactStreaming: true` to stream approved artifacts through depthfirst instead so clients need no direct public registry egress.

## Install

Use an internal DNS hostname covered by a certificate that your package-manager clients trust. The release namespace must contain a token Secret and a TLS Secret. For example:

```sh
kubectl create namespace depthfirst-proxy
kubectl -n depthfirst-proxy create secret generic depthfirst-token --from-file=token=./depthfirst-token.txt
kubectl -n depthfirst-proxy create secret tls internal-registry-tls --cert=./tls.crt --key=./tls.key
```

The token file must contain only the registry token, without a trailing newline. Write a `customer-values.yaml` file (see `helm show values oci://ghcr.io/patcherai/firewall-helm-charts/depthfirst-proxy` for all options):

```yaml
internalDomain: packages.customer.example
depthfirstTokenSecret: depthfirst-token
tlsCertificateSecret: internal-registry-tls
networkPolicy:
  allowedNamespaces: [ci, builds]
```

Install the published OCI chart from GitHub Container Registry:

```sh
helm upgrade --install depthfirst-proxy \
  oci://ghcr.io/patcherai/firewall-helm-charts/depthfirst-proxy \
  --version 0.3.0 \
  --namespace depthfirst-proxy --create-namespace \
  --values customer-values.yaml --wait --timeout 5m
```

You can also download a packaged `.tgz` from [GitHub Releases](https://github.com/patcherai/firewall-helm-charts/releases) or install from a local clone (`./chart`).

Point internal DNS for `internalDomain` at the Service's ClusterIP. Clients outside the cluster need an internal gateway or load balancer. The chart references existing Secrets and never puts the token in Helm values or creates a token Secret.

The default NetworkPolicy allows ingress only from the namespaces listed in `networkPolicy.allowedNamespaces` (an empty list denies all incoming client traffic) and restricts egress to DNS (UDP/TCP 53 and 5353) and TCP 443 excluding link-local/cloud metadata (`169.254.0.0/16`). Tighten `networkPolicy.egress.allowedCIDRs` to your firewall's IP ranges if desired. Enforcement requires a compatible CNI. NetworkPolicies are additive, so another policy can grant additional access. Set `networkPolicy.enabled: false` only when other rules already provide the intended access control.

Pods run as non-root (`nginx/nginx-unprivileged`, UID/GID 101) with `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, `RuntimeDefault` seccomp, all Linux capabilities dropped, and `/etc/nginx/conf.d` backed by an in-memory `emptyDir` so rendered credentials are not written to disk. Restrict RBAC (especially `pods/exec`) on the release namespace.

## Autoscaling and PodDisruptionBudget

Both resources are opt-in and disabled by default (`autoscaling.enabled: false`, `podDisruptionBudget.enabled: false`):

```yaml
autoscaling:
  enabled: true
  minReplicas: 2
  maxReplicas: 10
  targetCPUUtilizationPercentage: 80
  targetMemoryUtilizationPercentage: null
  behavior: {}

podDisruptionBudget:
  enabled: true
  minAvailable: 1
  maxUnavailable: null
```

- When `autoscaling.enabled` is `true`, the chart creates an `autoscaling/v2` `HorizontalPodAutoscaler` targeting the Deployment and omits `spec.replicas` from the Deployment so `helm upgrade` does not override the active replica count. At least one of `targetCPUUtilizationPercentage` or `targetMemoryUtilizationPercentage` must be set (requires a metrics server in the cluster).
- When `podDisruptionBudget.enabled` is `true`, the chart creates a `policy/v1` `PodDisruptionBudget`. Set either `minAvailable` or `maxUnavailable` (non-negative integer or percentage string such as `"50%"`), not both; if neither is set, it defaults to `minAvailable: 1`.
- Use `podAnnotations` (map of string values) to attach custom annotations to proxy pods alongside the chart's built-in `checksum/config` annotation.

## Client endpoints

Clients do not need the depthfirst token:

| Ecosystem | Endpoint or setting |
| --- | --- |
| npm, pnpm, Yarn, Bun | Registry `https://packages.customer.example/npm/` |
| pip | `PIP_INDEX_URL=https://packages.customer.example/pypi/simple/` |
| uv | `UV_DEFAULT_INDEX=https://packages.customer.example/pypi/simple/` |
| Go | `GOPROXY=https://packages.customer.example/go`, without a direct fallback |
| Maven Central | Mirror or repository `https://packages.customer.example/mavenCentral/` |
| JitPack | Repository `https://packages.customer.example/jitpack/` |
| RubyGems, Bundler | Gem source or mirror `https://packages.customer.example/rubygems/` |
| Cargo | Source replacement `sparse+https://packages.customer.example/cratesio/` |

Use each client's native registry configuration. uv does not inherit pip configuration. Go checksum-database access is separate; retain verification through direct access or a separately configured proxy. Existing lockfiles may contain public URLs that need updating. Confirm that the required ecosystems are enabled on the customer's firewall deployment.

Cargo's `auth-required: false` applies to the internal relay endpoint. The relay still authenticates to depthfirst. It does not disable authentication for private registries; separately configured private Cargo registries retain their own credentials and URLs. This chart does not implement private upstream routing or publishing, and strips upstream-delegation headers supplied by callers.

## Routing and rewriting

The relay preserves the original path and query for `GET` and `HEAD` requests to every non-reserved path, without an ecosystem allow-list. Other HTTP methods return `403`, and client `Authorization`, `Cookie`, and `Request-DF-*` headers are stripped. Control/admin roots (`api`, `admin`, `malware`, `login`, `decide`, `heartbeat`, `health`, and `_next`) return `404` locally. `/healthz` is the relay's local health check.

HTML, JSON, XML, and application media types ending in `+json` or `+xml` have absolute firewall URL prefixes replaced with the internal HTTPS origin. URL suffixes are preserved. Binary responses and plain-text indexes pass through unchanged. Cargo's local `config.json` supplies its internal download URL and client-auth setting. New protocols with signed metadata, different encodings, or additional configuration may need further handling.

When `artifactStreaming: true` is set, NGINX attaches `Request-DF-Artifact-Delivery: depthfirst-proxy` to upstream requests. Approved artifact requests receive a same-origin `302` redirect to `/downloads/<ticket>`, which NGINX streams back to the client with `proxy_buffering off` (no disk spooling or body rewriting). By default (`artifactStreaming: false`), any caller-supplied `Request-DF-Artifact-Delivery` header is stripped and depthfirst redirects clients directly to public registries/CDNs.

`upstream.host` selects the firewall endpoint and defaults to `firewall.depthfirst.com`. It is not a private-package-registry routing setting. For an endpoint using a private CA, `upstream.caCertificateSecret` can name a Secret containing `ca.crt`. Otherwise NGINX uses its system CA bundle. Upstream certificate and hostname verification are always enabled. The kind test uses these settings to target its local mock without changing the production template.

## Rotate a credential or certificate

Issue a replacement token, update the existing Secret, and restart the Deployment:

```sh
kubectl -n depthfirst-proxy create secret generic depthfirst-token \
  --from-file=token=./depthfirst-token.txt --dry-run=client -o yaml | kubectl apply -f -
kubectl -n depthfirst-proxy rollout restart deployment/depthfirst-proxy
kubectl -n depthfirst-proxy rollout status deployment/depthfirst-proxy
```

Verify an allowed install through the internal endpoint before revoking the old token. Restart after updating either TLS or upstream CA Secrets too. Chart configuration changes trigger a rollout during `helm upgrade`.

## Render and package

From the folder containing this chart:

```sh
helm lint ./chart --strict --values ./chart/values.example.yaml
helm template depthfirst-proxy ./chart --namespace depthfirst-proxy --values ./chart/values.example.yaml
helm package ./chart
```

Default hostname and Secret names are intentionally empty; schema validation requires them before rendering. Use the packaged `.tgz` instead of `./chart` when installing a downloaded package.
