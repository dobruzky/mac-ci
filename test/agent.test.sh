#!/bin/bash
# End-to-end test of install, tick and run-runner with fake gh, docker and
# launchctl: two repositories, three pools, one shared budget. Needs bash, jq.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp=$(mktemp -d)
trap 'pkill -f "$tmp" 2>/dev/null || true; rm -rf "$tmp"' EXIT
export HOME="$tmp/home" MAC_CI_HOME="$tmp/state" MAC_CI_LOGS="$tmp/logs" CALLS="$tmp/calls"
mkdir -p "$HOME" "$tmp/bin" "$tmp/recipe/img"
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

# Fake gh: queued jobs come from $tmp/jobs-<owner>-<name>.json; every call is logged.
cat > "$tmp/bin/gh" <<'GH'
#!/bin/bash
echo "gh $*" >> "$CALLS"
args="$*"
case "$args" in
  "auth status"*) exit 0 ;;
  *"actions/runs?status=queued"*) repo=$(echo "$args" | sed -E 's#.*repos/([^/]+)/([^/]+)/.*#\1-\2#'); [[ -f "$FAKE/jobs-$repo.json" ]] && echo 101; exit 0 ;;
  *"actions/runs?status=in_progress"*) exit 0 ;;
  *"/runs/101/jobs"*) repo=$(echo "$args" | sed -E 's#.*repos/([^/]+)/([^/]+)/.*#\1-\2#'); jq -c '.[] | {labels}' "$FAKE/jobs-$repo.json"; exit 0 ;;
  *generate-jitconfig*) printf '42\tCONFIG\n'; exit 0 ;;
  *"actions/runners/42 --jq .busy"*) echo false; exit 0 ;;
  *"--method PATCH"*|*"--method POST"*|*"--method DELETE"*) exit 0 ;;
esac
echo "unexpected gh $args" >&2; exit 1
GH
# Fake docker: images listed in $FAKE/images exist; run sleeps like a busy runner.
cat > "$tmp/bin/docker" <<'DK'
#!/bin/bash
echo "docker $*" >> "$CALLS"
shift 2  # --context X
case "$1" in
  info) [[ "$*" == *NCPU* ]] && echo "8 17179869184"; exit 0 ;;
  image) grep -qxF "$3" "$FAKE/images" 2>/dev/null ;;
  build) echo "$3" >> "$FAKE/images" ;;
  run) cat >/dev/null; sleep 30 ;;
  pull) exit 0 ;;
  *) exit 0 ;;
esac
DK
printf '#!/bin/bash\necho "launchctl $*" >> "$CALLS"\n' > "$tmp/bin/launchctl"
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH" FAKE="$tmp"

# A recipe: prints a tag, "building" it the first time.
cat > "$tmp/recipe/build.sh" <<'B'
#!/bin/bash
tag="demo-runner:${1:-arm64}-w1"
docker --context orbstack image inspect "$tag" >/dev/null 2>&1 || docker --context orbstack build -t "$tag" . >&2
echo "$tag"
B
echo 'FROM scratch' > "$tmp/recipe/img/Dockerfile"

cat > "$tmp/config.json" <<'C'
{
  "budget": {"cpus": 12, "memoryGb": 64},
  "repos": [
    {"repo": "acme/app", "priority": 1, "heartbeatVariable": "MAC_HEARTBEAT",
     "imageSource": {"dir": "recipe", "files": ["build.sh", "img/Dockerfile"]},
     "pools": [{"name": "arm64", "labels": ["self-hosted", "Linux", "ARM64", "app-local"],
                "cpus": 4, "memoryGb": 8, "max": 3, "image": {"command": "build.sh"}}]},
    {"repo": "acme/site", "priority": 2,
     "imageSource": {"dir": "recipe", "files": ["build.sh"]},
     "pools": [{"name": "x64", "labels": ["self-hosted", "Linux", "X64", "site-local"], "platform": "linux/amd64",
                "cpus": 4, "memoryGb": 6, "max": 2, "image": {"command": "build.sh", "args": ["amd64"],
                "fallback": "base:1", "fallbackDockerArgs": ["--tmpfs", "/opt/hostedtoolcache"]}},
               {"name": "arm64", "labels": ["self-hosted", "Linux", "ARM64", "site-local"],
                "cpus": 4, "memoryGb": 6, "max": 2, "spare": 1, "image": {"command": "build.sh"}}]}
  ]
}
C

"$root/bin/mac-ci" check "$tmp/config.json" >/dev/null && ok "config is valid" || bad "config is valid"
echo '{"repos": [{"repo": "nope"}]}' > "$tmp/bad.json"
if "$root/bin/mac-ci" check "$tmp/bad.json" 2>/dev/null; then bad "rejects a bad config"; else ok "rejects a bad config"; fi

