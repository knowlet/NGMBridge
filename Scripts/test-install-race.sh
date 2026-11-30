#!/bin/bash
set -euo pipefail

# Reproduce the installer race without Swift, signing, Launch Services, or the real HOME.
# Plain mv nests a directory into an existing destination and still exits 0.
# The installer must not treat that as success.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP="$(mktemp -d)"
pid_a=""
pid_b=""
owner_pid=""
cleanup_test() {
    status=$?
    if [[ -n "$owner_pid" ]]; then
        kill "$owner_pid" 2>/dev/null || true
        wait "$owner_pid" 2>/dev/null || true
    fi
    if [[ -n "$pid_a" ]]; then
        kill "$pid_a" 2>/dev/null || true
        if command -v pkill >/dev/null 2>&1; then
            pkill -TERM -P "$pid_a" 2>/dev/null || true
        fi
        wait "$pid_a" 2>/dev/null || true
    fi
    if [[ -n "$pid_b" ]]; then
        kill "$pid_b" 2>/dev/null || true
        if command -v pkill >/dev/null 2>&1; then
            pkill -TERM -P "$pid_b" 2>/dev/null || true
        fi
        wait "$pid_b" 2>/dev/null || true
    fi
    rm -rf "$TEMP"
    return "$status"
}
trap cleanup_test EXIT

wait_pid() {
    local p="$1"
    local ticks=0
    while kill -0 "$p" 2>/dev/null; do
        if [[ "$ticks" -ge 200 ]]; then
            kill "$p" 2>/dev/null || true
            wait "$p" 2>/dev/null || true
            return 1
        fi
        sleep 0.05
        ticks=$((ticks + 1))
    done
    wait "$p" || return $?
}

FIXTURE_ROOT="$TEMP/project with spaces"
mkdir -p "$FIXTURE_ROOT/Scripts" "$FIXTURE_ROOT/Resources" "$FIXTURE_ROOT/bin" \
    "$FIXTURE_ROOT/.build/bin" "$TEMP/home with spaces/Applications"
cp "$ROOT/Scripts/build-app.sh" "$ROOT/Scripts/install-user.sh" "$FIXTURE_ROOT/Scripts/"
printf 'fixture plist\n' > "$FIXTURE_ROOT/Resources/Info.plist"
printf 'fixture binary, never executed\n' > "$FIXTURE_ROOT/.build/bin/NGMBridge"

cat > "$FIXTURE_ROOT/bin/swift" <<'STUB'
#!/bin/bash
set -euo pipefail
if [[ "$*" == "build -c release --show-bin-path" ]]; then
    printf '%s\n' "$FIXTURE_ROOT/.build/bin"
elif [[ "$*" == "build -c release --product NGMBridge" ]]; then
    printf 'Building for production...\n'
    printf 'fixture diagnostic\n' >&2
    exit "${FIXTURE_BUILD_STATUS:-0}"
else
    printf 'Unexpected swift arguments\n' >&2
    exit 99
fi
STUB
cat > "$FIXTURE_ROOT/bin/codesign" <<'STUB'
#!/bin/bash
printf 'fixture signing diagnostic\n' >&2
STUB
cat > "$FIXTURE_ROOT/bin/open" <<'STUB'
#!/bin/bash
printf '%s\n' "$@" > "$FIXTURE_OPEN_LOG"
STUB
chmod +x "$FIXTURE_ROOT/bin/"*
export FIXTURE_ROOT
export PATH="$FIXTURE_ROOT/bin:/usr/bin:/bin"
export HOME="$TEMP/home with spaces"
export FIXTURE_OPEN_LOG="$TEMP/open.log"
DEST="$HOME/Applications/NGMBridge.app"
export DEST

demo="$TEMP/mv-nest"
mkdir -p "$demo/NGMBridge.app" "$demo/existing.app"
printf 'bundle\n' > "$demo/NGMBridge.app/marker"
/bin/mv "$demo/NGMBridge.app" "$demo/existing.app"
[[ -f "$demo/existing.app/NGMBridge.app/marker" ]]
printf 'PASS: mv nests a bundle into an existing destination and exits 0\n'

dead=2147483646
while kill -0 "$dead" 2>/dev/null; do
    dead=$((dead - 1))
    if [[ "$dead" -lt 2 ]]; then
        printf 'could not find an unused pid\n' >&2
        exit 1
    fi
done
ln -s "$dead" "$HOME/Applications/.NGMBridge-install.lock"
stale_status=0
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/stale.stdout" 2> "$TEMP/stale.stderr" || stale_status=$?
[[ "$stale_status" -ne 0 ]]
[[ ! -s "$TEMP/stale.stdout" ]]
[[ ! -e "$DEST" ]]
[[ -L "$HOME/Applications/.NGMBridge-install.lock" ]]
[[ "$(readlink "$HOME/Applications/.NGMBridge-install.lock")" == "$dead" ]]
grep -Fq "A previous installer left $HOME/Applications/.NGMBridge-install.lock" "$TEMP/stale.stderr"
grep -Fq "Stop every NGMBridge installer, remove that path, and run this installer again." "$TEMP/stale.stderr"
rm -f "$HOME/Applications/.NGMBridge-install.lock"
printf 'PASS: a stale legacy lock is left in place\n'

rm -rf "$DEST" "$HOME/Applications/.NGMBridge-install.lock"
mkdir -p "$HOME/Applications/.NGMBridge-install.lock"
printf '%s\n' "$$" > "$HOME/Applications/.NGMBridge-install.lock/pid"
printf '%s\n' "stale-start-token" > "$HOME/Applications/.NGMBridge-install.lock/started"
reuse_status=0
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/reuse.stdout" 2> "$TEMP/reuse.stderr" || reuse_status=$?
[[ "$reuse_status" -ne 0 ]]
[[ ! -s "$TEMP/reuse.stdout" ]]
[[ ! -e "$DEST" ]]
[[ "$(cat "$HOME/Applications/.NGMBridge-install.lock/pid")" == "$$" ]]
[[ "$(cat "$HOME/Applications/.NGMBridge-install.lock/started")" == "stale-start-token" ]]
grep -Fq "Stop every NGMBridge installer, remove that path, and run this installer again." "$TEMP/reuse.stderr"
rm -rf "$HOME/Applications/.NGMBridge-install.lock"
printf 'PASS: a stale directory lock is left in place\n'

rm -rf "$DEST"
rm -f "$FIXTURE_OPEN_LOG"
mkdir -p "$DEST"
printf 'preserve existing install\n' > "$DEST/preserve-marker"
cat > "$FIXTURE_ROOT/bin/mv" <<'STUB'
#!/bin/bash
set -euo pipefail
source_path=""
target_path=""
for arg in "$@"; do
    case "$arg" in
        -*)
            continue
            ;;
        *)
            if [[ -z "$source_path" ]]; then
                source_path="$arg"
            else
                target_path="$arg"
            fi
            ;;
    esac
