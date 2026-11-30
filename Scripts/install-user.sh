#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$HOME/Applications/NGMBridge.app"
STAGING=""
INCOMING=""
INCOMING_DIR=""
LOCK_HELD=0
LOCK_WAIT_LOGGED=0
INSTALLED=0
CLEANED=0

# Advisory lock on one stable file. The file is never renamed, so two waiters
# cannot both decide the lock is stale and move a live owner's lock aside.
LOCK_FILE=""

note_lock_wait() {
    if [[ -n "${NGMBRIDGE_INSTALL_LOCK_WAIT_LOG:-}" && "$LOCK_WAIT_LOGGED" != 1 ]]; then
        printf '%s\n' "$$" >> "$NGMBRIDGE_INSTALL_LOCK_WAIT_LOG"
        LOCK_WAIT_LOGGED=1
    fi
}

process_start() {
    local pid="$1"
    local token=""
    token="$(LC_ALL=C ps -p "$pid" -o lstart= 2>/dev/null | tr -s '[:space:]' ' ' || true)"
    token="${token#"${token%%[![:space:]]*}"}"
    token="${token%"${token##*[![:space:]]}"}"
    printf '%s' "$token"
}

# The previous installer published either a symlink to its pid or a directory
# containing pid and start time. Do not remove that lock while that owner lives.
# One read of the lock. alive, initializing, or stale. A second read can
# observe a different owner and must not be combined with the first.
LEGACY_SEEN_KIND=""
LEGACY_SEEN_PID=""
LEGACY_SEEN_TOKEN=""

LEGACY_CLASS=""

legacy_owner_class() {
    local legacy="$1"
    local pid=""
    local token=""
    local actual=""
    local cmd=""
    LEGACY_SEEN_KIND=""
    LEGACY_SEEN_PID=""
    LEGACY_SEEN_TOKEN=""
    LEGACY_CLASS="absent"
    if [[ -L "$legacy" ]]; then
        pid="$(readlink "$legacy" 2>/dev/null || true)"
        LEGACY_SEEN_KIND="symlink"
        LEGACY_SEEN_PID="$pid"
        if [[ "$pid" =~ ^[0-9]+$ && "$pid" != "$$" ]]; then
            cmd="$(LC_ALL=C ps -p "$pid" -o command= 2>/dev/null || true)"
            if [[ "$cmd" == *install-user.sh* ]]; then
                LEGACY_CLASS="alive"
                return 0
            fi
        fi
        LEGACY_CLASS="stale"
        return 0
    fi
    if [[ -d "$legacy" ]]; then
        pid="$(cat "$legacy/pid" 2>/dev/null || true)"
        token="$(cat "$legacy/started" 2>/dev/null || true)"
        LEGACY_SEEN_KIND="dir"
        LEGACY_SEEN_PID="$pid"
        LEGACY_SEEN_TOKEN="$token"
        if [[ "$pid" =~ ^[0-9]+$ && -n "$token" ]]; then
            actual="$(process_start "$pid")"
            if [[ -n "$actual" && "$actual" == "$token" ]]; then
                LEGACY_CLASS="alive"
                return 0
            fi
            # lstart includes the owner's timezone, so a waiter in another TZ
            # sees a different string for the same live installer.
            cmd="$(LC_ALL=C ps -p "$pid" -o command= 2>/dev/null || true)"
            if [[ "$cmd" == *install-user.sh* ]]; then
                LEGACY_CLASS="alive"
                return 0
            fi
            LEGACY_CLASS="stale"
            return 0
        fi
        # No pid yet, or pid written and started not finished.
        LEGACY_CLASS="initializing"
        return 0
    fi
}

legacy_snapshot_changed() {
    local legacy="$1"
    local pid=""
    local token=""
    if [[ "$LEGACY_SEEN_KIND" == "symlink" ]]; then
        [[ -L "$legacy" ]] || return 0
        pid="$(readlink "$legacy" 2>/dev/null || true)"
        [[ "$pid" == "$LEGACY_SEEN_PID" ]] || return 0
        return 1
    fi
    if [[ "$LEGACY_SEEN_KIND" == "dir" ]]; then
        [[ -d "$legacy" && ! -L "$legacy" ]] || return 0
        pid="$(cat "$legacy/pid" 2>/dev/null || true)"
        token="$(cat "$legacy/started" 2>/dev/null || true)"
        [[ "$pid" == "$LEGACY_SEEN_PID" && "$token" == "$LEGACY_SEEN_TOKEN" ]] || return 0
        return 1
    fi
    return 0
}

lock_fd() {
    local mode="${1:-block}"
    if command -v flock >/dev/null 2>&1; then
        if [[ "$mode" == nonblock ]]; then
            flock -n 9
        else
            flock 9
        fi
        return $?
    fi
    if command -v perl >/dev/null 2>&1; then
        if [[ "$mode" == nonblock ]]; then
            perl -e 'use Fcntl qw(:flock); open(my $fh, ">>&", 9) or die $!; exit(flock($fh, LOCK_EX|LOCK_NB) ? 0 : 1);'
        else
            perl -e 'use Fcntl qw(:flock); open(my $fh, ">>&", 9) or die $!; flock($fh, LOCK_EX) or die $!;'
        fi
        return $?
    fi
    printf 'Need flock or perl to take the install lock.\n' >&2
    return 1
}

# A pid symlink is the lock both older installers honor. ln -s fails when
# the path exists, and mkdir fails too. A directory does not stop ln -s:
# that command creates a symlink inside the directory and reports success.
LEGACY_LOCK=""

publish_legacy_lock() {
    local legacy="$1"
    local nested=""
    if [[ -e "$legacy" || -L "$legacy" ]]; then
        return 1
    fi
    if ! ln -s "$$" "$legacy" 2>/dev/null; then
        return 1
    fi
    if [[ -L "$legacy" && "$(readlink "$legacy" 2>/dev/null || true)" == "$$" ]]; then
        LEGACY_LOCK="$legacy"
        return 0
    fi
    nested="$legacy/$$"
    if [[ -d "$legacy" && ! -L "$legacy" && -L "$nested" ]]; then
        rm -f "$nested" || true
    fi
    return 1
}

release_legacy_lock() {
    local legacy="$HOME/Applications/.NGMBridge-install.lock"
    local target=""
    if [[ -z "$LEGACY_LOCK" ]]; then
        return 0
    fi
    if [[ -L "$legacy" ]]; then
        target="$(readlink "$legacy" 2>/dev/null || true)"
        if [[ "$target" == "$$" ]]; then
            rm -f "$legacy" || true
        fi
    fi
    LEGACY_LOCK=""
}

release_flock_only() {
    if [[ "$LOCK_HELD" != 1 ]]; then
        return 0
    fi
    exec 9>&- || true
    LOCK_HELD=0
}

acquire_flock() {
    if [[ "$LOCK_HELD" == 1 ]]; then
        return 0
    fi
    LOCK_FILE="$HOME/Applications/.NGMBridge-install-lock"
    if ! exec 9>>"$LOCK_FILE"; then
        return 1
    fi
    if ! lock_fd nonblock; then
        note_lock_wait
        if ! lock_fd block; then
            exec 9>&- || true
            return 1
        fi
    fi
    LOCK_HELD=1
    return 0
}

acquire_lock() {
    local legacy=""
    local misses=0
    local init_waits=0
    local class=""
    legacy="$HOME/Applications/.NGMBridge-install.lock"
    # Reclaim or publish the legacy lock only while holding flock, so two
    # waiters cannot delete each other's replacement. Drop flock before
    # waiting: an older installer publishes its lock and then blocks here.
    if ! acquire_flock; then
        return 1
    fi
    while true; do
        if [[ -L "$legacy" || -d "$legacy" ]]; then
            legacy_owner_class "$legacy"
            class="$LEGACY_CLASS"
            if [[ "$class" == "alive" ]]; then
                init_waits=0
                release_flock_only
                sleep 0.1
                if ! acquire_flock; then
                    return 1
                fi
                continue
            fi
            if [[ "$class" == "initializing" ]]; then
                init_waits=$((init_waits + 1))
                if [[ "$init_waits" -ge 20 ]]; then
                    printf 'Legacy install lock ownership is indeterminate: %s\n' "$legacy" >&2
                    release_flock_only
                    return 1
                fi
                release_flock_only
                sleep 0.05
                if ! acquire_flock; then
                    return 1
                fi
                continue
            fi
            init_waits=0
            if legacy_snapshot_changed "$legacy"; then
                continue
            fi
            # An older installer reclaims this path without flock. Removing it
            # after the check can delete the lock that installer just took.
            printf 'A previous installer left %s.\n' "$legacy" >&2
            printf 'Stop every NGMBridge installer, remove that path, and run this installer again.\n' >&2
            release_flock_only
            return 1
        fi
        init_waits=0
        if publish_legacy_lock "$legacy"; then
            return 0
        fi
        misses=$((misses + 1))
        if [[ "$misses" -ge 50 ]]; then
            printf 'Could not publish the legacy install lock.\n' >&2
            release_lock
            return 1
        fi
        sleep 0.05
    done
}

require_lock() {
    if [[ "$LOCK_HELD" == 1 ]]; then
        return 0
    fi
    printf 'Lost the install lock.\n' >&2
    exit 1
}

release_lock() {
    release_legacy_lock
    if [[ "$LOCK_HELD" != 1 ]]; then
        LOCK_HELD=0
        return 0
    fi
    exec 9>&- || true
    LOCK_HELD=0
}

# Rename src onto dest. Fail, leaving src in place, when dest exists.
# GNU mv -nT does this. macOS mv has no -T and mv -n still nests into a directory.
RENAMER=""
RENAME_SOURCE=""
RENAME_PARTIAL=""
rename_noreplace() {
    local src="$1"
    local dest="$2"
    local err=""
    local status=0
    if err="$(mv -nT "$src" "$dest" 2>&1)"; then
        # Some GNU mv versions return 0 when -n skips an existing destination.
        # mv -nT and the exclusive helper both name the exact destination, so
        # an entry inside the moved bundle is not a nested rename.
        if [[ -e "$src" || -L "$src" ]]; then
            return 1
        fi
        if [[ ! -e "$dest" && ! -L "$dest" ]]; then
            return 1
        fi
        return 0
    else
        status=$?
    fi
    if [[ ! -e "$src" && ! -L "$src" ]]; then
        return "$status"
    fi
    case "$err" in
        *illegal\ option*|*invalid\ option*|*unrecognized\ option*)
            if ! rename_noreplace_fallback "$src" "$dest"; then
                return 1
            fi
            if [[ -e "$src" || -L "$src" ]]; then
                return 1
            fi
            if [[ ! -e "$dest" && ! -L "$dest" ]]; then
                return 1
            fi
            return 0
            ;;
    esac
    return "$status"
}