"$root/bin/mac-ci" install "$tmp/config.json" > "$tmp/install.out" 2>&1 || { cat "$tmp/install.out"; bad "install"; }
[[ -x "$MAC_CI_HOME/bin/mac-ci" && -f "$MAC_CI_HOME/images/acme-app/img/Dockerfile" ]] && ok "install copies script and recipes" || bad "install copies script and recipes"
grep -qxF "demo-runner:arm64-w1" "$tmp/images" && grep -qxF "demo-runner:amd64-w1" "$tmp/images" && ok "install builds images" || bad "install builds images"
grep -q "launchctl bootstrap" "$CALLS" && grep -q "<integer>15</integer>" "$HOME/Library/LaunchAgents/io.github.mac-ci.agent.plist" && ok "install loads the agent" || bad "install loads the agent"

# 3 app jobs + 2 site x64 jobs + 1 job for another runner; budget 12 CPU = 3 runners.
echo '[{"labels":["self-hosted","Linux","ARM64","app-local"]},{"labels":["self-hosted","Linux","ARM64","app-local"]},{"labels":["self-hosted","Linux","ARM64","app-local"]},{"labels":["ubuntu-latest"]}]' > "$tmp/jobs-acme-app.json"
echo '[{"labels":["self-hosted","Linux","X64","site-local"]},{"labels":["self-hosted","linux","x64","site-local"]}]' > "$tmp/jobs-acme-site.json"
: > "$CALLS"
"$MAC_CI_HOME/bin/mac-ci" tick > "$tmp/tick.out" 2>&1 || { cat "$tmp/tick.out"; bad "tick"; }
s="$MAC_CI_HOME/status.json"
[[ "$(jq -c '[.pools[] | {(.key): [.demand, .start, .blocked]}] | add' "$s")" == '{"acme-app-arm64":[3,3,0],"acme-site-x64":[2,0,2],"acme-site-arm64":[0,0,0]}' ]] \
  && ok "budget goes to the higher priority repo; the rest waits" || { bad "budget split: $(jq -c '.pools' "$s")"; }