done
# The previous app has been moved aside. Create the destination in the
# final rename, which is the window where plain mv nests and returns 0.
if [[ "$target_path" == "$DEST" && "$source_path" == *'.NGMBridge-install.'* && "$source_path" != *'/previous.app' ]]; then
    if [[ ! -e "$DEST" && ! -L "$DEST" ]]; then
        mkdir -p "$DEST"
        printf 'intruder\n' > "$DEST/intruder-marker"
    fi
fi
exec /bin/mv "$@"
STUB
chmod +x "$FIXTURE_ROOT/bin/mv"
status=0
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/race.stdout" 2> "$TEMP/race.stderr" || status=$?
[[ "$status" -ne 0 ]]
[[ ! -s "$TEMP/race.stdout" ]]
[[ "$(cat "$DEST/preserve-marker")" == "preserve existing install" ]]
[[ ! -e "$DEST/intruder-marker" ]]
[[ -z "$(find "$DEST" -mindepth 1 \( -name 'NGMBridge.app' -o -name '.NGMBridge-install.incoming.*' \) -print)" ]]
[[ ! -e "$FIXTURE_OPEN_LOG" ]]
displaced_line="$(grep -F 'Unexpected destination retained at: ' "$TEMP/race.stderr")"
[[ "$(printf '%s\n' "$displaced_line" | wc -l | tr -d '[:space:]')" == "1" ]]
displaced="${displaced_line#Unexpected destination retained at: }"
[[ -n "$displaced" && -f "$displaced/intruder-marker" ]]
[[ "$(cat "$displaced/intruder-marker")" == "intruder" ]]
[[ -z "$(find "$displaced" -mindepth 1 -name '.NGMBridge-install.incoming.*' -print)" ]]
[[ -z "$(find "$HOME/Applications" -name '.NGMBridge-install.*' -print)" ]]
printf 'PASS: destination created during the final rename restores the backup and fails\n'

# mv -n exits 1 and leaves the source when dest already contains NGMBridge.app.
# The installer must not move that existing app into staging.
rm -rf "$DEST"
rm -f "$FIXTURE_OPEN_LOG"
mkdir -p "$DEST"
printf 'preserve existing install\n' > "$DEST/preserve-marker"
cat > "$FIXTURE_ROOT/bin/mv" <<'STUB'
#!/bin/bash
set -euo pipefail
source_path=""
target_path=""
for arg in "$@"; do
    case "$arg" in
        -*)
            continue
            ;;
        *)
            if [[ -z "$source_path" ]]; then
                source_path="$arg"
            else
                target_path="$arg"
            fi
            ;;
    esac
done
if [[ "$target_path" == "$DEST" && "$source_path" == *'/NGMBridge.app' && "$source_path" != *'/previous.app' ]]; then
    mkdir -p "$DEST/NGMBridge.app"
    printf 'competitor\n' > "$DEST/NGMBridge.app/marker"
    exit 1
fi
exec /bin/mv "$@"
STUB
chmod +x "$FIXTURE_ROOT/bin/mv"
compete_status=0
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/compete.stdout" 2> "$TEMP/compete.stderr" || compete_status=$?
[[ "$compete_status" -ne 0 ]]
[[ ! -s "$TEMP/compete.stdout" ]]
[[ "$(cat "$DEST/preserve-marker")" == "preserve existing install" ]]
competitor="$(find "$HOME/Applications" -name marker -print)"
[[ -n "$competitor" ]]
[[ "$(cat "$competitor")" == "competitor" ]]
[[ ! -e "$FIXTURE_OPEN_LOG" ]]
printf 'PASS: refusing mv -n does not take an existing NGMBridge.app out of the destination\n'

rm -f "$FIXTURE_ROOT/bin/mv"
rm -rf "$DEST"
find "$HOME/Applications" -maxdepth 1 -name '.NGMBridge-displaced.*' -exec rm -rf {} +
mkdir -p "$HOME/Applications/.NGMBridge-install.orphan/previous.app"
printf 'keep-backup\n' > "$HOME/Applications/.NGMBridge-install.orphan/previous.app/preserve-marker"
: > "$HOME/Applications/.NGMBridge-install.orphan/.ngmbridge-installer"
export FIXTURE_RESTORE_HIT="$TEMP/restore-hit"
rm -f "$FIXTURE_RESTORE_HIT"
cat > "$FIXTURE_ROOT/bin/mv" <<'STUB'
#!/bin/bash
set -euo pipefail
source_path=""
target_path=""
for arg in "$@"; do
    case "$arg" in
        -*)
            continue
            ;;
        *)
            if [[ -z "$source_path" ]]; then
                source_path="$arg"
            else
                target_path="$arg"
            fi
            ;;
    esac
done
if [[ "$source_path" == *'/previous.app' && "$target_path" == "$DEST" ]]; then
    mkdir -p "$DEST"
    printf 'user file\n' > "$DEST/user-marker"
    printf 'hit\n' > "$FIXTURE_RESTORE_HIT"
fi
exec /bin/mv "$@"
STUB
chmod +x "$FIXTURE_ROOT/bin/mv"
keep_status=0
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/keep.stdout" 2> "$TEMP/keep.stderr" || keep_status=$?
[[ "$keep_status" -ne 0 ]]
[[ ! -s "$TEMP/keep.stdout" ]]
[[ -s "$FIXTURE_RESTORE_HIT" ]]
[[ "$(cat "$DEST/user-marker")" == "user file" ]]
[[ -f "$HOME/Applications/.NGMBridge-install.orphan/previous.app/preserve-marker" ]]
[[ "$(cat "$HOME/Applications/.NGMBridge-install.orphan/previous.app/preserve-marker")" == "keep-backup" ]]
grep -Fq "Could not restore the previous installation at $HOME/Applications/.NGMBridge-install.orphan/previous.app." "$TEMP/keep.stderr"
grep -Fq "The destination is occupied: $DEST" "$TEMP/keep.stderr"
printf 'PASS: a destination that appears before restore does not swallow the backup\n'

rm -f "$FIXTURE_ROOT/bin/mv"
rm -rf "$DEST" "$HOME/Applications/.NGMBridge-install.orphan"
find "$HOME/Applications" -maxdepth 1 -name '.NGMBridge-displaced.*' -exec rm -rf {} +
mkdir -p "$HOME/Applications/.NGMBridge-install.orphan/previous.app"
printf 'orphan backup\n' > "$HOME/Applications/.NGMBridge-install.orphan/previous.app/preserve-marker"
: > "$HOME/Applications/.NGMBridge-install.orphan/.ngmbridge-installer"
rm -f "$FIXTURE_OPEN_LOG"
export FIXTURE_BUILD_STATUS=42
orphan_status=0
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/orphan.stdout" 2> "$TEMP/orphan.stderr" || orphan_status=$?
unset FIXTURE_BUILD_STATUS
[[ "$orphan_status" -eq 42 ]]
[[ "$(cat "$DEST/preserve-marker")" == "orphan backup" ]]
[[ ! -e "$HOME/Applications/.NGMBridge-install.orphan" ]]
[[ ! -e "$FIXTURE_OPEN_LOG" ]]
[[ -z "$(find "$HOME/Applications" -name '.NGMBridge-install.*' -print)" ]]
printf 'PASS: a failed install restores a previous app left in a temporary directory\n'