c_source_temp() {
    # Only trailing X characters are randomized. A .c suffix after them stays
    # literal on macOS and then blocks the next install in the same directory.
    mktemp "${TMPDIR:-/tmp}/ngmbridge-rename.XXXXXX"
}

exclusive_rename_available() {
    local err=""
    err="$(mv -nT "${TMPDIR:-/tmp}/ngmbridge-absent.$$.a" "${TMPDIR:-/tmp}/ngmbridge-absent.$$.b" 2>&1)" || true
    case "$err" in
        *illegal\ option*|*invalid\ option*|*unrecognized\ option*)
            return 1
            ;;
    esac
    return 0
}

prepare_renamer() {
    local compiler=""
    local source=""
    local out=""
    if [[ -n "$RENAMER" && -x "$RENAMER" ]]; then
        return 0
    fi
    compiler="$(command -v clang || true)"
    if [[ -z "$compiler" ]]; then
        compiler="$(command -v cc || true)"
    fi
    if [[ -z "$compiler" ]]; then
        printf 'Cannot rename exclusively without mv -T or a C compiler.\n' >&2
        return 1
    fi
    out="$(mktemp "${TMPDIR:-/tmp}/ngmbridge-rename.XXXXXX")" || return 1
    RENAME_PARTIAL="$out"
    RENAME_SOURCE="$(c_source_temp)" || { rm -f "$out"; RENAME_PARTIAL=""; return 1; }
    source="$RENAME_SOURCE"
    cat > "$source" <<'EOF'
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#if defined(__APPLE__)
int renamex_np(const char *from, const char *to, unsigned int flags);
#ifndef RENAME_EXCL
#define RENAME_EXCL 0x00000004u
#endif
#else
#ifndef RENAME_NOREPLACE
#define RENAME_NOREPLACE (1u << 0)
#endif
#endif
int main(int argc, char **argv) {
    if (argc != 3) {
        return 2;
    }
#if defined(__APPLE__)
    if (renamex_np(argv[1], argv[2], RENAME_EXCL) != 0) {
#else
    if (renameat2(AT_FDCWD, argv[1], AT_FDCWD, argv[2], RENAME_NOREPLACE) != 0) {
#endif
        fprintf(stderr, "rename: %s\n", strerror(errno));
        return 1;
    }
    return 0;
}
EOF
        # Apple clang treats a suffixless file as a linker input. -x c forces C.
        # RENAMER is set only after the binary is executable. Cleanup must not
        # try to run an unfinished compiler output.
        if ! "$compiler" -x c -O2 -o "$out" "$source"; then
            rm -f "$RENAME_SOURCE" "$out"
            RENAME_SOURCE=""
            RENAME_PARTIAL=""
            return 1
        fi
        rm -f "$RENAME_SOURCE"
        RENAME_SOURCE=""
        if [[ ! -x "$out" ]]; then
            rm -f "$out"
            RENAME_PARTIAL=""
            return 1
        fi
        RENAME_PARTIAL=""
        RENAMER="$out"
        return 0
}

rename_noreplace_fallback() {
    local src="$1"
    local dest="$2"
    prepare_renamer || return 1
    "$RENAMER" "$src" "$dest"
}

# Only directories this installer creates. A name such as
# .NGMBridge-install.backup is user data even when the suffix is six letters.
staging_temp_name() {
    [[ "$1" =~ ^\.NGMBridge-install\.[A-Za-z0-9_]{6}$ ]]
}

incoming_temp_name() {
    [[ "$1" =~ ^\.NGMBridge-install\.incoming\.[A-Za-z0-9_]{6}$ ]]
}

stale_lock_temp_name() {
    [[ "$1" =~ ^\.NGMBridge-install\.lock\.stale\.[0-9]+\.[0-9]+$ ]]
}

# True when every entry is an artifact this installer writes, and there is
# at least one. Empty directories and user files are not installer temps.
# Names are compared exactly. A colon-joined allowlist must not accept the
# compound filename "NGMBridge.app:previous.app".
payload_name_allowed() {
    local base="$1"
    local rest="$2"
    local item=""
    while [[ -n "$rest" ]]; do
        item="${rest%%:*}"
        if [[ "$item" == "$base" ]]; then
            return 0
        fi
        if [[ "$rest" == "$item" ]]; then
            return 1
        fi
        rest="${rest#*:}"
    done
    return 1
}

installer_payload_only() {
    local dir="$1"
    local allowed="$2"
    local entry=""
    local base=""
    local any=0
    local nullglob_state=""
    nullglob_state="$(shopt -p nullglob)"
    shopt -s nullglob dotglob
    for entry in "$dir"/*; do
        any=1
        base="${entry##*/}"
        if ! payload_name_allowed "$base" "$allowed"; then
            shopt -u dotglob
            eval "$nullglob_state"
            return 1
        fi
    done
    shopt -u dotglob
    eval "$nullglob_state"
    [[ "$any" == 1 ]]
}

