#!/bin/sh
set -eu

: "${INTERNAL_DOMAIN:?}"
: "${MOCK_HOST:?}"
: "${EXPECTED_TOKEN:?}"
EXPECTED_DELIVERY=${EXPECTED_DELIVERY:-}

request() {
  request_path=$1
  shift
  curl --path-as-is --silent --show-error --fail --max-time 10 \
    --cacert /test/ca.crt "https://$INTERNAL_DOMAIN$request_path" "$@"
}

body=$(request '/npm/@scope%2Ffixture?value=a%2Fb' \
  -D /tmp/root.headers \
  -H 'Authorization: Bearer caller-token' \
  -H 'Cookie: session=caller-cookie' \
  -H 'Request-DF-Url: https://untrusted.example/' \
  -H 'Request-DF-Upstream-Authorization: Bearer caller-upstream' \
  -H 'Request-DF-Signature: caller-signature' \
  -H 'Request-DF-Artifact-Delivery: caller-override')
printf '%s' "$body" | grep -Fq "\"auth\":\"Bearer $EXPECTED_TOKEN\""
printf '%s' "$body" | grep -Fq "\"intended\":\"\",\"credential\":\"\",\"signature\":\"\",\"delivery\":\"$EXPECTED_DELIVERY\",\"cookie\":\"\""
if grep -Eiq '^Server:.*nginx/[0-9]' /tmp/root.headers; then
  echo 'Server header leaked NGINX version' >&2
  exit 1
fi
printf '%s' "$body" | grep -Fq '"uri":"/npm/@scope%2Ffixture?value=a%2Fb"'
printf '%s' "$body" | grep -Fq "https://$INTERNAL_DOMAIN/npm/fixture/-/fixture-1.tgz"
printf '%s' "$body" | grep -Fq "https://$INTERNAL_DOMAIN/pypi/packages/fixture.whl"
printf '%s' "$body" | grep -Fq '"integrity":"sha512-keep"'

for path in /go/module/@v/list /mavenCentral/group/artifact/1/artifact-1.pom /jitpack/group/artifact/1/artifact-1.pom /cratesio/fi/xt/fixture /future-registry/package /apiculture/package; do
  request "$path" | grep -Fq "\"auth\":\"Bearer $EXPECTED_TOKEN\""
done

for extension in json futurejson xml futurexml html textxml; do
  body=$(request "/metadata/fixture.$extension" -D /tmp/metadata.headers)
  [ "$body" = "https://$INTERNAL_DOMAIN/future-registry/pkg?download=1#keep https://$INTERNAL_DOMAIN/another-future/pkg https://external.example/unmodified" ]
  if grep -Fiq 'ETag:' /tmp/metadata.headers; then
    echo 'Transformed metadata retained its original ETag' >&2
    exit 1
  fi
done
for extension in bin txt jsonp; do
  body=$(request "/metadata/fixture.$extension" -D /tmp/metadata.headers)
  [ "$body" = "https://$MOCK_HOST/future-registry/pkg?download=1#keep https://$MOCK_HOST/another-future/pkg https://external.example/unmodified" ]
  grep -Fiq 'ETag: "fixture-validator"' /tmp/metadata.headers
done

request /cratesio/config.json | grep -Fq "{\"dl\":\"https://$INTERNAL_DOMAIN/cratesio/crates\",\"auth-required\":false}"
[ "$(request /rubygems/versions -D /tmp/gems.headers)" = 'compact-index-fixture' ]
grep -Fiq 'Repr-Digest: fixture-digest' /tmp/gems.headers
request /go/module/@v/v1.0.0.zip -D /tmp/redirect.headers >/dev/null
if [ "$EXPECTED_DELIVERY" = "depthfirst-proxy" ]; then
  grep -Fiq 'Location: /downloads/mock-ticket' /tmp/redirect.headers
  streamed=$(request /downloads/mock-ticket -D /tmp/streamed.headers)
  [ "$streamed" = 'streamed-artifact-bytes' ]
  grep -Fiq 'ETag: "streamed-fixture"' /tmp/streamed.headers
else
  grep -Fiq 'Location: https://cdn.example.invalid/module.zip' /tmp/redirect.headers
fi

for prefix in api admin malware login decide heartbeat health _next; do
  for suffix in '' / /nested; do
    status=$(request "/$prefix$suffix" --no-fail --output /dev/null --write-out '%{http_code}')
    [ "$status" = 404 ]
  done
done
for path in '/%61pi/v1/policy' '/future-registry/../api/v1/policy'; do
  [ "$(request "$path" --no-fail --output /dev/null --write-out '%{http_code}')" = 404 ]
done
for method in POST PUT DELETE PATCH; do
  [ "$(request /npm/fixture -X "$method" --no-fail --output /dev/null --write-out '%{http_code}')" = 403 ]
done
[ "$(request /checks/blocked --no-fail --output /dev/null --write-out '%{http_code}')" = 451 ]
[ "$(request /checks/failure --no-fail --output /dev/null --write-out '%{http_code}')" = 503 ]
echo 'Passed proxy routing, metadata, credential, Cargo, redirect, and error-response checks.'