cat > "$FIXTURE_ROOT/bin/mv" <<'STUB'
#!/bin/bash
set -euo pipefail
if [[ "$1" == "$DEST" && "$2" == *'/previous.app' ]]; then
    /bin/mv "$@"
    kill -TERM "$PPID"
    exit 0
fi
exec /bin/mv "$@"
STUB
chmod +x "$FIXTURE_ROOT/bin/mv"
rm -f "$FIXTURE_OPEN_LOG"
signal_status=0
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/signal-mv.stdout" 2> "$TEMP/signal-mv.stderr" || signal_status=$?
[[ "$signal_status" -ne 0 ]]
[[ "$(cat "$DEST/preserve-marker")" == "orphan backup" ]]
[[ ! -s "$TEMP/signal-mv.stdout" ]]
[[ ! -e "$FIXTURE_OPEN_LOG" ]]
[[ -z "$(find "$HOME/Applications" -name '.NGMBridge-install.*' -print)" ]]
printf 'PASS: SIGTERM after the previous app is moved aside restores it\n'

rm -f "$FIXTURE_ROOT/bin/mv"
export CP_ENTERED="$TEMP/cp.entered"
export CP_RELEASE="$TEMP/cp.release"
rm -f "$CP_ENTERED" "$CP_RELEASE" "$FIXTURE_OPEN_LOG"
cat > "$FIXTURE_ROOT/bin/cp" <<'STUB'
#!/bin/bash
set -euo pipefail
if [[ "${1:-}" == "-R" && "${2:-}" == "$FIXTURE_ROOT/.build/NGMBridge.app" ]]; then
    printf '%s\n' "$$" >> "$CP_ENTERED"
    while [[ ! -f "$CP_RELEASE" ]]; do
        sleep 0.05
    done
fi
exec /bin/cp "$@"
STUB
chmod +x "$FIXTURE_ROOT/bin/cp"
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/signal-cp.stdout" 2> "$TEMP/signal-cp.stderr" &
pid_a=$!
reached=0
ticks=0
while [[ "$ticks" -lt 100 ]]; do
    if [[ -s "$CP_ENTERED" ]]; then
        reached=1
        break
    fi
    if ! kill -0 "$pid_a" 2>/dev/null; then
        break
    fi
    sleep 0.05
    ticks=$((ticks + 1))
done
if [[ "$reached" != 1 ]]; then
    printf 'installer did not reach the staged copy before SIGTERM\n' >&2
    cat "$TEMP/signal-cp.stdout" >&2 || true
    cat "$TEMP/signal-cp.stderr" >&2 || true
    exit 1
fi
kill -TERM "$pid_a" 2>/dev/null || true
if command -v pkill >/dev/null 2>&1; then
    pkill -TERM -P "$pid_a" 2>/dev/null || true
fi
cp_status=0
wait_pid "$pid_a" || cp_status=$?
pid_a=""
[[ "$cp_status" -ne 0 ]]
[[ "$(cat "$DEST/preserve-marker")" == "orphan backup" ]]
[[ ! -s "$TEMP/signal-cp.stdout" ]]
[[ ! -e "$FIXTURE_OPEN_LOG" ]]
[[ -z "$(find "$HOME/Applications" -name '.NGMBridge-install.*' -print)" ]]
printf 'PASS: SIGTERM during the staged copy releases the lock and keeps the installed app\n'

rm -f "$CP_ENTERED" "$CP_RELEASE" "$FIXTURE_ROOT/bin/cp"
unset NGMBRIDGE_INSTALL_LOCK_WAIT_LOG || true

mkdir -p "$HOME/Applications/.NGMBridge-install.backup/NGMBridge.app"
printf 'user app\n' > "$HOME/Applications/.NGMBridge-install.backup/NGMBridge.app/keep"
mkdir -p "$HOME/Applications/.NGMBridge-install.a1b2c3/NGMBridge.app"
printf 'partial temp\n' > "$HOME/Applications/.NGMBridge-install.a1b2c3/NGMBridge.app/partial"
: > "$HOME/Applications/.NGMBridge-install.a1b2c3/.ngmbridge-installer"
mkdir -p "$HOME/Applications/.NGMBridge-install.zzzzzz"
printf 'compound name\n' > "$HOME/Applications/.NGMBridge-install.zzzzzz/NGMBridge.app:previous.app"
: > "$HOME/Applications/.NGMBridge-install.zzzzzz/.ngmbridge-installer"
rm -f "$FIXTURE_OPEN_LOG"
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/userdata.stdout" 2> "$TEMP/userdata.stderr"
[[ "$(cat "$HOME/Applications/.NGMBridge-install.backup/NGMBridge.app/keep")" == "user app" ]]
[[ ! -e "$HOME/Applications/.NGMBridge-install.a1b2c3" ]]
[[ "$(cat "$HOME/Applications/.NGMBridge-install.zzzzzz/NGMBridge.app:previous.app")" == "compound name" ]]
rm -rf "$HOME/Applications/.NGMBridge-install.backup" "$HOME/Applications/.NGMBridge-install.zzzzzz"
printf 'PASS: recovery removes marked installer temps and keeps a backup that only contains NGMBridge.app\n'
printf 'PASS: recovery does not treat a colon-joined filename as an allowlisted payload\n'

link_target="$(mktemp -d)"
mkdir -p "$link_target/previous.app"
printf 'linked backup\n' > "$link_target/previous.app/preserve-marker"
: > "$link_target/.ngmbridge-installer"
ln -s "$link_target" "$HOME/Applications/.NGMBridge-install.abcdef"
rm -rf "$DEST"
rm -f "$FIXTURE_OPEN_LOG"
export FIXTURE_BUILD_STATUS=42
link_status=0
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/link.stdout" 2> "$TEMP/link.stderr" || link_status=$?
unset FIXTURE_BUILD_STATUS
[[ "$link_status" -eq 42 ]]
[[ "$(cat "$link_target/previous.app/preserve-marker")" == "linked backup" ]]
[[ ! -e "$DEST" ]]
rm -f "$HOME/Applications/.NGMBridge-install.abcdef"
rm -rf "$link_target"
printf 'PASS: recovery does not follow a symlinked staging directory\n'

holder="$TEMP/holder/install-user.sh"
mkdir -p "$TEMP/holder"
printf '#!/bin/bash\nsleep 30\n' > "$holder"
bash "$holder" &
owner_pid=$!
ln -s "$owner_pid" "$HOME/Applications/.NGMBridge-install.lock"
rm -f "$FIXTURE_OPEN_LOG"
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/legacy.stdout" 2> "$TEMP/legacy.stderr" &
pid_a=$!
seen_owner=0
ticks=0
while [[ "$ticks" -lt 40 ]]; do
    if [[ ! -L "$HOME/Applications/.NGMBridge-install.lock" || "$(readlink "$HOME/Applications/.NGMBridge-install.lock")" != "$owner_pid" ]]; then
        printf 'legacy lock was removed while its owner was live\n' >&2
        exit 1
    fi
    if LC_ALL=C ps -p "$pid_a" -o command= | grep -q install-user.sh; then
        seen_owner=1
        sleep 0.2
        if [[ "$(readlink "$HOME/Applications/.NGMBridge-install.lock")" != "$owner_pid" ]]; then
            printf 'legacy lock was removed while its owner was live\n' >&2
            exit 1
        fi
        break
    fi
    sleep 0.05
    ticks=$((ticks + 1))
