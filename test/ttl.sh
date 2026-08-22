#!/bin/sh
# Verifies the detached auto-clear actually fires after the parent shell exits.
# Split out from e2e.sh because it has to spend real wall-clock time waiting.
set -u
G=$(cd "$(dirname "$0")/.." && pwd)/gsync
T="${GSYNC_TEST_DIR:-${TMPDIR:-/tmp}/gsync-ttl}"
rm -rf "$T"; mkdir -p "$T"

git init --bare -q "$T/remote.git"
mkdir -p "$T/home/a/.config/gsync"
age-keygen -o "$T/home/a/.config/gsync/key.age" 2>/dev/null; chmod 600 "$T/home/a/.config/gsync/key.age"
mkdir -p "$T/seed"; cd "$T/seed"; git init -q -b master
printf '# r\n%s\n' "$(age-keygen -y "$T/home/a/.config/gsync/key.age")" > recipients.txt
git add -A; git -c user.email=t@t -c user.name=t commit -qm init; git push -q "$T/remote.git" master
mkdir -p "$T/src"; echo payload > "$T/src/f.txt"

as() { env GSYNC_CONFIG=/nonexistent GSYNC_BRANCH=scratch GSYNC_REMOTE="$T/remote.git" \
           GSYNC_IDENTITY="$T/home/a/.config/gsync/key.age" \
           GSYNC_CACHE="$T/home/a/.cache/gsync/repo" "$G" "$@"; }
sha() { git --git-dir="$T/remote.git" rev-parse --verify -q refs/heads/scratch || true; }

# Run the push in a subshell that exits immediately, so the reaper is orphaned
# exactly the way it would be if the user closed their terminal.
( as push --ttl 3s "$T/src" >/dev/null 2>&1 )
[ -n "$(sha)" ] && echo "  ok   slot populated right after push" || echo "  FAIL slot empty after push"

i=0
while [ $i -lt 20 ]; do
    [ -z "$(sha)" ] && break
    sleep 1; i=$((i + 1))
done

if [ -z "$(sha)" ]; then
    echo "  ok   detached reaper cleared the slot after ~${i}s (ttl was 3s)"
    exit 0
else
    echo "  FAIL slot still populated after ${i}s; the detached reaper never ran"
    exit 1
fi
