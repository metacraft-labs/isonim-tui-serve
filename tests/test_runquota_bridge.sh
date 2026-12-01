#!/usr/bin/env bash
#
# test_runquota_bridge.sh — the recipes that still call the compiler, the test
# binaries and Playwright directly take a RunQuota lease through `{{rq}}`, and
# two sessions running them at once stay inside one shared budget.
#
# WHY IT EXISTS. `just build` and `just test` run through the Reprobuild graph,
# which leases every action itself. The other heavy recipes (the memory-manager
# matrix `_matrix` that CI's charter lane runs, `lint-nim`, `test-unit`,
# `test-integration`, and the Playwright recipes `e2e-binaries`, `e2e-deps`,
# `test-e2e`) put `{{rq}}` (`runquota.just`) in front of each heavy command.
# Without it every checkout, agent session or CI job on a host assumes it owns
# every core. A recipe that loses its prefix still passes, so this is the only
# thing that notices.
#
# WHAT IS REAL.
#   * the real `just` runs the REAL `Justfile` and `runquota.just` of this
#     repository, copied into two staged checkouts;
#   * a REAL `runquotad` on a private socket in a scratch directory, with a
#     one-slot budget, and the REAL `runquota run` bridge, found by the real
#     probe in `runquota.just`;
#   * peak concurrency is MEASURED by sampling /proc every 30 ms for the whole
#     contended run (counting live stub processes), not read from a log.
#
# WHAT IS MOCKED, AND WHY. `nim`, `npm` and `npx` are STUB executables placed
# first on PATH. The real recipes compile and run ten suites per matrix point
# and drive a browser; running them twice over to measure scheduling would
# measure the compiler. The property under test is which commands the
# Justfile hands to the bridge and that the bridge bounds them, so each stub
# stands in for "a process that holds one slot for a moment", and logs its argv
# and the RUNQUOTA_RUN_WIDTH it was started with. A stub never forks (a forked
# child would be a second process in the sampler), which is why it waits with
# a timed `read` on a FIFO instead of `sleep`.
#
# THE FALSIFYING MUTATION is built in: `--mutate-drop-bridge` strips `{{rq}} `
# from the staged Justfile. The run must then FAIL (no command gets a width,
# and the two contended sessions run at once, over the budget);
# `--mutate-drop-bridge` exits 0 only when it did fail.
#
# Run: bash tests/test_runquota_bridge.sh [--require] [--mutate-drop-bridge]
#
# Exit codes:
#   0  every check passed (with --mutate-drop-bridge: the mutated run failed,
#      as it must)
#   1  a check failed (with --mutate-drop-bridge: the mutated run PASSED,
#      which means the test cannot tell a bridged Justfile from an unbridged one)
#   3  not run: no `just`, no `runquota` with the `run` verb, no `runquotad`
#      beside it, or no /proc (with --require this is exit 1); the reason is
#      printed

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
require=0
mutate=0
for arg in "$@"; do
  case "${arg}" in
  --require) require=1 ;;
  --mutate-drop-bridge) mutate=1 ;;
  *)
    echo "unknown argument: ${arg}" >&2
    exit 2
    ;;
  esac
done

not_run() {
  echo "NOT RUN: $*" >&2
  if [ "${require}" -eq 1 ]; then exit 1; fi
  exit 3
}

budget_slots=1
stub_seconds=0.3
# A hung daemon or a lost grant must fail the test, not hang it.
deadline_seconds=240

[ -d /proc/self ] || not_run "no /proc: the sampler reads /proc/<pid>/cmdline (Linux only)"
command -v just >/dev/null 2>&1 || not_run "no just on PATH"
rq_cli="$(command -v runquota 2>/dev/null || true)"
[ -n "${RUNQUOTA_BIN_DIR:-}" ] && rq_cli="${RUNQUOTA_BIN_DIR}/runquota"
[ -n "${rq_cli}" ] && [ -x "${rq_cli}" ] || not_run "no runquota on PATH (or in RUNQUOTA_BIN_DIR)"
rq_dir="$(dirname "${rq_cli}")"
rqd="${rq_dir}/runquotad"
[ -x "${rqd}" ] || not_run "no runquotad beside ${rq_cli}"
# A runquota that predates `run` prints its usage and exits 0 for it.
if ! "${rq_cli}" run --adapter list 2>/dev/null | grep -q '^adapters'; then
  not_run "${rq_cli} has no \`run\` verb"
fi

checks=0
failures=0
ok() {
  checks=$((checks + 1))
  printf '  [OK]     %s\n' "$*"
}
bad() {
  checks=$((checks + 1))
  failures=$((failures + 1))
  printf '  [FAILED] %s\n' "$*"
}