done
[[ "$seen_owner" == 1 ]]
kill "$owner_pid" 2>/dev/null || true
wait "$owner_pid" 2>/dev/null || true
dead_owner="$owner_pid"
owner_pid=""
legacy_status=0
wait_pid "$pid_a" || legacy_status=$?
pid_a=""
[[ "$legacy_status" -ne 0 ]]
[[ ! -s "$TEMP/legacy.stdout" ]]
[[ -L "$HOME/Applications/.NGMBridge-install.lock" ]]
[[ "$(readlink "$HOME/Applications/.NGMBridge-install.lock")" == "$dead_owner" ]]
grep -Fq "Stop every NGMBridge installer, remove that path, and run this installer again." "$TEMP/legacy.stderr"
rm -f "$HOME/Applications/.NGMBridge-install.lock"
printf 'PASS: a live legacy lock owner is not removed\n'

compiler=""
if command -v clang >/dev/null 2>&1; then
    compiler=clang
elif command -v cc >/dev/null 2>&1; then
    compiler=cc
fi
[[ -n "$compiler" ]]
"$compiler" --version >&2 || true
suffixless="$(mktemp)"
printf 'int main(void) { return 0; }\n' > "$suffixless"
if "$compiler" -O2 -o "$suffixless.out" "$suffixless" >/dev/null 2>&1; then
    printf 'suffixless compile unexpectedly succeeded\n' >&2
    exit 1
fi
"$compiler" -x c -O2 -o "$suffixless.out" "$suffixless"
[[ -x "$suffixless.out" ]]
rm -rf "$DEST"
mkdir -p "$HOME/Applications/.NGMBridge-install.orphan/previous.app/previous.app"
printf 'compiled restore\n' > "$HOME/Applications/.NGMBridge-install.orphan/previous.app/preserve-marker"
printf 'compiled inner\n' > "$HOME/Applications/.NGMBridge-install.orphan/previous.app/previous.app/marker"
: > "$HOME/Applications/.NGMBridge-install.orphan/.ngmbridge-installer"
cat > "$FIXTURE_ROOT/bin/mv" <<'STUB'
#!/bin/bash
set -euo pipefail
for arg in "$@"; do
    case "$arg" in
        -nT|-T)
            printf 'mv: illegal option -- T\n' >&2
            exit 1
            ;;
    esac
done
exec /bin/mv "$@"
STUB
chmod +x "$FIXTURE_ROOT/bin/mv"
export FIXTURE_BUILD_STATUS=42
compile_status=0
compile_tmp="$TEMP/rename-tmp"
mkdir -p "$compile_tmp"
TMPDIR="$compile_tmp" bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/compile.stdout" 2> "$TEMP/compile.stderr" || compile_status=$?
unset FIXTURE_BUILD_STATUS
rm -f "$FIXTURE_ROOT/bin/mv"
[[ -z "$(find "$compile_tmp" -name 'ngmbridge-rename.*' -print)" ]]
[[ "$compile_status" -eq 42 ]]
[[ "$(cat "$DEST/preserve-marker")" == "compiled restore" ]]
[[ "$(cat "$DEST/previous.app/marker")" == "compiled inner" ]]
[[ ! -e "$HOME/Applications/.NGMBridge-install.orphan" ]]
printf 'PASS: exclusive rename compiles with -x c when mv -T is unavailable\n'

export CP_ENTERED="$TEMP/cp.entered"
export CP_RELEASE="$TEMP/cp.release"
export NGMBRIDGE_INSTALL_LOCK_WAIT_LOG="$TEMP/lock-wait"
cat > "$FIXTURE_ROOT/bin/cp" <<'STUB'
#!/bin/bash
set -euo pipefail
if [[ "${1:-}" == "-R" && "${2:-}" == "$FIXTURE_ROOT/.build/NGMBridge.app" ]]; then
    printf '%s\n' "$$" >> "$CP_ENTERED"
    while [[ ! -f "$CP_RELEASE" ]]; do
        sleep 0.05
    done
fi
exec /bin/cp "$@"
STUB
chmod +x "$FIXTURE_ROOT/bin/cp"
rm -rf "$HOME/Applications/.NGMBridge-install.lock"
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/a.stdout" 2> "$TEMP/a.stderr" &
pid_a=$!
reached=0
ticks=0
while [[ "$ticks" -lt 100 ]]; do
    if [[ -s "$CP_ENTERED" ]]; then
        reached=1
        break
    fi
    if ! kill -0 "$pid_a" 2>/dev/null; then
        break
    fi
    sleep 0.05
    ticks=$((ticks + 1))
done
if [[ "$reached" != 1 ]]; then
    printf 'first installer did not reach the staged copy\n' >&2
    cat "$TEMP/a.stdout" >&2 || true
    cat "$TEMP/a.stderr" >&2 || true
    exit 1
fi
[[ -L "$HOME/Applications/.NGMBridge-install.lock" ]]
[[ "$(readlink "$HOME/Applications/.NGMBridge-install.lock")" == "$pid_a" ]]
if ln -s "$$" "$HOME/Applications/.NGMBridge-install.lock" 2>/dev/null; then
    printf 'historical ln -s acquired the legacy lock\n' >&2
    exit 1
fi
if mkdir "$HOME/Applications/.NGMBridge-install.lock" 2>/dev/null; then
    printf 'historical mkdir acquired the legacy lock\n' >&2
    exit 1
fi
[[ ! -e "$HOME/Applications/.NGMBridge-install.lock/$$" ]]
printf 'PASS: a pid symlink blocks historical ln -s and mkdir lock acquisition\n'
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/b.stdout" 2> "$TEMP/b.stderr" &
pid_b=$!
# The first installer holds flock before it publishes the legacy directory.
# The second must block on that flock, and must not delete the replacement.
waited=0
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 \
    21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40 \
    41 42 43 44 45 46 47 48 49 50 51 52 53 54 55 56 57 58 59 60 \
    61 62 63 64 65 66 67 68 69 70 71 72 73 74 75 76 77 78 79 80 \
    81 82 83 84 85 86 87 88 89 90 91 92 93 94 95 96 97 98 99 100; do
    if [[ -f "$NGMBRIDGE_INSTALL_LOCK_WAIT_LOG" ]] && grep -qx "$pid_b" "$NGMBRIDGE_INSTALL_LOCK_WAIT_LOG"; then
        waited=1
        break
    fi
    cp_lines="$(wc -l < "$CP_ENTERED" | tr -d '[:space:]')"
    if [[ "$cp_lines" != 1 ]]; then
        printf 'second installer copied without waiting for the lock\n' >&2
        exit 1
    fi
    if ! kill -0 "$pid_b" 2>/dev/null; then
        printf 'second installer exited while the first still held the legacy lock\n' >&2
        cat "$TEMP/b.stdout" >&2 || true
        cat "$TEMP/b.stderr" >&2 || true
        exit 1
    fi
    sleep 0.05
