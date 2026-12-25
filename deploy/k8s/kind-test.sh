#!/usr/bin/env bash
# Deploys pulsewatch to the current kind cluster with the real rollout.sh,
# smoke-tests it, ships a deliberately broken release, and rolls it back.
#
# Usage: ./kind-test.sh <backend-image> <frontend-image>
# Both images must already exist in the local Docker daemon.
#
# Needs: a running kind cluster (CLUSTER, default "pulsewatch"), kubectl,
# kustomize, docker, curl, openssl. With INGRESS=1 (the default) the cluster
# must come from kind-cluster.yaml and the checks go through ingress-nginx;
# INGRESS=0 checks the Services through port-forwards instead. NETPOL=0 skips
# the NetworkPolicy check, for hosts whose kernel cannot enforce policies.
set -euo pipefail

BACKEND_IMAGE="${1:?backend image required}"
FRONTEND_IMAGE="${2:?frontend image required}"
CLUSTER="${CLUSTER:-pulsewatch}"
INGRESS="${INGRESS:-1}"
NETPOL="${NETPOL:-1}"
NAMESPACE=pulsewatch
INGRESS_NGINX_VERSION=controller-v1.11.3 # matches chart 4.11.3 in infra/terraform

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export OVERLAY_DIR="${SCRIPT_DIR}/overlays/kind"
WORK="$(mktemp -d)"
cp "${OVERLAY_DIR}/kustomization.yaml" "${WORK}/kustomization.yaml.orig"
cleanup() {
  # rollout.sh edits the overlay in place; put the committed file back.
  cp "${WORK}/kustomization.yaml.orig" "${OVERLAY_DIR}/kustomization.yaml"
  jobs -p | xargs -r kill 2>/dev/null || true
  rm -rf "${WORK}"
}
trap cleanup EXIT

# Refuse to touch anything but the kind cluster.
kubectl config use-context "kind-${CLUSTER}"
k() { kubectl -n "${NAMESPACE}" "$@"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

load() {
  docker save --platform linux/amd64 "$1" -o "${WORK}/image.tar"
  kind load image-archive "${WORK}/image.tar" --name "${CLUSTER}"
}

echo "==> Loading images into the cluster"
# Third-party images come through mirror.gcr.io and are preloaded, so the
# cluster itself never pulls from Docker Hub.
for pair in \
  "mirror.gcr.io/library/postgres:16-alpine postgres:16-alpine" \
  "mirror.gcr.io/library/redis:7-alpine redis:7-alpine" \
  "migrate/migrate:v4.19.1 migrate/migrate:v4.19.1" \
  "otel/opentelemetry-collector-contrib:0.159.0 otel/opentelemetry-collector-contrib:0.159.0"; do
  read -r source name <<<"${pair}"
  docker pull --quiet --platform linux/amd64 "${source}"
  docker tag "${source}" "${name}"
  load "${name}"
done
load "${BACKEND_IMAGE}"
load "${FRONTEND_IMAGE}"

if [ "${INGRESS}" = 1 ]; then
  echo "==> Installing ingress-nginx"
  kubectl apply -f "${INGRESS_MANIFEST:-https://raw.githubusercontent.com/kubernetes/ingress-nginx/${INGRESS_NGINX_VERSION}/deploy/static/provider/kind/deploy.yaml}"
  kubectl -n ingress-nginx rollout status deployment/ingress-nginx-controller --timeout=300s
fi

echo "==> Creating the namespace and throwaway secrets (Terraform's job in production)"
kubectl create namespace "${NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -
db_password="$(openssl rand -hex 16)"
k create secret generic pulsewatch-app-secrets \
  --from-literal=POSTGRES_USER=pulsewatch \
  --from-literal=POSTGRES_PASSWORD="${db_password}" \
  --from-literal=POSTGRES_DB=pulsewatch \
  --from-literal=DATABASE_URL="postgres://pulsewatch:${db_password}@postgres:5432/pulsewatch?sslmode=disable" \
  --from-literal=SESSION_SIGNING_SECRET="$(openssl rand -hex 32)" \
  --from-literal=ALERT_CHANNEL_ENCRYPTION_KEY="$(openssl rand -base64 32)"

echo "==> First install, on an empty cluster"
"${SCRIPT_DIR}/rollout.sh" "${NAMESPACE}" "${BACKEND_IMAGE}" "${FRONTEND_IMAGE}"

if [ "${INGRESS}" = 1 ]; then
  WEB=http://localhost:8080
  API=http://localhost:8080
  AGENT=http://localhost:8080
else
  WEB=http://localhost:13000
  API=http://localhost:18080
  AGENT=http://localhost:18081
fi

forward() {
  [ "${INGRESS}" = 1 ] && return 0
  jobs -p | xargs -r kill 2>/dev/null || true
  kubectl -n "${NAMESPACE}" port-forward service/frontend 13000:3000 >/dev/null &
  kubectl -n "${NAMESPACE}" port-forward service/backend-operator 18080:8080 >/dev/null &
  kubectl -n "${NAMESPACE}" port-forward service/backend-agent 18081:8081 >/dev/null &
}

expect() { # expect <status> <description> <curl args...>
  local want="$1" what="$2" got=""
  shift 2
  for _ in $(seq 1 30); do
    got="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$@" || true)"
    [ "${got}" = "${want}" ] && { echo "ok: ${what} (${got})"; return 0; }
    sleep 2
  done
  fail "${what}: wanted ${want}, got ${got}"
}