# A short parent: a Unix socket path is limited to about 100 bytes.
work="$(mktemp -d /tmp/tuirq.XXXXXX)"
daemon_pid=""
sampler_pid=""
# shellcheck disable=SC2329 # invoked by the EXIT trap
cleanup() {
  if [ -n "${sampler_pid}" ]; then kill "${sampler_pid}" 2>/dev/null || true; fi
  # Only the daemon this script started: by its recorded PID, and only while
  # that PID is alive and its command line still names this run's directory.
  if [ -n "${daemon_pid}" ] && kill -0 "${daemon_pid}" 2>/dev/null &&
    ps -ww -o command= -p "${daemon_pid}" 2>/dev/null | grep -qF -- "${work}"; then
    kill "${daemon_pid}" 2>/dev/null || true
    wait "${daemon_pid}" 2>/dev/null || true
  fi
  rm -rf "${work:?}"
}
trap cleanup EXIT

# --- the stub toolchain ------------------------------------------------------
stubs="${work}/stubs"
mkdir -p "${stubs}"
mkfifo "${stubs}/hold"
log="${work}/stub.log"
: >"${log}"
cat >"${stubs}/nim" <<'STUB'
#!/usr/bin/env bash
# Stub tool: holds one slot for TUIRQ_STUB_SECONDS and logs how it was started.
# No fork, so exactly one process per invocation is visible to the sampler.
case "${1:-}" in --version) echo "stub"; exit 0 ;; esac
here="$(cd "${BASH_SOURCE[0]%/*}" && pwd)"
printf 'start %s %s %s width=%s argv=%s\n' "${EPOCHREALTIME}" "${TUIRQ_SESSION:-}" \
	"${BASH_SOURCE[0]##*/}" "${RUNQUOTA_RUN_WIDTH:--}" "$*" >>"${TUIRQ_LOG}"
read -r -t "${TUIRQ_STUB_SECONDS}" -u 9 9<>"${here}/hold"
printf 'end %s %s\n' "${EPOCHREALTIME}" "${TUIRQ_SESSION:-}" >>"${TUIRQ_LOG}"
exit 0
STUB
cp "${stubs}/nim" "${stubs}/npm"
cp "${stubs}/nim" "${stubs}/npx"
chmod +x "${stubs}/nim" "${stubs}/npm" "${stubs}/npx"

# --- staged checkouts of this repository's Justfile -------------------------
stage() {
  local dir="$1"
  mkdir -p "${dir}/tests/e2e"
  cp "${repo_root}/Justfile" "${repo_root}/runquota.just" "${dir}/"
  if [ "${mutate}" -eq 1 ]; then
    # The falsifying mutation: no bridge in any recipe.
    sed -i 's/{{rq}} //' "${dir}/Justfile"
  fi
}
stage "${work}/co-a"
stage "${work}/co-b"

# --- a private daemon with a small budget ------------------------------------
sock="${work}/d.sock"
export RUNQUOTA_SOCKET="${sock}"
export RUNQUOTA_ENDPOINT_SCOPE=private
unset RUNQUOTA_USER_ENDPOINT_DIR RUNQUOTA_ENDPOINT_GROUP RUNQUOTA_ENDPOINT_OWNER_UID \
  RUNQUOTA_EXIT_WITH_PARENT RUNQUOTA_EXIT_WITH_PARENT_PID LISTEN_PID LISTEN_FDS \
  LISTEN_FDNAMES RUNQUOTA_PARENT_LEASE RQ
"${rqd}" --socket "${sock}" --host-config "${work}/host.toml" \
  --host-identity-file "${work}/host-id" --estimate-db "${work}/est.sqlite" \
  --no-write-stats --ambient-sample-interval-millis 0 \
  --memory-pressure-source unavailable --cpu-milli $((budget_slots * 1000)) \
  >"${work}/daemon.log" 2>&1 &
daemon_pid=$!
up=0
for _ in $(seq 1 100); do
  if "${rq_cli}" status >/dev/null 2>&1; then
    up=1
    break
  fi
  sleep 0.1
done
if [ "${up}" -ne 1 ]; then
  echo "the private daemon did not answer on ${sock}:" >&2
  cat "${work}/daemon.log" >&2
  exit 1
fi

echo "=== the bridged recipes on a ${budget_slots}-slot budget ==="
echo "    runquota: ${rq_cli}  ($("${rq_cli}" --version 2>&1 | head -1))"
[ "${mutate}" -eq 1 ] && echo "    MUTATION: {{rq}} removed from the staged Justfile"
echo

# run_recipe SESSION RECIPE ARGS... -> exit status of `just RECIPE ARGS...`
run_recipe() {
  local session="$1"
  shift
  (
    cd "${work}/co-${session}" || exit 99
    export TUIRQ_LOG="${log}" TUIRQ_STUB_SECONDS="${stub_seconds}"
    export TUIRQ_SESSION="tui-${session}"
    # Deterministic branch of `e2e-deps`: npm install, then the browser.
    unset PLAYWRIGHT_NIX_VERSION
    export PATH="${stubs}:${rq_dir}:${PATH}"
    timeout "${deadline_seconds}" just "$@" >>"${work}/out-${session}.txt" 2>&1
  )
}