done
[[ "$waited" == 1 ]]
cp_lines="$(wc -l < "$CP_ENTERED" | tr -d '[:space:]')"
[[ "$cp_lines" == 1 ]]
[[ "$(readlink "$HOME/Applications/.NGMBridge-install.lock")" == "$pid_a" ]]
kill -0 "$pid_b"
printf 'go\n' > "$CP_RELEASE"
status_a=0
status_b=0
wait_pid "$pid_a" || status_a=$?
wait_pid "$pid_b" || status_b=$?
pid_a=""
pid_b=""
[[ "$status_a" -eq 0 && "$status_b" -eq 0 ]]
[[ "$(cat "$TEMP/a.stdout")" == "Installed: $DEST" ]]
[[ "$(cat "$TEMP/b.stdout")" == "Installed: $DEST" ]]
cmp "$FIXTURE_ROOT/.build/bin/NGMBridge" "$DEST/Contents/MacOS/NGMBridge"
[[ ! -e "$DEST/preserve-marker" ]]
[[ -z "$(find "$DEST" -mindepth 1 -name 'NGMBridge.app' -print)" ]]
cp_lines="$(wc -l < "$CP_ENTERED" | tr -d '[:space:]')"
[[ "$cp_lines" == 2 ]]
[[ -z "$(find "$HOME/Applications" -name '.NGMBridge-install.*' -print)" ]]
printf 'PASS: overlapping installers take the lock one at a time and do not nest\n'

rm -f "$FIXTURE_ROOT/bin/cp" "$NGMBRIDGE_INSTALL_LOCK_WAIT_LOG" "$FIXTURE_OPEN_LOG"
# macOS has Perl flock(2) but no flock command. Lock the inherited open
# file description just as the installer does for its no-CLI fallback.
fixture_flock() {
    perl -e 'use Fcntl qw(:flock); open(my $fh, ">>&", 8) or die $!;
        flock($fh, $ARGV[0] eq "unlock" ? LOCK_UN : LOCK_EX) or die $!;' "$1"
}
exec 8>>"$HOME/Applications/.NGMBridge-install-lock"
fixture_flock lock
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/flock.stdout" 2> "$TEMP/flock.stderr" &
pid_a=$!
logged=0
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 \
    21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40 \
    41 42 43 44 45 46 47 48 49 50 51 52 53 54 55 56 57 58 59 60 \
    61 62 63 64 65 66 67 68 69 70 71 72 73 74 75 76 77 78 79 80 \
    81 82 83 84 85 86 87 88 89 90 91 92 93 94 95 96 97 98 99 100; do
    if [[ -f "$NGMBRIDGE_INSTALL_LOCK_WAIT_LOG" ]] && grep -qx "$pid_a" "$NGMBRIDGE_INSTALL_LOCK_WAIT_LOG"; then
        logged=1
        break
    fi
    if ! kill -0 "$pid_a" 2>/dev/null; then
        break
    fi
    sleep 0.05
done
[[ "$logged" == 1 ]]
[[ ! -s "$TEMP/flock.stdout" ]]
[[ ! -e "$HOME/Applications/.NGMBridge-install.lock" ]]
fixture_flock unlock
status_a=0
wait_pid "$pid_a" || status_a=$?
pid_a=""
exec 8>&-
[[ "$status_a" -eq 0 ]]
[[ "$(cat "$TEMP/flock.stdout")" == "Installed: $DEST" ]]
[[ -z "$(find "$HOME/Applications" -name '.NGMBridge-install.*' -print)" ]]
printf 'PASS: flock wait is recorded only after the non-blocking lock fails\n'

# GNU mv -nT may exit 0 without moving when a destination appears during
# rollback. A synthetic contender must not be treated as the restored app.
printf 'original bundle\n' > "$DEST/previous-marker"
rm -f "$FIXTURE_OPEN_LOG"
cat > "$FIXTURE_ROOT/bin/mv" <<'STUB'
#!/bin/bash
set -euo pipefail
if [[ "$#" == 3 && "$1" == "-nT" && "$2" == */previous.app && "$3" == "$DEST" ]]; then
    mkdir -p "$DEST"
    printf 'contender\n' > "$DEST/contender-marker"
    exit 0
fi
if [[ "$1" == "-nT" || "$1" == "-n" ]] && [[ "${2:-}" == *'/.NGMBridge-install.incoming.'*'/NGMBridge.app' && "${3:-}" == "$DEST" ]]; then
    exit 77
fi
exec /bin/mv "$@"
STUB
chmod +x "$FIXTURE_ROOT/bin/mv"
status=0
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/no-op.stdout" 2> "$TEMP/no-op.stderr" || status=$?
[[ "$status" == 77 ]]
[[ ! -s "$TEMP/no-op.stdout" && ! -e "$FIXTURE_OPEN_LOG" ]]
[[ -f "$DEST/contender-marker" && ! -e "$DEST/previous-marker" ]]
backup="$(find "$HOME/Applications" -path '*/previous.app/previous-marker' -print)"
[[ -n "$backup" && "$(cat "$backup")" == 'original bundle' ]]
grep -Fxq "Previous installation retained at: ${backup%/previous-marker}" "$TEMP/no-op.stderr" || {
    printf 'The prior bundle was not restored; expected its recovery location on stderr.\n' >&2
    exit 1
}
printf 'PASS: no-op rollback is reported and preserves the previous bundle\n'

rm -f "$FIXTURE_ROOT/bin/mv" "$FIXTURE_OPEN_LOG"
rm -rf "$DEST" "$HOME/Applications/.NGMBridge-install.lock"
mkdir -p "$HOME/Applications/.NGMBridge-install.lock"
empty_status=0
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/empty.stdout" 2> "$TEMP/empty.stderr" || empty_status=$?
[[ "$empty_status" -ne 0 ]]
[[ ! -s "$TEMP/empty.stdout" ]]
[[ -d "$HOME/Applications/.NGMBridge-install.lock" ]]
[[ ! -L "$HOME/Applications/.NGMBridge-install.lock" ]]
[[ ! -e "$HOME/Applications/.NGMBridge-install.lock/pid" ]]
[[ ! -e "$DEST" ]]
grep -Fq "Legacy install lock ownership is indeterminate: $HOME/Applications/.NGMBridge-install.lock" "$TEMP/empty.stderr"
rm -rf "$HOME/Applications/.NGMBridge-install.lock"
printf 'PASS: an empty legacy lock directory is not deleted\n'

rm -f "$FIXTURE_ROOT/bin/mv" "$FIXTURE_OPEN_LOG"
rm -rf "$DEST"
find "$HOME/Applications" -maxdepth 1 \( -name '.NGMBridge-install.*' -o -name '.NGMBridge-displaced.*' \) -exec rm -rf {} +
cat > "$FIXTURE_ROOT/bin/mv" <<'STUB'
#!/bin/bash
set -euo pipefail
if [[ "${1:-}" == "-nT" && "${2:-}" == *'/.NGMBridge-install.incoming.'*'/NGMBridge.app' && "${3:-}" == "$DEST" ]]; then
    mkdir -p "$DEST"
    printf 'competitor\n' > "$DEST/marker"
    exit 0