grep -q 'variables/MAC_HEARTBEAT -f name=MAC_HEARTBEAT -f value=[1-9]' "$CALLS" && ok "heartbeat written" || bad "heartbeat written"
sleep 2
runners=("$MAC_CI_HOME/runners/acme-app-arm64."*)
[[ ${#runners[@]} == 3 ]] && ok "three runners started" || bad "three runners started"
grep -q -- '--cpus 4 --memory 8192m' "$CALLS" && grep -q 'mac-ci.repo=acme/app' "$CALLS" && grep -q 'labels\[\]=app-local' "$CALLS" \
  && ok "runner container has limits, labels and JIT registration" || bad "runner container args: $(grep 'docker.* run' "$CALLS" | head -1)"
grep -q "acme-site-x64: 2 job(s) wait for budget" "$tmp/tick.out" && ok "logs waiting jobs" || bad "logs waiting jobs"

# Next tick: the same 3 app runners are busy, nothing more fits.
: > "$CALLS"
"$MAC_CI_HOME/bin/mac-ci" tick > "$tmp/tick2.out" 2>&1
[[ "$(jq -c '[.pools[].start] , .used.cpu' "$s" | tr '\n' ' ')" == '[0,0,0] 12000 ' ]] && ok "running runners hold the budget" || bad "second tick: $(jq -c '.pools, .used' "$s")"
grep -q 'value=' "$CALLS" && bad "heartbeat at most once a minute" || ok "heartbeat at most once a minute"

# Pause the app: no heartbeat (0), its jobs are not counted.
"$MAC_CI_HOME/bin/mac-ci" pause acme/app >/dev/null
grep -q 'value=0' "$CALLS" && ok "pause stops the heartbeat" || bad "pause stops the heartbeat"
pkill -f "mac-ci run-runner" || true; sleep 1
"$MAC_CI_HOME/bin/mac-ci" tick > "$tmp/tick3.out" 2>&1
[[ "$(jq -c '[.pools[] | {(.key): [.paused, .start]}] | add' "$s")" == '{"acme-app-arm64":[true,0],"acme-site-x64":[false,2],"acme-site-arm64":[false,1]}' ]] \
  && ok "paused repo frees the budget for others (incl. spare)" || bad "after pause: $(jq -c '.pools' "$s")"
"$MAC_CI_HOME/bin/mac-ci" resume acme/app >/dev/null
[[ ! -e "$MAC_CI_HOME/paused/acme-app" ]] && ok "resume" || bad "resume"
"$MAC_CI_HOME/bin/mac-ci" status > "$tmp/status.out"
grep -q "Budget: " "$tmp/status.out" && ok "status prints the budget" || bad "status prints the budget"

# Jobs wait for budget while an idle spare runner holds 4 CPUs: it is removed.
: > "$CALLS"
"$MAC_CI_HOME/bin/mac-ci" tick > "$tmp/tick5.out" 2>&1
grep -q 'docker --context orbstack rm -f mac-ci-acme-site-arm64-' "$CALLS" && grep -q "removing idle runner" "$tmp/tick5.out" \
  && ok "idle spare runner gives way to waiting jobs" || bad "reclaim: $(cat "$tmp/tick5.out")"
grep -q 'rm -f mac-ci-acme-site-x64-' "$CALLS" && bad "busy-by-demand runners are kept" || ok "busy-by-demand runners are kept"

# Limits changed in the config: running runners still count at their old limits.
first=("$MAC_CI_HOME/runners/acme-site-x64."*)
[[ "$(cut -d' ' -f1-2 "${first[0]}")" == "4000 6144" && "$(cut -d' ' -f3 "${first[0]}")" == 42 ]] \
  && ok "runner file records limits and runner id" || bad "runner file: $(cat "${first[0]}")"

# Spare runners only after a job: none before the first one, removed after a quiet period.
pkill -f "mac-ci run-runner" || true; sleep 1
rm -f "$tmp/jobs-acme-app.json" "$tmp/jobs-acme-site.json" "$MAC_CI_HOME/activity/acme-site"
"$MAC_CI_HOME/bin/mac-ci" tick > "$tmp/tick6.out" 2>&1
[[ "$(jq -c '.pools[] | select(.key == "acme-site-arm64") | [.spare, .spareConfigured, .start]' "$s")" == '[0,1,0]' ]] \
  && ok "no spare runner before the first job" || bad "spare before first job: $(jq -c '.pools' "$s")"
"$MAC_CI_HOME/bin/mac-ci" status | grep -q "acme-site-arm64: .*spare off" && ok "status says the spare is off" || bad "status spare off"
echo '[{"labels":["ubuntu-latest"]}]' > "$tmp/jobs-acme-site.json"
"$MAC_CI_HOME/bin/mac-ci" tick > "$tmp/tick7.out" 2>&1
[[ "$(jq -c '.pools[] | select(.key == "acme-site-arm64") | [.spare, .start]' "$s")" == '[1,1]' ]] \
  && ok "any job of the repository starts the spare runner" || bad "spare after a job: $(jq -c '.pools' "$s")"
sleep 2
rm -f "$tmp/jobs-acme-site.json"
echo $(( $(date +%s) - 91 * 60 )) > "$MAC_CI_HOME/activity/acme-site"
: > "$CALLS"
"$MAC_CI_HOME/bin/mac-ci" tick > "$tmp/tick8.out" 2>&1
grep -q 'rm -f mac-ci-acme-site-arm64-' "$CALLS" && grep -q "no jobs for a while" "$tmp/tick8.out" \
  && [[ "$(jq -c '.pools[] | select(.key == "acme-site-arm64") | .start' "$s")" == 0 ]] \
  && ok "idle spare runner removed after 90 quiet minutes" || bad "spare after quiet period: $(cat "$tmp/tick8.out")"
echo $(( $(date +%s) - 20 * 60 )) > "$MAC_CI_HOME/activity/acme-site"
jq '.spareIdleMinutes = 15' "$MAC_CI_HOME/config.json" > "$tmp/c.json" && mv "$tmp/c.json" "$MAC_CI_HOME/config.json"
"$MAC_CI_HOME/bin/mac-ci" tick > "$tmp/tick9.out" 2>&1
[[ "$(jq -c '.pools[] | select(.key == "acme-site-arm64") | .spare' "$s")" == 0 ]] \
  && ok "spareIdleMinutes is configurable" || bad "spareIdleMinutes: $(jq -c '.pools' "$s")"

# Docker down: no runners, heartbeat 0.
pkill -f "mac-ci run-runner" || true
: > "$CALLS"; rm -f "$MAC_CI_HOME/heartbeat/acme-app"
printf '#!/bin/bash\necho "docker $*" >> "$CALLS"; exit 1\n' > "$tmp/bin/docker"
"$MAC_CI_HOME/bin/mac-ci" tick > "$tmp/tick4.out" 2>&1
grep -q 'value=0' "$CALLS" && [[ $(jq '.docker' "$s") == false ]] && ok "docker down: heartbeat 0" || bad "docker down"

"$MAC_CI_HOME/bin/mac-ci" uninstall >/dev/null
[[ ! -f "$HOME/Library/LaunchAgents/io.github.mac-ci.agent.plist" ]] && ok "uninstall" || bad "uninstall"
exit $fail
