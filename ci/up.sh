#!/usr/bin/env bash
# Sets up the whole chart in a kind cluster with Andorra as the region, builds tiles
# and routing graph, and tests the whole thing -- including live traffic from a fake
# NDW feed. Idempotent: running it again updates an existing cluster.
#
#   ci/up.sh            everything
#   SCREENSHOTS=1 ci/up.sh   also the screenshots for the App Store
#   ci/up.sh --down     tear the cluster down again
#
# Expects the web build in app/build/web (flutter build web). Works with docker and
# with podman (KIND_EXPERIMENTAL_PROVIDER=podman).
set -euo pipefail
cd "$(dirname "$0")/.."

CLUSTER=${CLUSTER:-homemaps}
NS=${NS:-homemaps}
RELEASE=${RELEASE:-hm}
# Only for the final line: the port on which you want to open the app locally.
LOCAL_PORT=${LOCAL_PORT:-8080}
ENGINE=${ENGINE:-$(command -v docker >/dev/null 2>&1 && [ -z "${KIND_EXPERIMENTAL_PROVIDER:-}" ] && echo docker || echo podman)}
K="kubectl --context kind-$CLUSTER -n $NS"

if [ "${1:-}" = "--down" ]; then
  kind delete cluster --name "$CLUSTER"
  exit 0
fi

step() { printf '\n== %s\n' "$*"; }

step "building images ($ENGINE)"
test -f app/build/web/index.html || { echo "app/build/web is missing: run 'flutter build web' in app/ first"; exit 1; }
$ENGINE build -q -t homemaps-web:ci -f docker/web/Dockerfile .
$ENGINE build -q -t homemaps-traffic:ci -f importer/Dockerfile importer

step "kind cluster $CLUSTER"
kind get clusters 2>/dev/null | grep -qx "$CLUSTER" || kind create cluster --name "$CLUSTER" --wait 120s
for image in homemaps-web:ci homemaps-traffic:ci; do
  if [ "$ENGINE" = podman ]; then
    # `kind load docker-image` only knows the docker daemon.
    $ENGINE save "localhost/$image" -o "/tmp/$CLUSTER-${image%%:*}.tar"
    kind load image-archive "/tmp/$CLUSTER-${image%%:*}.tar" --name "$CLUSTER"
    rm -f "/tmp/$CLUSTER-${image%%:*}.tar"
  else
    kind load docker-image "$image" --name "$CLUSTER"
  fi
done

step "map sources"
# From ci/.work/sources if they are there; otherwise fetched now, once.
ci/sources.sh || { echo "the map sources are not complete; see above"; exit 1; }

