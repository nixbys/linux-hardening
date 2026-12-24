#!/usr/bin/env bash
# tests/update-test.sh - --update and the routine's release notice; runs INSIDE the
# quick image as root, with the repository mounted read-only at /opt/fedora-hardening.
#
# Builds a throwaway upstream from the current tree with releases v1.0.0 (no key),
# v1.1.0 and v1.2.0 (signed by a test key listed in release-signers) and v1.3.0
# (signed by another key), then checks that --update:
#   - refuses on a version that lists no key, a user-owned clone and local changes
#   - moves v1.1.0 -> v1.2.0 after checking the signature, and says up to date after
#   - refuses v1.3.0 (unknown key) and leaves the clone where it was
#   - never downgrades
# and that the routine notes a new release once.
set -uo pipefail
SRC=/opt/fedora-hardening
W="$(mktemp -d)"
UP="$W/upstream" DIR=/usr/local/lib/linux-hardening
fail=0
pass() { echo "ok:   $*"; }
bad() {
    echo "FAIL: $*"
    fail=1
}
g() { git -c user.name=test -c user.email=test@example.invalid -c init.defaultBranch=main "$@"; }

ssh-keygen -q -t ed25519 -N '' -f "$W/key" -C test
ssh-keygen -q -t ed25519 -N '' -f "$W/other" -C other
mkdir -p "$UP"
cp -a "$SRC"/. "$UP"/
rm -rf "$UP/.git"
chown -R 0:0 "$UP" # CI checks out as another user; git refuses a repo it doesn't own
# Only the test keys count here: keep release-signers' comments, drop the real keys.
sed -i '/^[^#]/d' "$UP/release-signers"
g -C "$UP" init -q
release() { # release <version> <signing key or ""> [signers line]
    sed -i "s/^FH_VERSION=.*/FH_VERSION=\"$1\"/" "$UP/core/01-globals.sh"
    [[ -n "${3:-}" ]] && printf '%s\n' "$3" >>"$UP/release-signers"
    g -C "$UP" add -A && g -C "$UP" commit -q -m "v$1"
    if [[ -n "$2" ]]; then
        g -C "$UP" -c gpg.format=ssh -c user.signingkey="$2" tag -s "v$1" -m "v$1"
    else
        g -C "$UP" tag -a "v$1" -m "v$1"
    fi
}
release 1.0.0 ""
release 1.1.0 "$W/key" "releases $(cut -d' ' -f1,2 "$W/key.pub")"
install_at() { # install_at <tag>: a fresh root-owned clone at that tag
    rm -rf "$DIR"
    git clone -q "$UP" "$DIR" && git -C "$DIR" -c advice.detachedHead=false checkout -q "$1"
}
upd() { "$DIR/fedora-harden.sh" --update >"$W/out" 2>&1; }
at() { git -C "$DIR" describe --tags --exact-match 2>/dev/null; }

# No key in the installed version: refuse.
release 1.2.0 "$W/key"
install_at v1.0.0
if ! upd && grep -q "no release signing key" "$W/out" && [[ "$(at)" == v1.0.0 ]]; then
    pass "refuses when the installed version lists no key"
else bad "no-key install: $(tail -n 2 "$W/out")"; fi

# Signed by a listed key: update, then up to date.
install_at v1.1.0
if upd && [[ "$(at)" == v1.2.0 ]] && grep -q "Updated v1.1.0 -> v1.2.0" "$W/out"; then
    pass "updates v1.1.0 -> v1.2.0 after checking the signature"
else bad "signed update: at $(at): $(tail -n 3 "$W/out")"; fi
if upd && grep -q "Up to date (v1.2.0)" "$W/out"; then pass "then says up to date"; else bad "second run: $(tail -n 2 "$W/out")"; fi

# Signed by a key that isn't listed: refuse, nothing changes.
release 1.3.0 "$W/other"
if ! upd && grep -q "not signed by a key" "$W/out" && [[ "$(at)" == v1.2.0 ]]; then
    pass "refuses a tag signed by an unknown key and stays put"
else bad "unknown key: at $(at): $(tail -n 2 "$W/out")"; fi
g -C "$UP" tag -d v1.3.0 >/dev/null

# Local changes, user-owned clone: refuse.
echo "# local" >>"$DIR/README.md"
if ! upd && grep -q "local changes" "$W/out"; then pass "refuses with local changes"; else bad "local changes: $(tail -n 2 "$W/out")"; fi
git -C "$DIR" checkout -q -- README.md
chown -R 1000:1000 "$DIR"
if ! upd && grep -q "not owned by root" "$W/out"; then pass "refuses a clone not owned by root"; else bad "user-owned: $(tail -n 2 "$W/out")"; fi
chown -R 0:0 "$DIR"

# Never a downgrade: upstream only has older tags than the installed version.
sed -i 's/^FH_VERSION=.*/FH_VERSION="9.0.0"/' "$DIR/core/01-globals.sh"
git -C "$DIR" -c user.name=t -c user.email=t@example.invalid commit -qam "local 9.0.0"
if upd && grep -q "Up to date (v9.0.0)" "$W/out"; then pass "never downgrades"; else bad "downgrade: $(tail -n 2 "$W/out")"; fi

# Routine: a newer release is noted once.
install_at v1.1.0
mkdir -p /var/lib/fedora-harden
rm -f /var/lib/fedora-harden/release-notified
bash "$SRC/libexec/fedora-harden-routine" version-check
first="$(cat /var/lib/fedora-harden/release-notified 2>/dev/null)"
touch -d '2000-01-01' /var/lib/fedora-harden/release-notified
bash "$SRC/libexec/fedora-harden-routine" version-check
if [[ "$first" == v1.2.0 && "$(stat -c %Y /var/lib/fedora-harden/release-notified)" -lt 1000000000 ]]; then
    pass "routine notes v1.2.0 once"
else bad "routine: noted '$first'"; fi

rm -rf "$W" "$DIR"
exit "$fail"