# A killed installer can leave the only copy of the previous app in staging.
# Restore that copy, then remove only directories this installer created.
recover_orphaned_backup() {
    local dir=""
    local base=""
    local previous=""
    local verified=0
    local chosen=""
    local -a restore_dirs
    restore_dirs=()
    shopt -s nullglob
    for dir in "$HOME/Applications"/.NGMBridge-install.*; do
        # A symlink can point at a directory outside Applications. Never follow it.
        if [[ -L "$dir" || ! -d "$dir" ]]; then
            continue
        fi
        base="${dir##*/}"
        verified=0
        if [[ -f "$dir/.ngmbridge-installer" && ! -L "$dir/.ngmbridge-installer" ]]; then
            if incoming_temp_name "$base" && installer_payload_only "$dir" "NGMBridge.app:.ngmbridge-installer"; then
                rm -rf "$dir" || true
                continue
            fi
            if stale_lock_temp_name "$base" && installer_payload_only "$dir" "pid:started:.ngmbridge-installer"; then
                rm -rf "$dir" || true
                continue
            fi
            if staging_temp_name "$base" && installer_payload_only "$dir" "NGMBridge.app:previous.app:.ngmbridge-installer"; then
                verified=1
            fi
        fi
        previous="$dir/previous.app"
        if [[ "$verified" == 1 && ( -e "$previous" || -L "$previous" ) ]]; then
            if [[ ! -e "$DEST" && ! -L "$DEST" ]]; then
                restore_dirs[${#restore_dirs[@]}]="$dir"
            fi
            continue
        fi
        if [[ "$verified" == 1 && ! -e "$previous" && ! -L "$previous" ]]; then
            rm -rf "$dir" || true
        fi
    done
    if [[ "${#restore_dirs[@]}" -gt 1 ]]; then
        printf 'Multiple previous installations were found. Recovery cannot tell which is newer:\n' >&2
        for chosen in "${restore_dirs[@]}"; do
            printf '%s\n' "$chosen/previous.app" >&2
        done
        shopt -u nullglob
        return 0
    fi
    if [[ "${#restore_dirs[@]}" -eq 1 ]]; then
        chosen="${restore_dirs[0]}"
        previous="$chosen/previous.app"
        if ! rename_noreplace "$previous" "$DEST"; then
            printf 'Could not restore the previous installation at %s.\n' "$previous" >&2
            printf 'The destination is occupied: %s\n' "$DEST" >&2
            shopt -u nullglob
            return 1
        fi
        printf 'Restored an interrupted installation to: %s\n' "$DEST" >&2
        if [[ ! -e "$previous" && ! -L "$previous" ]]; then
            rm -rf "$chosen" || true
        fi
    fi
    shopt -u nullglob
}

# The flag check does not show that this volume accepts the rename. Prove it
# with disposable directories next to the installed app before moving that app.
prove_exclusive_rename() {
    local src=""
    local dest=""
    src="$(mktemp -d "$HOME/Applications/.NGMBridge-rename-probe.XXXXXX")" || return 1
    dest="$HOME/Applications/.NGMBridge-rename-probe-dst.$$"
    if [[ -e "$dest" || -L "$dest" ]]; then
        rm -rf "$src"
        return 1
    fi
    printf 'probe\n' > "$src/marker"
    if rename_noreplace "$src" "$dest"; then
        rm -rf "$dest"
        return 0
    fi
    rm -rf "$src" "$dest"
    printf 'Exclusive rename failed on %s.\n' "$HOME/Applications" >&2
    return 1
}

# Publish src at dest. mv treats an existing directory as a container, nests
# the bundle inside it, and exits 0. macOS mv has no -T, and mv -n still
# nests when the leaf name is free.
move_into_place() {
    local src="$1"
    local dest="$2"
    local rename_status=0
    INCOMING_DIR="$(mktemp -d "$HOME/Applications/.NGMBridge-install.incoming.XXXXXX")" || return $?
    : > "$INCOMING_DIR/.ngmbridge-installer" || return $?
    INCOMING="$INCOMING_DIR/NGMBridge.app"
    mv "$src" "$INCOMING" || return $?
    if [[ -e "$dest" || -L "$dest" ]]; then
        mv "$INCOMING" "$src" || true
        printf 'Destination already exists: %s\n' "$dest" >&2
        return 1
    fi
    rename_status=0
    rename_noreplace "$INCOMING" "$dest" || rename_status=$?
    if [[ "$rename_status" -ne 0 ]]; then
        printf 'Destination already exists: %s\n' "$dest" >&2
        return "$rename_status"
    fi
    # mv -n can also exit 0 on macOS while leaving the source in place when
    # the destination already contains this leaf. That leaf is not ours.
    if [[ -e "$INCOMING" || -L "$INCOMING" ]]; then
        printf 'Destination already exists: %s\n' "$dest" >&2
        return 1
    fi
    if [[ ! -e "$dest" && ! -L "$dest" ]]; then
        printf 'Failed to move the new app into place: %s\n' "$dest" >&2
        return 1
    fi
    if [[ ! -d "$dest/Contents" ]]; then
        printf 'Installed bundle is incomplete: %s\n' "$dest" >&2
        return 1
    fi
    return 0
}

restore_previous() {
    local displaced=""
    local attempt=0
    if [[ -e "$DEST" || -L "$DEST" ]]; then
        while [[ "$attempt" -lt 20 ]]; do
            displaced="$HOME/Applications/.NGMBridge-displaced.$$.$RANDOM"
            if [[ ! -e "$displaced" && ! -L "$displaced" ]]; then
                break
            fi
            displaced=""
            attempt=$((attempt + 1))
        done
        if [[ -z "$displaced" ]]; then
            return 1
        fi
        mv "$DEST" "$displaced" || return 1
        if [[ -e "$DEST" || -L "$DEST" || ( ! -e "$displaced" && ! -L "$displaced" ) ]]; then
            return 1
        fi
        printf 'Unexpected destination retained at: %s\n' "$displaced" >&2
    fi
    if ! rename_noreplace "$STAGING/previous.app" "$DEST"; then
        return 1
    fi
    if [[ ! -e "$DEST" && ! -L "$DEST" ]]; then
        return 1
    fi
    return 0
}

should_remove_staging() {
    if [[ -z "$STAGING" ]]; then
        return 1
    fi
    case "$STAGING" in
        "$HOME/Applications/.NGMBridge-install."*)
            ;;
        *)
            return 1
            ;;
    esac
    if [[ "$INSTALLED" == 1 ]]; then
        return 0
    fi
    if [[ -e "$STAGING/previous.app" || -L "$STAGING/previous.app" ]]; then
        return 1
    fi
    return 0
}

