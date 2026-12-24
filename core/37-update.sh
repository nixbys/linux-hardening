# shellcheck shell=bash
# ---------- --update: verified update of a root-owned git clone ------------
# The install for updates is a git clone owned by root (README: "Install for
# updates"), so nothing running as a user can change code that root runs. --update
# fetches the release tags, takes the newest vX.Y.Z above this version, checks its
# SSH signature against release-signers of the version already installed (read
# before anything changes), then checks the tag out. It never downgrades, and the
# previous release stays in the clone for going back. Nothing updates on its own:
# the weekly routine only says that a release is out.

update_cmd() {
	local dir="$SCRIPT_DIR" current="v$FH_VERSION" newest signers rc=0
	if ((EUID != 0)); then
		err "--update needs root: sudo $SCRIPT_NAME --update"
		return 1
	fi
	if [[ ! -d "$dir/.git" ]]; then
		err "$dir is not a git clone. Download the new release and check it by hand (README: Download a release), or install for updates (README: Install for updates)."
		return 1
	fi
	if [[ "$(stat -c %u "$dir" "$dir/.git" | sort -u)" != 0 ]]; then
		err "$dir is not owned by root: anything running as its owner could change code that root then runs. Install for updates as the README describes, or update this clone yourself with git."
		return 1
	fi
	if [[ -n "$(git -C "$dir" status --porcelain 2>/dev/null)" ]]; then
		err "$dir has local changes, which --update won't overwrite. See: sudo git -C $dir status"
		return 1
	fi
	signers="$(mktemp)" || return 1
	grep -Ev '^[[:space:]]*(#|$)' "$dir/release-signers" >"$signers" 2>/dev/null || true
	if [[ ! -s "$signers" ]]; then
		rm -f "$signers"
		err "This version lists no release signing key, so an update can't be checked. Download the new release and check it by hand (README: Download a release)."
		return 1
	fi

	info "Fetching the release tags from $(git -C "$dir" remote get-url origin 2>/dev/null)"
	# A tag that moved upstream makes the fetch fail (git won't overwrite a tag).
	if ! git -C "$dir" fetch --quiet --tags origin; then
		rm -f "$signers"
		err "Could not fetch the release tags. Nothing changed."
		return 1
	fi
	newest="$(git -C "$dir" tag --list 'v*' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1)"
	if [[ -z "$newest" || "$(printf '%s\n%s\n' "$current" "$newest" | sort -V | tail -n 1)" == "$current" ]]; then
		rm -f "$signers"
		ok "Up to date ($current)."
		return 0
	fi
	if ! git -C "$dir" -c gpg.format=ssh -c gpg.ssh.allowedSignersFile="$signers" verify-tag "$newest"; then
		rm -f "$signers"
		err "$newest is not signed by a key in release-signers of $current. Nothing changed; report it: https://github.com/nixbys/linux-hardening/security"
		return 1
	fi
	rm -f "$signers"
	git -C "$dir" -c advice.detachedHead=false checkout --quiet "$newest" || rc=$?
	if ((rc)); then
		err "Checking out $newest failed (exit $rc). Back to $current: sudo git -C $dir checkout $current"
		return 1
	fi
	ok "Updated $current -> $newest (signature checked)."
	info "Back to the previous version: sudo git -C $dir checkout $current"
	info "Hardening already applied is unchanged; run the new version to apply what it adds."
	return 0
}
