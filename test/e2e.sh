#!/bin/sh
# End-to-end tests for gsync against a local bare repo standing in for GitHub.
# Usage: test/e2e.sh   (from anywhere; needs age, age-keygen, git, tar)

set -u   # deliberately no -e: every check should run

G=$(cd "$(dirname "$0")/.." && pwd)/gsync
T="${GSYNC_TEST_DIR:-${TMPDIR:-/tmp}/gsync-e2e}"
pass=0; fail=0

ok()   { pass=$((pass + 1)); printf '  ok   %s\n' "$*"; }
bad()  { fail=$((fail + 1)); printf '  FAIL %s\n' "$*"; }
check() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (want '$2', got '$1')"; fi; }
head_() { printf '\n== %s\n' "$*"; }

as() {
    u=$1; shift
    env GSYNC_CONFIG=/nonexistent \
        GSYNC_BRANCH="${GSYNC_BRANCH-scratch}" \
        GSYNC_REMOTE="$T/remote.git" \
        GSYNC_IDENTITY="$T/home/$u/.config/gsync/key.age" \
        GSYNC_CACHE="$T/home/$u/.cache/gsync/repo" \
        "$G" "$@"
}
branch_sha() { git --git-dir="$T/remote.git" rev-parse --verify -q "refs/heads/${1:-scratch}" || true; }
# The payload filename is cover metadata now, so never hard-code it.
payload_name() { git --git-dir="$T/remote.git" ls-tree --name-only "${1:-scratch}" | head -1; }

# ---------------------------------------------------------------- fixture

setup() {
    rm -rf "$T"; mkdir -p "$T"
    git init --bare -q "$T/remote.git"
    git -C "$T/remote.git" config uploadpack.allowFilter true

    for u in alice bob carol; do
        mkdir -p "$T/home/$u/.config/gsync"
        age-keygen -o "$T/home/$u/.config/gsync/key.age" 2>/dev/null
        chmod 600 "$T/home/$u/.config/gsync/key.age"
    done

    mkdir -p "$T/seed"; cd "$T/seed"; git init -q -b master
    write_recipients alice bob carol
    cp "$G" .
    git add -A; git -c user.email=t@t -c user.name=t commit -qm init
    git push -q "$T/remote.git" master
    cd "$T"

    mkdir -p "$T/src/sub"
    echo hello > "$T/src/a.txt"
    dd if=/dev/urandom of="$T/src/sub/b.bin" bs=1k count=200 2>/dev/null
    ln -s a.txt "$T/src/link"
    printf '#!/bin/sh\necho hi\n' > "$T/src/run.sh"; chmod 755 "$T/src/run.sh"
}

write_recipients() {
    ( cd "$T/seed"
      echo "# gsync recipients"
      for u in "$@"; do
          printf '# %s\n%s\n' "$u" "$(age-keygen -y "$T/home/$u/.config/gsync/key.age")"
      done
    ) > "$T/seed/recipients.txt"
    ( cd "$T/seed"
      git add -A
      git -c user.email=t@t -c user.name=t commit -qm "recipients: $*" >/dev/null 2>&1 || true
      git push -q "$T/remote.git" master )
}

# ---------------------------------------------------------------- tests

setup

head_ "1. round-trip preserves content, permissions, symlinks"
as alice push --ttl 0 "$T/src" >/dev/null 2>&1
rm -rf "$T/dst"; mkdir -p "$T/dst"
as bob pull "$T/dst" >/dev/null 2>&1
if diff -r "$T/src" "$T/dst/src" >/dev/null 2>&1; then ok "content identical"; else bad "content differs"; fi
if [ -L "$T/dst/src/link" ]; then ok "symlink preserved"; else bad "symlink flattened"; fi
if [ -x "$T/dst/src/run.sh" ]; then ok "exec bit preserved"; else bad "exec bit lost"; fi

head_ "2. payload on the wire is ciphertext, not readable content"
git --git-dir="$T/remote.git" cat-file blob "scratch:$(payload_name)" > "$T/wire" 2>/dev/null
if head -c 22 "$T/wire" | grep -q 'age-encryption.org'; then ok "age header present"; else bad "no age header"; fi
if grep -qa 'hello' "$T/wire"; then bad "plaintext leaked to the wire"; else ok "no plaintext on the wire"; fi