remove_incoming() {
    if [[ -z "$INCOMING_DIR" ]]; then
        return 0
    fi
    case "$INCOMING_DIR" in
        "$HOME/Applications/.NGMBridge-install.incoming."*)
            rm -rf "$INCOMING_DIR" || true
            ;;
    esac
    INCOMING_DIR=""
    INCOMING=""
}

# set +e is required: a failing cleanup command would otherwise skip the
# unlock. Safe to run again; the second call does not move the app twice.
cleanup() {
    status=$?
    # A signal here used to re-enter cleanup and exit before rollback and
    # lock release. Ignore those signals until this call finishes.
    trap '' HUP INT TERM
    if [[ "$CLEANED" == 1 ]]; then
        return "$status"
    fi
    CLEANED=1
    set +e
    if [[ "$INSTALLED" == 0 && -n "$STAGING" ]] && [[ -e "$STAGING/previous.app" || -L "$STAGING/previous.app" ]]; then
        if ! restore_previous; then
            printf 'Previous installation retained at: %s\n' "$STAGING/previous.app" >&2
        fi
    fi
    remove_incoming
    if should_remove_staging; then
        rm -rf "$STAGING" || true
    fi
    if [[ -n "$RENAME_SOURCE" ]]; then
        rm -f "$RENAME_SOURCE" || true
        RENAME_SOURCE=""
    fi
    if [[ -n "$RENAME_PARTIAL" ]]; then
        rm -f "$RENAME_PARTIAL" || true
        RENAME_PARTIAL=""
    fi
    if [[ -n "$RENAMER" ]]; then
        rm -f "$RENAMER" || true
        RENAMER=""
    fi
    release_lock
    return "$status"
}

