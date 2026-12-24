#!/usr/bin/env bash
# tests/ssh-key-test.sh - section 7's key save point, in its own systemd container.
#
# Usage: tests/ssh-key-test.sh <full-tier image> <repository root>
#
#   1. testuser has no key (authorized_keys holds only a comment): --yes --only 7 creates one, authorizes it, keeps
#      password logins on and records the save point
#   2. run again without a key login: still on, still pending
#   3. log in with the key over SSH, run again: password logins off, save point gone
#   4. --rollback all removes the key, the save point and the drop-in
set -uo pipefail
IMG="${1:?image}" ROOT="${2:?repository root}" CT="fh-ssh-key-$$" FH=/opt/fedora-hardening
H=/home/testuser KF=/home/testuser/.ssh/fedora-harden-login_ed25519
DROP=/etc/ssh/sshd_config.d/10-hardening.conf PEND=/var/lib/fedora-harden/ssh-key-pending
LOGS="$(mktemp -d)"
fail=0
pass() { echo "ok:   $*"; }
bad() {
    echo "FAIL: $*"
    fail=1
}
x() { podman exec "$CT" "$@" </dev/null; }
run7() { x "$FH/fedora-harden.sh" --yes --user testuser --only 7 >"$LOGS/$1.log" 2>&1; }
pw_off() { x grep -q '^PasswordAuthentication no' "$DROP"; }
trap 'podman rm -f "$CT" >/dev/null 2>&1; rm -rf "$LOGS"' EXIT

podman run -d --systemd=always --name "$CT" --hostname fh-ssh-test -v "$ROOT:$FH:ro,z" "$IMG" >/dev/null || exit 1
for _ in $(seq 1 60); do
    s="$(x systemctl is-system-running 2>/dev/null)"
    [[ "$s" == running || "$s" == degraded ]] && break
    sleep 1
done
x sh -c 'ssh-keygen -A >/dev/null && systemctl start sshd' || bad "sshd did not start"

# 1. no key (an authorized_keys file with only a comment, so its backup path runs too)
x su - testuser -c 'install -d -m 700 ~/.ssh && echo "# keys" >~/.ssh/authorized_keys'
run7 one
if x test -f "$KF" && [[ "$(x stat -c %U "$KF")" == testuser ]] &&
    x grep -qF "$(x cut -d' ' -f2 "$KF.pub")" "$H/.ssh/authorized_keys"; then
    pass "creates a login key owned by testuser and authorizes it"
else bad "no key created: $(tail -n 5 "$LOGS/one.log")"; fi
if ! pw_off && x grep -q 'Password logins stay on' "$DROP" && x test -f "$PEND" &&
    x grep -q '^PermitRootLogin no' "$DROP"; then
    pass "hardens the rest, keeps password logins on, records the save point"
else bad "first run drop-in: $(x cat "$DROP" 2>&1 | head -5)"; fi
if [[ "$(x cut -d' ' -f2 "$PEND")" == "$(x ssh-keygen -lf "$KF.pub" | awk '{print $2}')" ]]; then
    pass "the save point holds the new key's fingerprint"
else bad "save point: $(x cat "$PEND")"; fi
if grep -q "Log in once with the new key" "$LOGS/one.log"; then pass "says how to use the key"; else bad "no follow-up item"; fi

# 2. no key login yet
run7 two
if ! pw_off && x test -f "$PEND"; then pass "without a key login, password logins stay on"; else bad "second run turned passwords off"; fi

# 3. a key login, then the run that turns passwords off
if x su - testuser -c "ssh -i $KF -o BatchMode=yes -o StrictHostKeyChecking=accept-new testuser@localhost true"; then
    pass "the new key logs in"
else bad "key login failed"; fi
run7 three
if pw_off && ! x test -f "$PEND"; then pass "after a key login, password logins go off and the save point is cleared"; else bad "third run: $(grep -i 'key' "$LOGS/three.log" | tail -n 3)"; fi

# 4. rollback
x "$FH/fedora-harden.sh" --yes --rollback all >"$LOGS/rb.log" 2>&1
if ! x test -e "$KF" && ! x test -e "$PEND" && ! x grep -qs 'fedora-harden' "$DROP"; then
    pass "--rollback all removes the key, the save point and the drop-in"
else bad "after rollback: key $(x test -e "$KF" && echo present), pending $(x test -e "$PEND" && echo present)"; fi
exit "$fail"