fi
if [[ "${1:-}" == "-n" && "${2:-}" == *'/.NGMBridge-install.incoming.'*'/NGMBridge.app' && "${3:-}" == "$DEST" ]]; then
    mkdir -p "$DEST"
    printf 'competitor\n' > "$DEST/marker"
    /bin/mv -n "$2" "$3"
    kill -TERM "$PPID"
    exit 0
fi
exec /bin/mv "$@"
STUB
chmod +x "$FIXTURE_ROOT/bin/mv"
nest_status=0
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/nest.stdout" 2> "$TEMP/nest.stderr" || nest_status=$?
[[ "$nest_status" -ne 0 ]]
[[ ! -s "$TEMP/nest.stdout" ]]
[[ "$(cat "$DEST/marker")" == "competitor" ]]
[[ ! -e "$DEST/NGMBridge.app" ]]
[[ ! -e "$DEST/Contents" ]]
[[ ! -e "$FIXTURE_OPEN_LOG" ]]
rm -f "$FIXTURE_ROOT/bin/mv"
printf 'PASS: final publication does not nest into a destination that appears\n'

rm -rf "$DEST" "$HOME/Applications/.NGMBridge-install.orphan"
find "$HOME/Applications" -maxdepth 1 -name '.NGMBridge-displaced.*' -exec rm -rf {} +
mkdir -p "$HOME/Applications/.NGMBridge-install.orphan/previous.app/previous.app"
printf 'outer bundle\n' > "$HOME/Applications/.NGMBridge-install.orphan/previous.app/outer-marker"
printf 'inner bundle\n' > "$HOME/Applications/.NGMBridge-install.orphan/previous.app/previous.app/marker"
: > "$HOME/Applications/.NGMBridge-install.orphan/.ngmbridge-installer"
rm -f "$FIXTURE_OPEN_LOG"
export FIXTURE_BUILD_STATUS=42
inner_status=0
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/inner.stdout" 2> "$TEMP/inner.stderr" || inner_status=$?
unset FIXTURE_BUILD_STATUS
[[ "$inner_status" -eq 42 ]]
[[ "$(cat "$DEST/outer-marker")" == "outer bundle" ]]
[[ "$(cat "$DEST/previous.app/marker")" == "inner bundle" ]]
[[ ! -e "$HOME/Applications/.NGMBridge-install.orphan" ]]
[[ ! -e "$FIXTURE_OPEN_LOG" ]]
printf 'PASS: rollback keeps an entry named previous.app inside the restored bundle\n'

rm -rf "$DEST" "$HOME/Applications/.NGMBridge-install.lock"
sleep 30 &
owner_pid=$!
mkdir -p "$HOME/Applications/.NGMBridge-install.lock"
printf '%s\n' "$owner_pid" > "$HOME/Applications/.NGMBridge-install.lock/pid"
incomplete_status=0
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/incomplete.stdout" 2> "$TEMP/incomplete.stderr" || incomplete_status=$?
[[ "$incomplete_status" -ne 0 ]]
[[ ! -s "$TEMP/incomplete.stdout" ]]
[[ "$(cat "$HOME/Applications/.NGMBridge-install.lock/pid")" == "$owner_pid" ]]
[[ ! -e "$HOME/Applications/.NGMBridge-install.lock/started" ]]
[[ ! -e "$DEST" ]]
grep -Fq "Legacy install lock ownership is indeterminate: $HOME/Applications/.NGMBridge-install.lock" "$TEMP/incomplete.stderr"
kill "$owner_pid" 2>/dev/null || true
wait "$owner_pid" 2>/dev/null || true
owner_pid=""
rm -rf "$HOME/Applications/.NGMBridge-install.lock"
printf 'PASS: a live legacy lock with no start time is not deleted\n'

rm -rf "$DEST" "$HOME/Applications/.NGMBridge-install.lock"
find "$HOME/Applications" -maxdepth 1 -name '.NGMBridge-install.*' -exec rm -rf {} +
ready="$TEMP/legacy-ready"
please="$TEMP/legacy-please-flock"
rm -f "$ready" "$please" "$FIXTURE_OPEN_LOG"
cat > "$TEMP/legacy-holder.sh" << 'EOF'
#!/bin/bash
set -euo pipefail
legacy="$1"
lockfile="$2"
ready="$3"
please="$4"
token="$(LC_ALL=C ps -p $$ -o lstart= | tr -s '[:space:]' ' ')"
token="${token#"${token%%[![:space:]]*}"}"
token="${token%"${token##*[![:space:]]}"}"
mkdir -p "$legacy"
printf '%s\n' "$$" > "$legacy/pid"
printf '%s\n' "$token" > "$legacy/started"
printf ready > "$ready"
while [[ ! -f "$please" ]]; do
    sleep 0.05
done
exec 7>>"$lockfile"
perl -e 'use Fcntl qw(:flock); open(my $fh, ">>&", 7) or die $!; flock($fh, LOCK_EX) or die $!;'
rm -rf "$legacy"
perl -e 'use Fcntl qw(:flock); open(my $fh, ">>&", 7) or die $!; flock($fh, LOCK_UN) or die $!;'
EOF
chmod +x "$TEMP/legacy-holder.sh"
bash "$TEMP/legacy-holder.sh" \
    "$HOME/Applications/.NGMBridge-install.lock" \
    "$HOME/Applications/.NGMBridge-install-lock" \
    "$ready" "$please" &
owner_pid=$!
ticks=0
while [[ ! -f "$ready" && "$ticks" -lt 50 ]]; do
    sleep 0.05
    ticks=$((ticks + 1))
done
[[ -f "$ready" ]]
[[ "$(cat "$HOME/Applications/.NGMBridge-install.lock/pid")" == "$owner_pid" ]]
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/mixed.stdout" 2> "$TEMP/mixed.stderr" &
pid_a=$!
ticks=0
while [[ "$ticks" -lt 40 ]]; do
    if ! kill -0 "$pid_a" 2>/dev/null; then
        break
    fi
    exec 8>>"$HOME/Applications/.NGMBridge-install-lock"
    if ! perl -e 'use Fcntl qw(:flock); open(my $fh, ">>&", 8) or exit 2; exit(flock($fh, LOCK_EX|LOCK_NB) ? 0 : 1)'; then
        exec 8>&-
        break
    fi
    perl -e 'use Fcntl qw(:flock); open(my $fh, ">>&", 8) or die $!; flock($fh, LOCK_UN) or die $!;'
    exec 8>&-
    sleep 0.05
    ticks=$((ticks + 1))
done
exec 8>&- || true
printf go > "$please"
mixed_status=0
wait_pid "$pid_a" || mixed_status=$?
pid_a=""
owner_status=0
wait_pid "$owner_pid" || owner_status=$?
owner_pid=""
[[ "$mixed_status" -eq 0 && "$owner_status" -eq 0 ]]
[[ "$(cat "$TEMP/mixed.stdout")" == "Installed: $DEST" ]]
[[ ! -e "$HOME/Applications/.NGMBridge-install.lock" ]]
printf 'PASS: an older installer that publishes the legacy lock before flock is not deadlocked\n'

rm -rf "$DEST"
rm -f "$FIXTURE_OPEN_LOG"
cat > "$FIXTURE_ROOT/bin/codesign" <<'STUB'
#!/bin/bash
set -euo pipefail
app=""
for arg in "$@"; do
    case "$arg" in
        -*) ;;
        *) app="$arg" ;;
    esac