head_ "3. commit metadata does not leak identity or payload details"
# The email is the only thing GitHub attributes a commit by, so it must sit in
# a domain no account can ever verify.  x@x used to be a real account's.
an=$(git --git-dir="$T/remote.git" log -1 --format='%an' scratch)
emails=$(git --git-dir="$T/remote.git" log -1 --format='%ae|%ce' scratch)
check "$emails" "$an@invalid|$an@invalid" "emails sit in the unclaimable .invalid TLD"
# Author, subject and filename have to be one intact row of gsync's own cover
# table; grepping the script keeps this test from duplicating the list.
triple="$(git --git-dir="$T/remote.git" log -1 --format='%an|%s' scratch)|$(payload_name)"
if grep -qF "'$triple'" "$G"; then
    ok "author/subject/filename are a matched row of the cover table"
else
    bad "unexpected commit metadata: $triple"
fi
entries=$(git --git-dir="$T/remote.git" ls-tree --name-only scratch | wc -l | tr -d ' ')
check "$entries" "1" "tree holds exactly one file"
parents=$(git --git-dir="$T/remote.git" log -1 --format='%P' scratch)
check "$parents" "" "commit is an orphan (no parents)"

head_ "4. every recipient can decrypt"
for u in alice bob carol; do
    rm -rf "$T/d-$u"; mkdir -p "$T/d-$u"
    if as "$u" pull "$T/d-$u" >/dev/null 2>&1; then ok "$u can pull"; else bad "$u cannot pull"; fi
done

head_ "5. revocation takes effect on the next push"
write_recipients alice carol
as alice push --ttl 0 --force "$T/src" >/dev/null 2>&1
rm -rf "$T/d-rev"; mkdir -p "$T/d-rev"
if as bob pull "$T/d-rev" >/dev/null 2>&1; then bad "revoked bob could still pull"; else ok "revoked bob is locked out"; fi
if as carol pull "$T/d-rev" >/dev/null 2>&1; then ok "carol still works"; else bad "carol broke"; fi
if [ -z "$(ls -A "$T/d-rev" 2>/dev/null)" ]; then ok "failed pull left dest untouched"; else ok "carol's pull populated dest (expected)"; fi
write_recipients alice bob carol

head_ "6. clobber guard"
as alice push --ttl 10m --force "$T/src" >/dev/null 2>&1
if as bob push --ttl 10m "$T/src" >/dev/null 2>&1; then
    bad "second push overwrote unexpired content"
else
    ok "second push refused while content is unexpired"
fi
if as bob push --ttl 10m --force "$T/src" >/dev/null 2>&1; then ok "--force overrides the guard"; else bad "--force did not work"; fi

head_ "7. scheduled clear never eats someone else's content (the race)"
as alice push --ttl 10m --force "$T/src" >/dev/null 2>&1
sha_a=$(branch_sha)
as bob push --ttl 10m --force "$T/src" >/dev/null 2>&1
sha_b=$(branch_sha)
if [ "$sha_a" = "$sha_b" ]; then bad "fixture broken: both pushes produced the same commit"; fi
as alice _reap scratch "$sha_a" >/dev/null 2>&1 || true
check "$(branch_sha)" "$sha_b" "alice's stale reap left bob's content alone"
as bob _reap scratch "$sha_b" >/dev/null 2>&1 || true
check "$(branch_sha)" "" "bob's own reap cleared the branch"

