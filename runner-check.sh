#!/bin/bash
# Publishes this host's runner count for node_exporter's textfile collector, every minute:
#   github_runners_configured  runner containers in this stack
#   github_runners_up          of those, up for at least MIN_UP_S
# The alert on them is in servers-admin (prometheus/alerts/github-runners.yml).
set -euo pipefail

OUT=/metrics/github_runners.prom
# A blocked or crash-looping runner exits within seconds; Docker waits up to 60 s between restarts.
MIN_UP_S=60

project=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$(hostname)")

check() {
  local ids now state started up=0 configured=0
  ids=$(docker ps -aq --filter "label=com.docker.compose.project=$project" --filter label=com.docker.compose.service=runner)
  now=$(date +%s)
  for id in $ids; do
    configured=$((configured + 1))
    read -r state started < <(docker inspect -f '{{.State.Status}} {{.State.StartedAt}}' "$id")
    if [[ $state == running ]] && ((now - $(date -d "$started" +%s) >= MIN_UP_S)); then
      up=$((up + 1))
    fi
  done
  cat > "$OUT.tmp" <<EOF
# TYPE github_runners_configured gauge
github_runners_configured $configured
# TYPE github_runners_up gauge
github_runners_up $up
EOF
  mv "$OUT.tmp" "$OUT"
}

# Stopped with the stack: no numbers rather than the last ones (GithubRunnersCheckMissing).
trap 'rm -f "$OUT"; exit 0' TERM INT

while true; do
  # A failed check leaves the file to go stale, which has its own alert (NodeTextfileStale).
  (check) || echo "check failed" >&2
  sleep 60 &
  wait $!
done