done
mkdir -p "$app/NGMBridge.app"
printf 'kept child\n' > "$app/NGMBridge.app/marker"
STUB
chmod +x "$FIXTURE_ROOT/bin/codesign"
child_status=0
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/child.stdout" 2> "$TEMP/child.stderr" || child_status=$?
[[ "$child_status" -eq 0 ]]
[[ "$(cat "$TEMP/child.stdout")" == "Installed: $DEST" ]]
[[ "$(cat "$DEST/NGMBridge.app/marker")" == "kept child" ]]
[[ -f "$DEST/Contents/MacOS/NGMBridge" ]]
cat > "$FIXTURE_ROOT/bin/codesign" <<'STUB'
#!/bin/bash
printf 'fixture signing diagnostic\n' >&2
STUB
chmod +x "$FIXTURE_ROOT/bin/codesign"
printf 'PASS: a child named NGMBridge.app inside the published bundle is kept\n'

rm -rf "$DEST" "$HOME/Applications/.NGMBridge-install.orphan"
mkdir -p "$HOME/Applications/.NGMBridge-install.orphan/previous.app"
printf 'source cleanup\n' > "$HOME/Applications/.NGMBridge-install.orphan/previous.app/preserve-marker"
: > "$HOME/Applications/.NGMBridge-install.orphan/.ngmbridge-installer"
compile_tmp="$TEMP/rename-src"
mkdir -p "$compile_tmp"
export COMPILE_GATE="$TEMP/compile.gate"
rm -f "$COMPILE_GATE"
cat > "$FIXTURE_ROOT/bin/mv" <<'STUB'
#!/bin/bash
set -euo pipefail
for arg in "$@"; do
    case "$arg" in
        -nT|-T)
            printf 'mv: illegal option -- T\n' >&2
            exit 1
            ;;
    esac
done
exec /bin/mv "$@"
STUB
cat > "$FIXTURE_ROOT/bin/clang" <<'STUB'
#!/bin/bash
printf 'compiling\n' > "$COMPILE_GATE"
sleep 30
STUB
cp "$FIXTURE_ROOT/bin/clang" "$FIXTURE_ROOT/bin/cc"
chmod +x "$FIXTURE_ROOT/bin/mv" "$FIXTURE_ROOT/bin/clang" "$FIXTURE_ROOT/bin/cc"
export FIXTURE_BUILD_STATUS=42
TMPDIR="$compile_tmp" bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/src.stdout" 2> "$TEMP/src.stderr" &
pid_a=$!
ticks=0
while [[ ! -s "$COMPILE_GATE" && "$ticks" -lt 100 ]]; do
    if ! kill -0 "$pid_a" 2>/dev/null; then
        break
    fi
    sleep 0.05
    ticks=$((ticks + 1))
done
[[ -s "$COMPILE_GATE" ]]
kill -TERM "$pid_a" 2>/dev/null || true
if command -v pkill >/dev/null 2>&1; then
    pkill -TERM -P "$pid_a" 2>/dev/null || true
fi
wait_pid "$pid_a" || true
pid_a=""
unset FIXTURE_BUILD_STATUS
rm -f "$FIXTURE_ROOT/bin/mv" "$FIXTURE_ROOT/bin/clang" "$FIXTURE_ROOT/bin/cc"
[[ -z "$(find "$compile_tmp" -name 'ngmbridge-rename*' -print)" ]]
[[ ! -e "$compile_tmp/ngmbridge-rename.XXXXXX.c" ]]
printf 'PASS: an interrupted rename compile removes its source file\n'

holder="$TEMP/tz-holder/install-user.sh"
mkdir -p "$TEMP/tz-holder"
printf '#!/bin/bash\nsleep 30\n' > "$holder"
chmod +x "$holder"
bash "$holder" &
owner_pid=$!
rm -rf "$DEST" "$HOME/Applications/.NGMBridge-install.lock"
mkdir -p "$HOME/Applications/.NGMBridge-install.lock"
printf '%s\n' "$owner_pid" > "$HOME/Applications/.NGMBridge-install.lock/pid"
printf 'timezone-mismatch\n' > "$HOME/Applications/.NGMBridge-install.lock/started"
rm -f "$FIXTURE_OPEN_LOG"
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/tz.stdout" 2> "$TEMP/tz.stderr" &
pid_a=$!
ticks=0
while [[ "$ticks" -lt 40 ]]; do
    if [[ ! -d "$HOME/Applications/.NGMBridge-install.lock" || "$(cat "$HOME/Applications/.NGMBridge-install.lock/pid" 2>/dev/null || true)" != "$owner_pid" ]]; then
        printf 'live installer lock was replaced after a mismatched start time\n' >&2
        exit 1
    fi
    sleep 0.05
    ticks=$((ticks + 1))
done
[[ "$(cat "$HOME/Applications/.NGMBridge-install.lock/started")" == "timezone-mismatch" ]]
[[ ! -s "$TEMP/tz.stdout" ]]
[[ ! -e "$DEST" ]]
kill -TERM "$pid_a" 2>/dev/null || true
if command -v pkill >/dev/null 2>&1; then
    pkill -TERM -P "$pid_a" 2>/dev/null || true
fi
wait_pid "$pid_a" || true
pid_a=""
kill "$owner_pid" 2>/dev/null || true
wait "$owner_pid" 2>/dev/null || true
owner_pid=""
rm -rf "$HOME/Applications/.NGMBridge-install.lock"
printf 'PASS: a live installer lock is kept when its start time was recorded in another timezone\n'

rm -rf "$DEST" \
    "$HOME/Applications/.NGMBridge-install.aaaaaa" \
    "$HOME/Applications/.NGMBridge-install.zzzzzz"