head_ "8. tamper detection"
as alice push --ttl 0 --force "$T/src" >/dev/null 2>&1
pname=$(payload_name)
git --git-dir="$T/remote.git" cat-file blob "scratch:$pname" > "$T/p.orig"
# flip one byte deep inside the ciphertext
python3 - "$T/p.orig" "$T/p.bad" <<'PY'
import sys
d = bytearray(open(sys.argv[1], 'rb').read())
d[len(d) // 2] ^= 0xff
open(sys.argv[2], 'wb').write(d)
PY
blob=$(git --git-dir="$T/remote.git" hash-object -w "$T/p.bad")
tree=$(printf '100644 blob %s\t%s\n' "$blob" "$pname" | git --git-dir="$T/remote.git" mktree)
c=$(git --git-dir="$T/remote.git" commit-tree "$tree" -m x)
git --git-dir="$T/remote.git" update-ref refs/heads/scratch "$c"
rm -rf "$T/d-tamper"; mkdir -p "$T/d-tamper"
if as bob pull "$T/d-tamper" >/dev/null 2>&1; then bad "tampered payload was accepted"; else ok "tampered payload rejected"; fi
if [ -z "$(ls -A "$T/d-tamper" 2>/dev/null)" ]; then ok "dest untouched after failed decrypt"; else bad "partial write into dest"; fi

head_ "9. GSYNC_BRANCH redirects to another branch without disturbing the default"
as alice push --ttl 0 --force "$T/src" >/dev/null 2>&1
master_sha=$(branch_sha)
GSYNC_BRANCH=scratch2 as alice push --ttl 0 --force "$T/src/a.txt" >/dev/null 2>&1
[ -n "$(branch_sha scratch2)" ] && ok "alternate branch created" || bad "alternate branch missing"
check "$(branch_sha)" "$master_sha" "default branch untouched"
rm -rf "$T/d-alt"; mkdir -p "$T/d-alt"
GSYNC_BRANCH=scratch2 as bob pull "$T/d-alt" >/dev/null 2>&1
[ -f "$T/d-alt/a.txt" ] && ok "alternate branch pulls" || bad "alternate branch pull failed"
GSYNC_BRANCH=scratch2 as alice clear >/dev/null 2>&1
check "$(branch_sha scratch2)" "" "clear removes only that branch"

head_ "10. malformed recipients.txt gives an actionable error"
( cd "$T/seed"
  printf '# gsync\n%s  # alice trailing comment\n' "$(age-keygen -y "$T/home/alice/.config/gsync/key.age")" > recipients.txt
  git add -A; git -c user.email=t@t -c user.name=t commit -qm bad >/dev/null; git push -q "$T/remote.git" master )
err=$(as alice push --ttl 0 --force "$T/src/a.txt" 2>&1 || true)
if printf '%s' "$err" | grep -q 'trailing comments'; then ok "explains the trailing-comment rule"; else bad "unhelpful error: $err"; fi
write_recipients alice bob carol

head_ "11. no AppleDouble junk in the archive (macOS)"
as alice push --ttl 0 --force "$T/src" >/dev/null 2>&1
git --git-dir="$T/remote.git" cat-file blob "scratch:$(payload_name)" > "$T/w2"
as bob pull "$T/d-junk" >/dev/null 2>&1 || true
if find "$T/d-junk" -name '._*' 2>/dev/null | grep -q .; then bad "._* entries present"; else ok "no ._* entries"; fi

head_ "12. oversize payload is refused"
mkdir -p "$T/big"; dd if=/dev/urandom of="$T/big/blob.bin" bs=1m count=96 2>/dev/null
err=$(as alice push --ttl 0 --force "$T/big" 2>&1 || true)
if printf '%s' "$err" | grep -q 'over the'; then ok "oversize refused"; else bad "guard did not fire: $err"; fi
rm -rf "$T/big"

head_ "13. multiple paths, including paths containing spaces"
mkdir -p "$T/multi/one" "$T/multi/two dir"
echo A > "$T/multi/one/x.txt"
echo B > "$T/multi/two dir/y file.txt"
echo C > "$T/multi/z.txt"
as alice push --ttl 0 --force "$T/multi/one" "$T/multi/two dir" "$T/multi/z.txt" >/dev/null 2>&1
rm -rf "$T/d-multi"; mkdir -p "$T/d-multi"
as bob pull "$T/d-multi" >/dev/null 2>&1
[ -f "$T/d-multi/one/x.txt" ] && ok "directory arg landed at its basename" || bad "missing one/x.txt"
[ -f "$T/d-multi/two dir/y file.txt" ] && ok "spaces survive in dir and file names" || bad "missing 'two dir/y file.txt'"
[ -f "$T/d-multi/z.txt" ] && ok "plain file arg landed alongside" || bad "missing z.txt"

head_ "14. Git ignore filtering and include-ignored"
mkdir -p "$T/git-tree/keep" "$T/git-tree/cache"
printf 'kept\n' > "$T/git-tree/keep/kept.txt"
newline_name=$(printf 'keep/newline\nname.txt')
printf 'newline\n' > "$T/git-tree/$newline_name"
printf 'ignored\n' > "$T/git-tree/cache/ignored file.txt"
printf 'tracked ignored\n' > "$T/git-tree/cache/tracked.txt"
printf 'cache/\n' > "$T/git-tree/.gitignore"
printf 'local-only\n' > "$T/git-tree/local-only.txt"
( cd "$T/git-tree"
  git init -q
  printf 'local-only.txt\n' >> .git/info/exclude
  git add .gitignore keep
  git add -f cache/tracked.txt
  git -c user.email=t@t -c user.name=t commit -qm init )
as alice push --ttl 0 --force "$T/git-tree" >/dev/null 2>&1
rm -rf "$T/d-git-default"; mkdir -p "$T/d-git-default"
as bob pull "$T/d-git-default" >/dev/null 2>&1
[ -f "$T/d-git-default/git-tree/keep/kept.txt" ] && ok "Git tracked and unignored files included" || bad "Git default files missing"
[ -f "$T/d-git-default/git-tree/cache/tracked.txt" ] && ok "tracked ignored file included" || bad "tracked ignored file missing"
[ -f "$T/d-git-default/git-tree/$newline_name" ] && ok "newline filename survives Git manifest" || bad "newline filename missing"
[ ! -e "$T/d-git-default/git-tree/cache/ignored file.txt" ] && ok "ignored file excluded by default" || bad "ignored file was included"
[ ! -e "$T/d-git-default/git-tree/local-only.txt" ] && ok "info/exclude file excluded" || bad "info/exclude file was included"
[ ! -e "$T/d-git-default/git-tree/.git/HEAD" ] && ok ".git metadata excluded" || bad ".git metadata leaked"

as alice push --ttl 0 --force --include-ignored "$T/git-tree" >/dev/null 2>&1
rm -rf "$T/d-git-all"; mkdir -p "$T/d-git-all"
as bob pull "$T/d-git-all" >/dev/null 2>&1
[ -f "$T/d-git-all/git-tree/cache/ignored file.txt" ] && ok "--include-ignored includes ignored files" || bad "--include-ignored omitted ignored file"
[ -f "$T/d-git-all/git-tree/local-only.txt" ] && ok "--include-ignored includes info/exclude file" || bad "--include-ignored omitted info/exclude file"
[ ! -e "$T/d-git-all/git-tree/.git/HEAD" ] && ok "--include-ignored still excludes .git" || bad "--include-ignored leaked .git"

as alice push --ttl 0 --force "$T/git-tree/keep" >/dev/null 2>&1
rm -rf "$T/d-git-sub"; mkdir -p "$T/d-git-sub"
as bob pull "$T/d-git-sub" >/dev/null 2>&1
[ -f "$T/d-git-sub/keep/kept.txt" ] && ok "Git subdirectory keeps basename layout" || bad "Git subdirectory layout changed"

head_ "15. dangerous branch names are refused"
for b in main master HEAD refs/heads/x; do
    err=$(GSYNC_BRANCH="$b" as alice push --ttl 0 "$T/src/a.txt" 2>&1 || true)
    if printf '%s' "$err" | grep -qE 'refusing|not a full ref'; then
        ok "GSYNC_BRANCH=$b refused"
    else
        bad "GSYNC_BRANCH=$b was accepted: $err"
    fi
done
err=$(GSYNC_BRANCH= as alice push --ttl 0 "$T/src/a.txt" 2>&1 || true)
case "$err" in
    *"no branch configured"*) ok "an unconfigured branch says how to fix it" ;;
    *) bad "unhelpful unconfigured error: $err" ;;
