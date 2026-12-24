# shellcheck shell=bash
# ============================================================================
#  SECTION 8 — Password & PAM policy
# ============================================================================
# Password quality (pwquality), lockout (faillock) and password aging.
sec_08_pam() {
	should_run 8 || return 0
	section 8 "Password quality + account lockout"

	# 8a pwquality, per NIST SP 800-63B: length matters, composition rules and forced
	# periodic changes do not (they lead to predictable passwords). Credits and
	# minclass are set to 0 so an older run's composition rules are lifted too.
	local pq="/etc/security/pwquality.conf" kv
	local -a pq_settings=(minlen=15 ucredit=0 lcredit=0 dcredit=0 ocredit=0 minclass=0
		dictcheck=1 usercheck=1 gecoscheck=1 retry=3 "badwords=admin root password")
	backup_file "$pq" || return 0
	for kv in "${pq_settings[@]}"; do
		set_conf_key "$pq" "${kv%%=*}" "${kv#*=}" || true
	done
	if ((! DRY_RUN)); then
		if grep -qE '^minlen = 15$' "$pq" && grep -qE '^minclass = 0$' "$pq"; then
			ok "Applied pwquality policy in $pq (at least 15 characters, no composition rules)"
		else
			warn "pwquality policy could not be fully applied to $pq"
			add_action_item 8 HIGH "PWQUALITY_NOT_APPLIED" "Set minlen = 15 and minclass = 0 in $pq"
		fi
	fi

	# 8b faillock
	local fl="/etc/security/faillock.conf"
	if [[ -f "$fl" ]]; then
		backup_file "$fl" || return 0
		set_conf_key "$fl" deny 5 || true
		set_conf_key "$fl" unlock_time 900 || true
		if ((! DRY_RUN)); then
			# even_deny_root is a bare flag; uncomment it or append it
			if ! grep -qE '^[[:space:]]*even_deny_root[[:space:]]*$' "$fl"; then
				if grep -qE '^[[:space:]]*#[[:space:]]*even_deny_root[[:space:]]*$' "$fl"; then
					sed -E -i 's|^[[:space:]]*#[[:space:]]*even_deny_root[[:space:]]*$|even_deny_root|' "$fl"
				else
					echo 'even_deny_root' >>"$fl"
				fi
			fi
			ok "Applied faillock policy in $fl (deny=5, unlock_time=900, even_deny_root)"
		fi
	else
		warn "$fl not found — faillock policy not applied."
	fi

	# No forced password expiry (NIST SP 800-63B): login.defs and account ageing are
	# left as Fedora ships them.
	_no_empty_passwords
	_sudo_defaults
}

# _no_empty_passwords - 8c: PAM refuses accounts with an empty password. Fedora's
# authselect profiles pass nullok to pam_unix by default, so an account whose
# password field is empty logs in with no password at all; the without-nullok
# feature removes it. Skipped when an account has an empty password today, since
# turning it on would lock that account out instead of protecting it.
_no_empty_passwords() {
	cmd_exists authselect || return 0
	local current empty
	if ! current="$(authselect current 2>/dev/null)"; then
		add_action_item 8 LOW "PAM_NOT_AUTHSELECT" \
			"PAM is not managed by authselect, so empty passwords were not refused. Remove 'nullok' from the pam_unix lines in /etc/pam.d/system-auth and password-auth by hand."
		return 0
	fi
	if grep -q 'without-nullok' <<<"$current"; then
		ok "PAM already refuses empty passwords (authselect without-nullok)"
		return 0
	fi
	empty="$(awk -F: '$2 == "" {print $1}' /etc/shadow 2>/dev/null | paste -sd, -)"
	if [[ -n "$empty" ]]; then
		warn "Account(s) with an empty password: $empty. Empty passwords stay allowed so they are not locked out."
		add_action_item 8 HIGH "EMPTY_PASSWORD_ACCOUNTS" \
			"Account(s) $empty have no password. Set one (sudo passwd NAME) or lock the account (sudo passwd -l NAME), then re-run section 8 to refuse empty passwords."
		return 0
	fi
	if ((DRY_RUN)); then
		info "Would run: authselect enable-feature without-nullok"
	elif run "authselect enable-feature without-nullok"; then
		record_change AUTHSELECT_FEATURE without-nullok
		ok "PAM refuses empty passwords (authselect without-nullok; --rollback turns it off)"
	else
		warn "authselect could not enable without-nullok; empty passwords are still accepted."
		add_action_item 8 MEDIUM "NULLOK_NOT_REMOVED" \
			"Refuse empty passwords by hand: sudo authselect enable-feature without-nullok (undo: sudo authselect disable-feature without-nullok)"
	fi
}

# _sudo_defaults - 8b: commands run with sudo get their own pseudo-terminal, so a
# program started that way can't push keystrokes back into your shell after sudo
# returns. Recent sudo does this by default; the drop-in makes sure of it. The file
# is checked with visudo before it is put in place, since a broken sudoers file
# locks everyone out of sudo.
_sudo_defaults() {
	local f=/etc/sudoers.d/fedora-harden tmp
	[[ -d /etc/sudoers.d ]] && cmd_exists visudo || return 0
	if ((DRY_RUN)); then
		info "Would write $f (Defaults use_pty)"
		return 0
	fi
	# A full or read-only /tmp must not abort the run: skip the drop-in instead.
	if ! tmp="$(mktemp 2>/dev/null)"; then
		warn "Could not create a temporary file; leaving sudo unchanged."
		return 0
	fi
	register_tmp "$tmp"
	if ! printf '%s\n' "# Written by fedora-harden.sh (section 8b). Remove with --rollback." "Defaults use_pty" 2>/dev/null >"$tmp"; then
		warn "Could not write a temporary file (disk full?); leaving sudo unchanged."
		return 0
	fi
	if ! visudo -cqf "$tmp" >/dev/null 2>&1; then
		warn "The sudo drop-in did not pass visudo; leaving sudo unchanged."
		return 0
	fi
	backup_file "$f" || return 0
	if install -m 0440 -o root -g root "$tmp" "$f" 2>/dev/null; then
		ok "sudo runs commands in their own pseudo-terminal: $f"
	else
		warn "Could not install $f; sudo is unchanged."
	fi
	return 0
}