handle_signal() {
    trap - EXIT INT TERM HUP
    cleanup
    exit "$1"
}

mkdir -p "$HOME/Applications"
trap 'handle_signal 129' HUP
trap 'handle_signal 130' INT
trap 'handle_signal 143' TERM
trap cleanup EXIT
acquire_lock || exit $?
require_lock
recover_orphaned_backup || exit $?
require_lock
APP="$(bash "$ROOT/Scripts/build-app.sh")"
require_lock
# Compile before moving the installed app. An interrupt during compilation
# must not roll back through an unfinished helper.
if ! exclusive_rename_available; then
    prepare_renamer || exit $?
fi
prove_exclusive_rename || exit $?
require_lock
# Finish copying before removing a working installation. Keep staging on the
# destination filesystem so the final move does not copy the bundle again.
STAGING="$(mktemp -d "$HOME/Applications/.NGMBridge-install.XXXXXX")"
: > "$STAGING/.ngmbridge-installer"
cp -R "$APP" "$STAGING/NGMBridge.app"
require_lock
if [[ -e "$DEST" || -L "$DEST" ]]; then
    mv "$DEST" "$STAGING/previous.app"
fi
require_lock
if move_into_place "$STAGING/NGMBridge.app" "$DEST"; then
    INSTALLED=1
else
    exit $?
fi
open "$DEST"
echo "Installed: $DEST"