mkdir -p "$HOME/Applications/.NGMBridge-install.aaaaaa/previous.app"
mkdir -p "$HOME/Applications/.NGMBridge-install.zzzzzz/previous.app"
printf 'older\n' > "$HOME/Applications/.NGMBridge-install.aaaaaa/previous.app/preserve-marker"
printf 'newer\n' > "$HOME/Applications/.NGMBridge-install.zzzzzz/previous.app/preserve-marker"
: > "$HOME/Applications/.NGMBridge-install.aaaaaa/.ngmbridge-installer"
: > "$HOME/Applications/.NGMBridge-install.zzzzzz/.ngmbridge-installer"
rm -f "$FIXTURE_OPEN_LOG"
export FIXTURE_BUILD_STATUS=42
many_status=0
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/many.stdout" 2> "$TEMP/many.stderr" || many_status=$?
unset FIXTURE_BUILD_STATUS
[[ "$many_status" -eq 42 ]]
[[ ! -e "$DEST" ]]
[[ "$(cat "$HOME/Applications/.NGMBridge-install.aaaaaa/previous.app/preserve-marker")" == "older" ]]
[[ "$(cat "$HOME/Applications/.NGMBridge-install.zzzzzz/previous.app/preserve-marker")" == "newer" ]]
grep -Fq "Multiple previous installations were found. Recovery cannot tell which is newer:" "$TEMP/many.stderr"
grep -Fq "$HOME/Applications/.NGMBridge-install.aaaaaa/previous.app" "$TEMP/many.stderr"
grep -Fq "$HOME/Applications/.NGMBridge-install.zzzzzz/previous.app" "$TEMP/many.stderr"
rm -rf "$HOME/Applications/.NGMBridge-install.aaaaaa" "$HOME/Applications/.NGMBridge-install.zzzzzz"
printf 'PASS: recovery reports every backup when it cannot tell which is newer\n'

rm -rf "$DEST" "$HOME/Applications/.NGMBridge-install.orphan"
mkdir -p "$DEST"
printf 'still installed\n' > "$DEST/preserve-marker"
compile_tmp="$TEMP/rename-before-move"
mkdir -p "$compile_tmp"
export COMPILE_GATE="$TEMP/compile-before.gate"
rm -f "$COMPILE_GATE" "$FIXTURE_OPEN_LOG"
cat > "$FIXTURE_ROOT/bin/mv" <<'STUB'
#!/bin/bash
set -euo pipefail
for arg in "$@"; do
    case "$arg" in
        -nT|-T)
            printf 'mv: illegal option -- T\n' >&2
            exit 1
            ;;
    esac
done
exec /bin/mv "$@"
STUB
cat > "$FIXTURE_ROOT/bin/clang" <<'STUB'
#!/bin/bash
printf 'compiling\n' > "$COMPILE_GATE"
sleep 30
STUB
cp "$FIXTURE_ROOT/bin/clang" "$FIXTURE_ROOT/bin/cc"
chmod +x "$FIXTURE_ROOT/bin/mv" "$FIXTURE_ROOT/bin/clang" "$FIXTURE_ROOT/bin/cc"
TMPDIR="$compile_tmp" bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/early.stdout" 2> "$TEMP/early.stderr" &
pid_a=$!
ticks=0
while [[ ! -s "$COMPILE_GATE" && "$ticks" -lt 100 ]]; do
    if ! kill -0 "$pid_a" 2>/dev/null; then
        break
    fi
    sleep 0.05
    ticks=$((ticks + 1))
done
[[ -s "$COMPILE_GATE" ]]
kill -INT "$pid_a" 2>/dev/null || true
if command -v pkill >/dev/null 2>&1; then
    pkill -INT -P "$pid_a" 2>/dev/null || true
fi
wait_pid "$pid_a" || true
pid_a=""
rm -f "$FIXTURE_ROOT/bin/mv" "$FIXTURE_ROOT/bin/clang" "$FIXTURE_ROOT/bin/cc"
[[ "$(cat "$DEST/preserve-marker")" == "still installed" ]]
[[ -z "$(find "$HOME/Applications" -path '*/previous.app/preserve-marker' -print)" ]]
[[ ! -s "$TEMP/early.stdout" ]]
printf 'PASS: helper compilation finishes before the installed app is moved aside\n'

rm -rf "$DEST"
mkdir -p "$DEST"
printf 'working app\n' > "$DEST/preserve-marker"
rm -f "$FIXTURE_OPEN_LOG"
cat > "$FIXTURE_ROOT/bin/mv" <<'STUB'
#!/bin/bash
set -euo pipefail
for arg in "$@"; do
    case "$arg" in
        -nT|-T)
            printf 'mv: illegal option -- T\n' >&2
            exit 1
            ;;
    esac
done
exec /bin/mv "$@"
STUB
cat > "$FIXTURE_ROOT/bin/clang" <<'STUB'
#!/bin/bash
set -euo pipefail
out=""
prev=""
for arg in "$@"; do
    if [[ "$prev" == "-o" ]]; then
        out="$arg"
    fi
    prev="$arg"
done
printf '#!/bin/bash\nprintf "rename: Operation not supported\\n" >&2\nexit 1\n' > "$out"
chmod +x "$out"
STUB
cp "$FIXTURE_ROOT/bin/clang" "$FIXTURE_ROOT/bin/cc"
chmod +x "$FIXTURE_ROOT/bin/mv" "$FIXTURE_ROOT/bin/clang" "$FIXTURE_ROOT/bin/cc"
volume_status=0
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/volume.stdout" 2> "$TEMP/volume.stderr" || volume_status=$?
[[ "$volume_status" -ne 0 ]]
[[ ! -s "$TEMP/volume.stdout" ]]
[[ "$(cat "$DEST/preserve-marker")" == "working app" ]]
[[ -z "$(find "$HOME/Applications" -path '*/previous.app/preserve-marker' -print)" ]]
grep -Fq "Exclusive rename failed on $HOME/Applications." "$TEMP/volume.stderr"
rm -f "$FIXTURE_ROOT/bin/mv" "$FIXTURE_ROOT/bin/clang" "$FIXTURE_ROOT/bin/cc"
printf 'PASS: exclusive rename is proven on the destination volume before the app is moved\n'

rm -rf "$DEST"
mkdir -p "$DEST"
printf 'original\n' > "$DEST/preserve-marker"
rm -f "$FIXTURE_OPEN_LOG"
cat > "$FIXTURE_ROOT/bin/mv" <<'STUB'
#!/bin/bash
set -euo pipefail
if [[ "${1:-}" == "$DEST" && "${2:-}" == *'.NGMBridge-displaced.'* ]]; then
    /bin/mv "$@"
    kill -TERM "$PPID"
    exit 0
fi
if [[ "${1:-}" == "-nT" || "${1:-}" == "-n" ]] && [[ "${2:-}" == *'/.NGMBridge-install.incoming.'*'/NGMBridge.app' && "${3:-}" == "$DEST" ]]; then
    mkdir -p "$DEST"
    printf 'competitor\n' > "$DEST/user-marker"
    exit 1
fi
exec /bin/mv "$@"
STUB
chmod +x "$FIXTURE_ROOT/bin/mv"
signal_cleanup_status=0
bash "$FIXTURE_ROOT/Scripts/install-user.sh" > "$TEMP/signal-cleanup.stdout" 2> "$TEMP/signal-cleanup.stderr" || signal_cleanup_status=$?
[[ "$signal_cleanup_status" -ne 143 ]]
[[ ! -s "$TEMP/signal-cleanup.stdout" ]]
[[ "$(cat "$DEST/preserve-marker")" == "original" ]]
[[ ! -e "$HOME/Applications/.NGMBridge-install.lock" ]]
rm -f "$FIXTURE_ROOT/bin/mv"
printf 'PASS: cleanup finishes rollback and releases the lock when interrupted\n'
