#!/usr/bin/env bash
# hashd mirror: start a codebase-memory-mcp binary inside a macOS Seatbelt
# profile shaped like hashd's stage fence (server/internal/opsfence/seatbelt.go)
# and call the tools whose start or scratch folders the fence refused upstream
# v0.12.1: the start itself (private_directory_tree_open over the cache and
# runtime folders), detect_changes (cbm_mkdir_p_ex below the cache), and
# search_code (its scratch folder under $TMPDIR), with the session's project
# named by CBM_SESSION_PROJECT.
#
# usage: fence-smoke-darwin.sh BINARY [--expect-refusal]
#   --expect-refusal: the binary is expected NOT to start in the fence (the
#   unpatched control); the smoke fails if it does.
set -euo pipefail
binary=$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")
expect_refusal=0
[ "${2:-}" = --expect-refusal ] && expect_refusal=1

base=$(mktemp -d "${RUNNER_TEMP:-/tmp}/fence.XXXXXX")
base=$(cd "$base" && pwd -P)
trap 'rm -rf "$base"' EXIT
ops="$base/ops"
cache="$ops/cbm/proj"
home="$ops/agent-homes/1-agent"
worktree="$ops/workstreams/ws/worktree"
stage_tmp="$base/stage-tmp"
mkdir -p "$cache" "$home" "$worktree" "$stage_tmp"
chmod 700 "$ops" "$cache" "$home"
index_runtime=$(cd "$(mktemp -d /tmp/c.XXXXXX)" && pwd -P)
stage_runtime=$(cd "$(mktemp -d /tmp/c.XXXXXX)" && pwd -P)
trap 'rm -rf "$base" "$index_runtime" "$stage_runtime"' EXIT

git -C "$worktree" init -q
printf 'module demo\n\ngo 1.22\n' > "$worktree/go.mod"
printf 'package demo\n\nfunc Alpha(n int) int { return Beta(n) + 1 }\n\nfunc Beta(n int) int { return n * 2 }\n' > "$worktree/app.go"
git -C "$worktree" add -A
git -C "$worktree" -c user.name=smoke -c user.email=smoke@example.invalid commit -q -m code

project=story-0001
rpc() { # rpc ID TOOL JSON-ARGS
  printf '{"jsonrpc":"2.0","id":%s,"method":"tools/call","params":{"name":"%s","arguments":%s}}\n' "$1" "$2" "$3"
}
hello='{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"hashd-fence-smoke","version":"1"}}}
{"jsonrpc":"2.0","method":"notifications/initialized","params":{}}'

# The index a stage reads, built outside the fence as hashd's launcher does.
{ echo "$hello"; rpc 1 index_repository "{\"repo_path\":\"$worktree\",\"name\":\"$project\"}"; } |
  env HOME="$home" CBM_CACHE_DIR="$cache" CBM_RUNTIME_DIR="$index_runtime" "$binary" > "$base/index.out"
grep -q '"id":1' "$base/index.out" || { echo "index_repository gave no answer"; cat "$base/index.out"; exit 1; }

# The fence: seatbelt.go's profile for a confined stage, with the ops dir
# closed, the worktree granted for reading, home and the cache granted in full
# (their roots pinned), and writes open only below the stage's own folders.
closed="file-read-data file-read-xattr file-write* file-link file-clone process-exec"
read_rights="file-read-data file-read-xattr process-exec"
chain=""
d="$ops"
while :; do chain="$chain (literal \"$d\")"; [ "$d" = / ] && break; d=$(dirname "$d"); done
cat > "$base/profile.sb" <<SB
(version 1)
(allow default)
(deny job-creation lsopen appleevent-send)
(deny mach-lookup (global-name "com.apple.coreservices.launchservicesd") (global-name "com.apple.CoreServices.coreservicesd"))
(deny sysctl-read (sysctl-name "kern.procargs2") (sysctl-name "kern.procargs"))
(deny file-write* (subpath "/"))
(allow file-write* (subpath "/dev/fd") (regex #"^/dev/ttys[0-9]+\$") (literal "/dev/null") (literal "/dev/zero") (literal "/dev/tty") (literal "/dev/dtracehelper") (subpath "$stage_tmp") (subpath "$home") (subpath "$stage_runtime") (subpath "$cache"))
(deny $closed (subpath "$ops"))
(deny file-write*$chain)
(allow $read_rights (subpath "$worktree"))
(allow $closed (subpath "$home"))
(allow $closed (subpath "$cache"))
(deny file-write-unlink file-write-create (literal "$home") (literal "$cache"))
SB

calls="$(rpc 1 search_graph "{\"project\":\"$project\",\"name_pattern\":\"Alpha\"}")
$(rpc 2 get_code_snippet "{\"project\":\"$project\",\"qualified_name\":\"Alpha\"}")
$(rpc 3 detect_changes "{\"project\":\"$project\"}")
$(rpc 4 search_code "{\"project\":\"$project\",\"pattern\":\"Beta\"}")"
set +e
{ echo "$hello"; echo "$calls"; } |
  (cd "$worktree" && env HOME="$home" TMPDIR="$stage_tmp" CBM_CACHE_DIR="$cache" CBM_RUNTIME_DIR="$stage_runtime" \
    CBM_SESSION_PROJECT="$project" sandbox-exec -f "$base/profile.sb" "$binary") > "$base/stage.out" 2> "$base/stage.err"
rc=$?
set -e
echo "fenced run exit $rc"
sed -n '1,20p' "$base/stage.err"

# The fence must still hold: the stage cannot list the ops dir.
if sandbox-exec -f "$base/profile.sb" ls "$ops" > /dev/null 2>&1; then
  echo "FAIL: the smoke's fence lets a stage list the ops dir"
  exit 1
fi

if [ "$expect_refusal" = 1 ]; then
  if [ "$rc" != 0 ] && grep -q "could not load saved runtime settings" "$base/stage.err"; then
    echo "OK: the unpatched control is refused in the fence, as expected"
    exit 0
  fi
  echo "FAIL: the unpatched control was not refused in the fence; the smoke would not catch the bug"
  exit 1
fi
[ "$rc" = 0 ] || { echo "FAIL: the code tools did not run inside the fence"; exit 1; }
python3 - "$base/stage.out" <<'PY'
import json, sys
answers = {}
for line in open(sys.argv[1]):
    try:
        m = json.loads(line)
    except ValueError:
        continue
    if isinstance(m.get("id"), int) and m["id"] > 0:
        answers[m["id"]] = m
names = {1: "search_graph", 2: "get_code_snippet", 3: "detect_changes", 4: "search_code"}
bad = 0
for i, name in names.items():
    m = answers.get(i)
    res = (m or {}).get("result") or {}
    text = " ".join(c.get("text", "") for c in res.get("content") or [])
    if not m or "error" in m or res.get("isError"):
        print("FAIL %s: %s" % (name, (m or {}).get("error") or text[:400] or "no answer"))
        bad = 1
        continue
    want = {1: "Alpha", 2: "Beta(n) + 1", 4: "Beta"}.get(i)
    if want and want not in text:
        print("FAIL %s: answer lacks %r: %s" % (name, want, text[:400]))
        bad = 1
        continue
    print("OK %s" % name)
sys.exit(bad)
PY
echo "OK: the code tools answer inside the fence"