# --- 1. every bridged recipe, one at a time: each heavy command has a lease ---
# recipe|its arguments|how many stub commands it must start
cases=(
  "_matrix|orc release on|10"
  "lint-nim||11"
  "test-unit||4"
  "test-integration||3"
  "e2e-binaries||2"
  "e2e-deps||2"
  "test-e2e||3"
)
for c in "${cases[@]}"; do
  IFS='|' read -r recipe args want <<<"${c}"
  before="$(grep -c '^start ' "${log}" || true)"
  # shellcheck disable=SC2086 # the arguments are words
  run_recipe a "${recipe}" ${args}
  rc=$?
  runs="$(grep '^start ' "${log}" | tail -n +"$((before + 1))")"
  n="$(printf '%s' "${runs}" | grep -c '^start ' || true)"
  unleased="$(printf '%s' "${runs}" | grep -vc ' width=[1-9]' || true)"
  if [ "${rc}" -ne 0 ]; then
    bad "just ${recipe} ${args}: exited ${rc}; last lines:"
    tail -n 6 "${work}/out-a.txt" | sed 's/^/             /'
  elif [ "${n}" -ne "${want}" ]; then
    bad "just ${recipe} ${args}: started ${n} heavy commands, expected ${want}"
  elif [ "${unleased}" -ne 0 ]; then
    bad "just ${recipe} ${args}: ${unleased} of ${n} heavy commands ran with no lease (no RUNQUOTA_RUN_WIDTH): the recipe is not routed through {{rq}}"
  else
    ok "just ${recipe} ${args}: all ${n} heavy commands ran under a lease"
  fi
done

if grep '^start .* nim width=' "${log}" | grep -q -- '--parallelBuild:[0-9]'; then
  ok "the nim adapter passed the grant to the compiler (--parallelBuild)"
else
  bad "no --parallelBuild:N reached the compiler"
fi
if grep '^start .* npx width=[^ ]* argv=playwright test' "${log}" | grep -q -- '--workers=1'; then
  ok "the Playwright run kept the suite's single worker (--workers=1)"
else
  bad "the Playwright run did not keep --workers=1; it was started as:"
  grep '^start .* npx width=' "${log}" | sed 's/^/             /'
fi

# --- 2. two sessions at once share the budget --------------------------------
peak_file="${work}/peak"
stop_file="${work}/stop"
echo 0 >"${peak_file}"
# The stub is recognised by its path in /proc/<pid>/cmdline; the bracket keeps
# the sampler's own grep from matching itself.
stub_pat="${stubs%?}[${stubs: -1}]/nim"
(
  peak=0
  while [ ! -e "${stop_file}" ]; do
    n="$(grep -l -a -E -- "${stub_pat}" /proc/[0-9]*/cmdline 2>/dev/null | wc -l)"
    if [ "${n}" -gt "${peak}" ]; then
      peak="${n}"
      echo "${peak}" >"${peak_file}"
    fi
    sleep 0.03
  done
) &
sampler_pid=$!
run_recipe a _matrix orc debug on &
pa=$!
run_recipe b _matrix orc debug on &
pb=$!
wait "${pa}"
rca=$?
wait "${pb}"
rcb=$?
: >"${stop_file}"
wait "${sampler_pid}" 2>/dev/null || true
sampler_pid=""
peak="$(cat "${peak_file}")"
if [ "${rca}" -eq 0 ] && [ "${rcb}" -eq 0 ]; then
  ok "two concurrent \`just _matrix orc debug on\` sessions both exited 0"
else
  bad "concurrent sessions exited ${rca} and ${rcb}"
fi
if [ "${peak}" -ge 1 ] && [ "${peak}" -le "${budget_slots}" ]; then
  ok "sampled peak ${peak} <= budget ${budget_slots} across both sessions"
else
  bad "sampled peak ${peak} is outside 1..${budget_slots} (the budget)"
fi

echo
if [ "${failures}" -eq 0 ]; then
  echo "RESULT: OK (${checks} checks)"
  result=0
else
  echo "RESULT: FAILED (${failures} of ${checks} checks)"
  result=1
fi
if [ "${mutate}" -eq 1 ]; then
  if [ "${result}" -ne 0 ]; then
    echo "MUTATION KILLED: the unbridged Justfile failed the test, as it must"
    exit 0
  fi
  echo "MUTATION SURVIVED: the unbridged Justfile passed; this test cannot see the bridge"
  exit 1
fi
exit "${result}"
