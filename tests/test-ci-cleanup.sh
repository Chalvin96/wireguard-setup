#!/bin/bash
set -euo pipefail
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
temporary=$(mktemp -d)
trap 'rm -rf "$temporary"' EXIT
mkdir -p "$temporary/bin" "$temporary/metrics"
python3 - "$repo_root" "$temporary" <<'PY'
import shlex
import sys
from pathlib import Path
from jinja2 import Environment
root, temporary = map(Path, sys.argv[1:])
environment = Environment(trim_blocks=True)
environment.filters['quote'] = shlex.quote
source = (root / 'ansible/roles/ci-maintenance/templates/ci-cleanup.sh.j2').read_text()
source = source.replace('/run/lock/ci-cleanup.lock', str(temporary / 'lock'))
source = source.replace('/var/lib/prometheus/node-exporter', str(temporary / 'metrics'))
(temporary / 'cleanup').write_text(environment.from_string(source).render(github_runner_home=str(temporary / 'ci home'), ci_cleanup_pressure_percent=80, ci_cleanup_orphan_hours=6, ci_cleanup_tmp_minutes=180, ci_cleanup_builder_max_space='4GB'))
PY
cat > "$temporary/bin/docker" <<'EOF2'
#!/bin/bash
case "$1" in
    ps) printf 'old\nnew\n'; exit ;;
    inspect) echo "old $(date -u -d '-7 hours' +%FT%TZ)"; echo "new $(date -u -d '-1 hour' +%FT%TZ)"; exit ;;
esac
echo "docker $*" >> "$CALLS"
[[ "$*" != *"${FAIL_ON:-never}"* ]]
EOF2
cat > "$temporary/bin/df" <<'EOF2'
#!/bin/bash
[[ "$*" == "--output=pcent $RUNNER_HOME" ]] || exit 2
printf 'Use%%\n %s%%\n' "${DF_PCT:-42}"
EOF2
chmod +x "$temporary/bin/"*
export PATH="$temporary/bin:$PATH" CALLS="$temporary/calls" RUNNER_HOME="$temporary/ci home"
metric() { grep -qx "$1" "$temporary/metrics/$2.prom"; }

# Normal: the light prunes run, even while jobs are active.
: > "$CALLS"
bash "$temporary/cleanup"
diff - "$CALLS" <<'EOF2'
docker rm -fv old
docker container prune -f --filter until=6h
docker image prune -f
docker volume prune -f
docker network prune -f
docker builder prune -af --filter until=24h
docker builder prune -af --max-used-space 4GB
EOF2
metric 'ci_cleanup_success 1' ci-cleanup
grep -q '^ci_cleanup_last_run_timestamp_seconds [0-9]\+$' "$temporary/metrics/ci-cleanup.prom"
metric 'ci_data_used_percent 42' ci-disk

# Disk pressure: all unused images, volumes and cache go too.
: > "$CALLS"
DF_PCT=85 bash "$temporary/cleanup"
diff - "$CALLS" <<'EOF2'
docker rm -fv old
docker container prune -f --filter until=6h
docker image prune -f
docker volume prune -f
docker network prune -f
docker builder prune -af --filter until=24h
docker builder prune -af --max-used-space 4GB
docker image prune -af
docker volume prune -af
docker builder prune -af
EOF2
metric 'ci_data_used_percent 85' ci-disk

# Just below the threshold stays light.
: > "$CALLS"
DF_PCT=79 bash "$temporary/cleanup"
test "$(wc -l < "$CALLS")" -eq 7

# A failing prune is reported, and the others still run.
: > "$CALLS"
if FAIL_ON='image prune' bash "$temporary/cleanup"; then exit 1; fi
test "$(wc -l < "$CALLS")" -eq 7
metric 'ci_cleanup_success 0' ci-cleanup
metric 'ci_data_used_percent 42' ci-disk
# Runner directories: stale versions, update staging, old tmp, idle stores.
r="$RUNNER_HOME/runner-1"
mkdir -p "$r"/{tmp/dotnet-diagnostic-1-2-socket,bin.2.1.0,bin.2.2.0,externals.2.1.0,externals.2.2.0,_work/_update,tmp/old,tmp/new,_work/.pnpm-store/v11,home/setup-pnpm/node_modules/.bin/store/v11}
ln -s "$r/bin.2.2.0" "$r/bin"
touch -d '-1 day' "$r/_work/_update" "$r/tmp/old" "$r/tmp/dotnet-diagnostic-1-2-socket" "$r/_work/.pnpm-store/v11" "$r/_work/.pnpm-store"
touch -d '-2 days' "$r/_work/.pnpm-store/v11" "$r/_work/.pnpm-store"
: > "$CALLS"
bash "$temporary/cleanup"
cd "$r"
test "$(ls -d bin.* externals.* | tr '\n' ' ')" = 'bin.2.2.0 externals.2.2.0 '
test ! -e _work/_update && test ! -e tmp/old && test -d tmp/new && test -e tmp/dotnet-diagnostic-1-2-socket
test ! -e _work/.pnpm-store
test -d home/setup-pnpm/node_modules/.bin/store/v11  # written to recently: kept
cd - > /dev/null
echo 'PASS: prunes while busy, orphan containers, pressure prune, failure metric, disk metric and runner directories.'
