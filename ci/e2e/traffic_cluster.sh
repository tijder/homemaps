#!/usr/bin/env bash
# Checks in the cluster that the importer has put the fake feed into Valhalla:
# the jam on the CG-2 makes "depart now" slower than the same route without live
# traffic, and the closed street is avoided. Then the layers the way the app
# gets them (through the web pod's nginx), and what is left of it all when the
# travel times feed is gone.
set -euo pipefail
CLUSTER=$1 NS=$2 RELEASE=$3
K="kubectl --context kind-$CLUSTER -n $NS"
POD=$($K get pod -l app.kubernetes.io/component=valhalla -o name | head -1)

query() { $K exec "$POD" -c traffic -- python3 -c "
import json, sys, urllib.request
r = urllib.request.urlopen(urllib.request.Request('http://localhost:8002/route', sys.argv[1].encode()), timeout=30)
print(json.load(r)['trip']['summary']['time'])" "$1"; }

ROUTE='"locations":[{"lat":42.5361,"lon":1.5828},{"lat":42.5670,"lon":1.5990}],"costing":"auto","date_time":{"type":0}'
echo "waiting for the importer's first cycle"
for _ in $(seq 1 30); do
  edges=$($K exec "$POD" -c traffic -- python3 -c "
import urllib.request
for line in urllib.request.urlopen('http://localhost:9100/metrics', timeout=5).read().decode().splitlines():
    if line.startswith('homemaps_traffic_edges_with_speed '): print(int(float(line.split()[1])))" 2>/dev/null || echo 0)
  [ "${edges:-0}" -gt 0 ] && break
  sleep 10
done
echo "edges with live speed: ${edges:-0}"
[ "${edges:-0}" -gt 0 ] || { $K logs "$POD" -c traffic --tail=40; exit 1; }

live=$(query "{$ROUTE}")
without=$(query "{$ROUTE,\"costing_options\":{\"auto\":{\"speed_types\":[\"freeflow\",\"constrained\",\"predicted\"]}}}")
echo "CG-2 with live traffic: ${live}s, without: ${without}s"
python3 -c "import sys; sys.exit(0 if float('$live') > float('$without') * 1.5 else 'live traffic has no effect')"
echo "live traffic works"

# The layers as the app fetches them: through nginx in the web pod, by the
# paths of app/lib/models/app_config.dart. Asking the importer itself would
# pass with a wrong upstream, port or rewrite in between.
WEB="http://$RELEASE-homemaps-web:8080"
# through <path>: the JSON of a layer on stdout. Asked for gzip, like a browser
# and Dart do: the importer compresses it itself and nginx must pass that on
# with its Content-Encoding.
through() { $K exec "$POD" -c traffic -- python3 -c "
import gzip, sys, urllib.request
request = urllib.request.Request('$WEB' + sys.argv[1], headers={'Accept-Encoding': 'gzip'})
with urllib.request.urlopen(request, timeout=10) as response:
    assert response.headers.get('Content-Encoding') == 'gzip', f'{sys.argv[1]}: not gzip: {dict(response.headers)}'
    assert 'max-age' in (response.headers.get('Cache-Control') or ''), f'{sys.argv[1]}: no Cache-Control'
    sys.stdout.write(gzip.decompress(response.read()).decode())" "$1"; }
# kinds: the kinds in the traffic layer, and whether it says its speeds are current.
kinds() { through /traffic | python3 -c "
import json, sys
layer = json.load(sys.stdin)
assert layer['type'] == 'FeatureCollection'
print(' '.join(sorted({f['properties']['kind'] for f in layer['features']})), 'speeds=' + json.dumps(layer.get('speeds')))"; }
metric() { $K exec "$POD" -c traffic -- python3 -c "
import sys, urllib.request
for line in urllib.request.urlopen('http://localhost:9100/metrics', timeout=5).read().decode().splitlines():
    if line.startswith('homemaps_traffic_' + sys.argv[1] + ' '): print(line.split()[-1])" "$1" 2>/dev/null; }
# await <what> <command...>: until the command succeeds, five minutes at most.
await() {
  local what=$1; shift
  for _ in $(seq 1 60); do
    if "$@"; then return 0; fi
    sleep 5
  done
  echo "$what: not within five minutes (the layer last seen: ${layer:-none})"
  # Once more, with what it has to say for itself this time.
  kinds || true
  $K logs "$POD" -c traffic --tail=40
  exit 1
}

# The map layer from the same cycle: the jam, the closure, the accident, the
# temporary speed limit, the MSI sign gantry and the open bridge from the fake
# feed. The speed limit is on the CG-2, one carriageway: once or twice (there, and
# back if that runs over the same way). The MSI signs come from a thread of
# their own, a moment after the first cycle.
complete() { layer=$(kinds 2>/dev/null) && [ "$layer" = "accident bridge closed jam msi speed_limit speeds=true" ]; }
layer=""
await "the complete map layer" complete
echo "map layer: $layer"

# Planned closures, for "leave later": the one in the fake planning feed.
through /traffic-planned | python3 -c "
import json, sys
layer = json.load(sys.stdin)
windows = [f['properties']['windows'] for f in layer['features'] if f['properties']['kind'] == 'planned']
print('planned closures:', len(windows))
assert windows and all(windows), 'no planned closure with a window'" || { echo "traffic-planned is wrong"; exit 1; }

# Speed limits by time of day from the tileset's OSM file. Andorra may not have
# any; the file must be there though.
through /conditional-speeds | python3 -c "
import json, sys
speeds = json.load(sys.stdin)
print('speeds by time of day:', len(speeds['ways']), 'ways')" || { echo "conditional-speeds is missing"; exit 1; }

# Speed cameras from the same file: Andorra has about ten.
through /enforcement | python3 -c "
import json, sys
layer = json.load(sys.stdin)
print('speed cameras:', len(layer['features']))
assert layer['features'], 'no speed cameras'
assert all(f['geometry']['type'] == 'Point' and f['properties']['kind'] for f in layer['features'])" || { echo "enforcement is missing"; exit 1; }

# Only the travel times fail, and the importer starts into that (so it has no
# earlier ones to fall back on): it must go on with the rest. The closure and
# the accident stay, the jam goes -- from the layer, which then says
# "speeds": false, and from Valhalla's routes.
echo "taking the travel times feed down and restarting the importer"
FAKE=$($K get pod -l app=fake-ndw --field-selector=status.phase=Running -o name | head -1)
restore() { $K exec "$FAKE" -- rm -f /srv/down || true; }
trap restore EXIT
$K exec "$FAKE" -- sh -c 'echo reistijden_meetgegevens.xml.gz > /srv/down'
# The importer is process 1 of its container and stops on SIGTERM; the kubelet
# starts it again beside the Valhalla that keeps running.
$K exec "$POD" -c traffic -- python3 -c "import os, signal; os.kill(1, signal.SIGTERM)" || true
# While the container restarts there is no answer at all; that is not it yet.
without_speeds() { layer=$(kinds 2>/dev/null) && [ "${layer##* }" = "speeds=false" ]; }
await "a layer that says it has no speeds" without_speeds
echo "map layer without travel times: $layer"
has() { case " $layer " in *" $1 "*) return 0 ;; esac; return 1; }
if has jam; then echo "a jam without travel times"; exit 1; fi
has accident && has closed || { echo "the layer lost more than its speeds"; exit 1; }
[ "$(metric 'feed_failures_total{feed="travel_times"}' | cut -d. -f1)" -ge 1 ] || { echo "the failed feed is not in the metrics"; exit 1; }
[ "$(metric edges_with_speed | cut -d. -f1)" = 0 ] || { echo "speeds written without travel times"; exit 1; }
[ "$(metric edges_closed | cut -d. -f1)" -ge 1 ] || { echo "the closure is gone with the travel times"; exit 1; }
[ "$(metric cycles_failed_total | cut -d. -f1)" = 0 ] || { echo "the cycle failed on the travel times"; exit 1; }
live=$(query "{$ROUTE}")
echo "CG-2 without travel times: ${live}s (without live traffic: ${without}s)"
python3 -c "import sys; sys.exit(0 if float('$live') < float('$without') * 1.2 else 'the jam is still in the routes')"

# And back: what comes after this (the app in the browser, the screenshots)
# wants the jam again.
restore
trap - EXIT
await "the travel times coming back" complete
echo "map layer with travel times again: $layer"