smoke() {
  forward
  expect 200 "frontend health" "${WEB}/health"
  # 401 rather than 503 means the backend queried the database.
  expect 401 "operator API rejects a bad login" -H 'Content-Type: application/json' \
    -d '{"email":"nobody@example.invalid","password":"wrong-password"}' "${API}/api/v1/auth/login"
  expect 401 "agent API rejects a missing credential" "${AGENT}/api/v1/agent/assignments"
}

echo "==> Smoke test"
smoke

latest="$(basename "$(ls "${SCRIPT_DIR}"/../../backend/migrations/*.up.sql | sort | tail -1)" | cut -d_ -f1)"
applied="$(k exec statefulset/postgres -- psql -U pulsewatch -d pulsewatch -tAc \
  "select lpad(version::text, 6, '0') || ' ' || dirty from schema_migrations")"
[ "${applied}" = "${latest} false" ] || fail "schema is '${applied}', expected '${latest} false'"
echo "ok: schema is at migration ${latest}"

if [ "${NETPOL}" = 1 ]; then
  echo "==> NetworkPolicy: a pod that is not the backend must not reach Postgres"
  # The sleep lets the policy engine learn the new pod before it connects.
  k run intruder --image=postgres:16-alpine --image-pull-policy=Never --restart=Never \
    --command -- sh -c 'sleep 10; pg_isready -h postgres -t 5'
  k wait --for=jsonpath='{.status.phase}'=Failed pod/intruder --timeout=60s ||
    fail "an unlabelled pod reached Postgres"
  k delete pod intruder
  echo "ok: blocked"
fi

echo "==> Shipping a broken release; the old pod must keep serving"
printf 'FROM %s\nCMD ["false"]\n' "${BACKEND_IMAGE}" >"${WORK}/Dockerfile"
docker build --quiet -t pulsewatch-backend:broken "${WORK}"
load pulsewatch-backend:broken
if ROLLOUT_TIMEOUT=60s "${SCRIPT_DIR}/rollout.sh" "${NAMESPACE}" pulsewatch-backend:broken "${FRONTEND_IMAGE}"; then
  fail "rollout.sh reported success for a release that cannot start"
fi
smoke

echo "==> Rolling back"
k rollout undo deployment/backend
k rollout status deployment/backend --timeout=180s
running="$(k get deployment backend -o jsonpath='{.spec.template.spec.containers[0].image}')"
[ "${running}" = "${BACKEND_IMAGE}" ] || fail "rolled back to '${running}', expected '${BACKEND_IMAGE}'"
smoke

echo "==> PASS"