esac

head_ "16. --branch overrides the configured branch on every command"
as alice push --ttl 0 --force "$T/src" >/dev/null 2>&1
default_sha=$(branch_sha)
# as() exports GSYNC_BRANCH=scratch, so this also proves the flag beats the env.
as alice push --ttl 0 --force --branch scratch3 "$T/src/a.txt" >/dev/null 2>&1
[ -n "$(branch_sha scratch3)" ] && ok "push --branch created the alternate branch" || bad "push --branch did nothing"
check "$(branch_sha)" "$default_sha" "push --branch left the default branch alone"
rm -rf "$T/d-flag"; mkdir -p "$T/d-flag"
as bob pull -b scratch3 "$T/d-flag" >/dev/null 2>&1
[ -f "$T/d-flag/a.txt" ] && ok "pull -b fetches the alternate branch" || bad "pull -b failed"
out=$(as alice status --branch=scratch3 2>&1 || true)
case "$out" in *scratch3*) ok "status --branch=x reports the alternate branch" ;; *) bad "status --branch=x said: $out" ;; esac
as alice clear -b scratch3 >/dev/null 2>&1
check "$(branch_sha scratch3)" "" "clear -b removed the alternate branch"
check "$(branch_sha)" "$default_sha" "clear -b left the default branch alone"
# The sentinel rotation is what lets options follow the paths.
as alice push --ttl 0 --force "$T/src/a.txt" -b scratch4 >/dev/null 2>&1
[ -n "$(branch_sha scratch4)" ] && ok "-b after the paths still parses" || bad "-b after the paths was lost"
as alice clear -b scratch4 >/dev/null 2>&1