step "fake NDW feed and map sources"
kubectl --context "kind-$CLUSTER" create namespace "$NS" --dry-run=client -o yaml | kubectl --context "kind-$CLUSTER" apply -f -
FEEDS=$(mktemp -d)
python3 ci/fake-ndw/generate.py "$FEEDS" >/dev/null
cp ci/fake-ndw/server.py "$FEEDS/"
$K create configmap fake-ndw --from-file="$FEEDS" --dry-run=client -o yaml | $K apply -f -
$K apply -f ci/fake-ndw/fake-ndw.yaml
rm -rf "$FEEDS"
# The sources live in the pod (an emptyDir): put them there before anything
# asks for them. Again on every run; a restarted pod has lost them.
$K rollout status deploy/fake-ndw --timeout=5m
FAKE=$($K get pod -l app=fake-ndw --field-selector=status.phase=Running -o name | head -1)
for file in ci/.work/sources/*; do
  $K cp "$file" "${FAKE#pod/}:/srv/$(basename "$file")"
done

step "installing chart"
PREFIX=$( [ "$ENGINE" = podman ] && echo localhost/ || echo "" )
# Whether this is a second run on a cluster that is there already.
RUNNING=$($K get deploy "$RELEASE-homemaps-valhalla" -o name 2>/dev/null || true)
helm --kube-context "kind-$CLUSTER" upgrade --install "$RELEASE" chart/homemaps -n "$NS" \
  -f ci/values-andorra.yaml \
  --set web.image.repository="${PREFIX}homemaps-web" \
  --set valhalla.traffic.image.repository="${PREFIX}homemaps-traffic"

# The tag `ci` doesn't change, so a newly loaded image only reaches the pod after a
# restart. The importer's too, on a second run: that would otherwise test the
# importer of the first. (On a fresh install its pod has not started yet.)
$K rollout restart "deploy/$RELEASE-homemaps-web" >/dev/null
if [ -n "$RUNNING" ]; then $K rollout restart "$RUNNING" >/dev/null; fi

step "build jobs (tiles and routing graph)"
for pair in "tiles-planetiler:planetiler-initial" "valhalla-build:valhalla-initial"; do
  cronjob="$RELEASE-homemaps-${pair%%:*}"; job="${pair##*:}"
  # A failed job from a previous run blocks a new attempt.
  if [ "$($K get job "$job" -o jsonpath='{.status.failed}' 2>/dev/null || true)" != "" ]; then
    $K delete job "$job" --wait
  fi
  $K get job "$job" >/dev/null 2>&1 || $K create job --from="cronjob/$cronjob" "$job"
done
# Don't wait 30 minutes blindly: a job that fails (a source server that is down,
# like geofabrik for planetiler) must stop the run right away.
for _ in $(seq 1 180); do
  finished=0
  for job in valhalla-initial planetiler-initial; do
    state=$($K get job "$job" -o jsonpath='{range .status.conditions[?(@.status=="True")]}{.type} {end}')
    case "$state" in
      *Failed*)
        echo "job $job failed:"; $K get pods
        $K logs "job/$job" --all-containers --tail=40 || true
        exit 1 ;;
      *Complete*) finished=$((finished + 1)) ;;
    esac
  done
  [ "$finished" -eq 2 ] && break
  sleep 10
done
[ "$finished" -eq 2 ] || { echo "build jobs not finished within 30 minutes"; $K get pods; exit 1; }
# The swap step doesn't fail the job when it can't restart the pod (the build
# is done by then), so a job that lost its way to the API would pass unnoticed
# here: on a fresh install the pods find the files by themselves.
for job in valhalla-initial planetiler-initial; do
  # Into a variable first: logs that cannot be read are not logs without the line.
  swap=$($K logs "job/$job" -c swap) || { echo "no logs of the swap step of job $job"; exit 1; }
  if grep -q "restart it by hand" <<<"$swap"; then
    echo "job $job could not restart its pod:"; tail -20 <<<"$swap"
    exit 1
  fi
done

step "waiting until everything runs"
# Per deployment: without a name `rollout status` doesn't wait for a restart that
# was only just requested.
for deploy in $($K get deploy -o name); do
  $K rollout status "$deploy" --timeout=15m
done

step "helm test"
helm --kube-context "kind-$CLUSTER" test "$RELEASE" -n "$NS" --logs

step "live traffic"
ci/e2e/traffic_cluster.sh "$CLUSTER" "$NS" "$RELEASE"

step "app in the browser"
if python3 -c 'import playwright' 2>/dev/null; then
  # A free port, so a locally running app (on LOCAL_PORT) doesn't get in the way.
  TEST_PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("",0)); print(s.getsockname()[1])')
  $K port-forward "svc/$RELEASE-homemaps-web" "$TEST_PORT:8080" >/dev/null 2>&1 &
  PORT_FORWARD_PID=$!
  trap 'kill $PORT_FORWARD_PID 2>/dev/null || true' EXIT
  for _ in $(seq 1 30); do
    curl -fs "http://127.0.0.1:$TEST_PORT/healthz" >/dev/null && break
    sleep 1
  done
  curl -fsS "http://127.0.0.1:$TEST_PORT/healthz" >/dev/null || { echo "the port-forward to the web pod does not answer"; exit 1; }
  # From Andorra la Vella to Encamp.
  python3 ci/e2e/app_browser.py "http://127.0.0.1:$TEST_PORT" 42.5063,1.5218 42.5343,1.5801
  # For the App Store (release.yml fetches them from the green build of main).
  if [ -n "${SCREENSHOTS:-}" ]; then
    step "screenshots for the App Store"
    python3 ci/e2e/screenshots.py "http://127.0.0.1:$TEST_PORT" 42.5063,1.5218 Encamp
  fi
  kill $PORT_FORWARD_PID 2>/dev/null || true
elif [ -n "${CI:-}" ]; then
  # Locally it is a choice; in the workflow a skipped browser test is a green
  # run that tested no app, and a release without screenshots.
  echo "no Playwright in CI: the browser test did not run"; exit 1
else
  echo "skipped: no Playwright (pip install playwright && playwright install chromium)"
fi

printf '\nDone. The app: kubectl --context kind-%s -n %s port-forward svc/%s-homemaps-web %s:8080  ->  http://localhost:%s\n' "$CLUSTER" "$NS" "$RELEASE" "$LOCAL_PORT" "$LOCAL_PORT"
