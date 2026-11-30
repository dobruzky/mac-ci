#!/bin/bash
# Unit tests for the budget planner (mac-ci plan). Needs bash and jq.
set -euo pipefail
cd "$(dirname "$0")/.."
fail=0

check() { # name input jq-filter-on-output expected
  local got
  got=$(printf '%s' "$2" | bin/mac-ci plan | jq -c "$3")
  if [[ "$got" == "$4" ]]; then echo "ok   $1"; else echo "FAIL $1: got $got, want $4"; fail=1; fi
}

pool() { # key priority order cpu mem max spare demand active [paused] [ready]
  printf '{"key":"%s","priority":%s,"order":%s,"cpu":%s,"mem":%s,"max":%s,"spare":%s,"demand":%s,"active":%s,"paused":%s,"ready":%s}' \
    "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9" "${10:-false}" "${11:-true}"
}

check "starts one runner per job up to max" \
  "{\"budget\":{\"cpu\":100000,\"mem\":100000},\"pools\":[$(pool a 1 0 4000 8192 3 0 5 0)]}" \
  '[.pools[].start, .pools[].blocked]' '[3,0]'

check "counts running runners against demand" \
  "{\"budget\":{\"cpu\":100000,\"mem\":100000},\"pools\":[$(pool a 1 0 4000 8192 3 0 2 1)]}" \
  '[.pools[].start]' '[1]'

check "budget caps runners, rest wait" \
  "{\"budget\":{\"cpu\":8000,\"mem\":100000},\"pools\":[$(pool a 1 0 4000 8192 3 0 3 0)]}" \
  '[.pools[].start, .pools[].blocked]' '[2,1]'

check "memory is a budget too" \
  "{\"budget\":{\"cpu\":100000,\"mem\":16384},\"pools\":[$(pool a 1 0 4000 8192 3 0 3 0)]}" \
  '[.pools[].start]' '[2]'

check "higher priority is served first" \
  "{\"budget\":{\"cpu\":12000,\"mem\":100000},\"pools\":[$(pool low 5 0 4000 1024 3 0 3 0),$(pool high 1 1 4000 1024 3 0 3 0)]}" \
  '[.pools[] | {(.key): .start}] | add' '{"low":0,"high":3}'

check "equal priority takes turns" \
  "{\"budget\":{\"cpu\":12000,\"mem\":100000},\"pools\":[$(pool a 1 0 4000 1024 3 0 3 0),$(pool b 1 1 4000 1024 3 0 3 0)]}" \
  '[.pools[].start]' '[2,1]'

check "running runners of other pools use budget" \
  "{\"budget\":{\"cpu\":8000,\"mem\":100000},\"pools\":[$(pool a 1 0 4000 1024 3 0 0 2),$(pool b 1 1 4000 1024 3 0 2 0)]}" \
  '[.pools[].start, .pools[1].blocked]' '[0,0,2]'

check "spare runner only after real demand" \
  "{\"budget\":{\"cpu\":8000,\"mem\":100000},\"pools\":[$(pool a 1 0 4000 1024 2 1 0 0),$(pool b 9 1 4000 1024 3 0 2 0)]}" \
  '[.pools[].start]' '[0,2]'

check "spare runner when budget allows" \
  "{\"budget\":{\"cpu\":100000,\"mem\":100000},\"pools\":[$(pool a 1 0 4000 1024 2 1 0 0)]}" \
  '[.pools[].start]' '[1]'

check "paused pool starts nothing and reports nothing waiting" \
  "{\"budget\":{\"cpu\":100000,\"mem\":100000},\"pools\":[$(pool a 1 0 4000 1024 2 1 3 0 true)]}" \
  '[.pools[].start, .pools[].blocked]' '[0,0]'

check "pool without image starts nothing" \
  "{\"budget\":{\"cpu\":100000,\"mem\":100000},\"pools\":[$(pool a 1 0 4000 1024 2 0 2 0 false false)]}" \
  '[.pools[].start]' '[0]'

check "reports used budget" \
  "{\"budget\":{\"cpu\":100000,\"mem\":100000},\"pools\":[$(pool a 1 0 4000 1024 3 0 2 1)]}" \
  '.used' '{"cpu":8000,"mem":2048}'

check "budget held by running runners comes from their real limits" \
  "{\"budget\":{\"cpu\":8000,\"mem\":100000},\"used\":{\"cpu\":8000,\"mem\":8192},\"pools\":[$(pool a 1 0 4000 1024 3 0 2 1)]}" \
  '[.pools[].start, .pools[].blocked]' '[0,1]'

exit $fail