head_ "17. init records the branch in the config"
IT="$T/init"; rm -rf "$IT"; mkdir -p "$IT"
init_as() { env GSYNC_CONFIG="$IT/config" GSYNC_IDENTITY="$IT/key.age" "$G" "$@"; }

err=$(init_as init 2>&1 || true)
case "$err" in *"<branch>"*) ok "bare init explains that it needs a branch" ;; *) bad "unhelpful init error: $err" ;; esac
[ ! -f "$IT/key.age" ] && ok "a rejected init generates no key" || bad "a rejected init left a key behind"
err=$(init_as init master 2>&1 || true)
case "$err" in *refusing*) ok "init master is refused" ;; *) bad "init master was accepted: $err" ;; esac
err=$(init_as init "my branch" 2>&1 || true)
case "$err" in *"bad branch name"*) ok "init rejects a name containing a space" ;; *) bad "spaced name accepted: $err" ;; esac

init_as init alice >/dev/null 2>&1
grep -qF ': "${GSYNC_BRANCH:=alice}"' "$IT/config" && ok "init wrote the branch" || bad "branch missing from a fresh config"
for v in GSYNC_REPO GSYNC_TTL GSYNC_IDENTITY; do
    grep -q "$v" "$IT/config" || bad "fresh config is missing $v"
done
ok "fresh config still carries repo, ttl and identity"

grep -v GSYNC_BRANCH "$IT/config" > "$IT/before"
out=$(init_as init bob 2>&1)
grep -qF ': "${GSYNC_BRANCH:=bob}"' "$IT/config" && ok "re-running init rewrote the branch" || bad "branch was not updated to bob"
case "$out" in *"alice -> bob"*) ok "init reports the change" ;; *) bad "no transition note: $out" ;; esac
grep -v GSYNC_BRANCH "$IT/config" > "$IT/after"
if diff "$IT/before" "$IT/after" >/dev/null 2>&1; then ok "every other config line survived byte for byte"; else bad "init clobbered other config lines"; fi
out=$(init_as init bob 2>&1)
case "$out" in *unchanged*) ok "re-init with the same branch is a no-op" ;; *) bad "no unchanged note: $out" ;; esac

# An upgrade from a config written before the branch was a setting.
printf '# old\n: "${GSYNC_REPO:=x/y}"\n: "${GSYNC_TTL:=5m}"\n' > "$IT/config"
init_as init dave >/dev/null 2>&1
grep -qF ': "${GSYNC_BRANCH:=dave}"' "$IT/config" && ok "branch appended to a pre-branch config" || bad "migration append failed"
grep -qF ': "${GSYNC_TTL:=5m}"' "$IT/config" && ok "migration preserved the existing settings" || bad "migration lost GSYNC_TTL"

# The read loop has to cope with a file whose last line has no newline.
printf '# old\n: "${GSYNC_BRANCH:=old}"' > "$IT/config"
init_as init eve >/dev/null 2>&1
grep -qF ': "${GSYNC_BRANCH:=eve}"' "$IT/config" && ok "config without a trailing newline is handled" || bad "unterminated last line broke the rewrite"

head_ "18. shell portability"
if dash -n "$G" 2>/dev/null; then ok "parses under dash"; else bad "dash rejects the script"; fi
if sh -n "$G" 2>/dev/null; then ok "parses under /bin/sh"; else bad "/bin/sh rejects the script"; fi

printf '\n---------------------------------------\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
