# shellcheck shell=bash
# ============================================================================
#  SECTION 7 — SSH hardening
# ============================================================================
# Key-only authentication and a strong cipher suite.
#
# Password logins are only turned off once a key login is known to work. Without a
# key, the section offers to create one for the target user and keeps password
# logins on (a save point, recorded in $SSH_KEY_PENDING). A later run of section 7
# turns them off after the system log shows a login with that key; until then
# nothing can lock the user out, and they can try again as often as needed.
SSH_KEY_PENDING="$FH_STATE/ssh-key-pending" # "<user> <key fingerprint> <epoch>"

# The fingerprint of a public key file.
_ssh_fp() { ssh-keygen -lf "$1" 2>/dev/null | awk '{print $2}'; }

# Create a login key for <user> in <home>/.ssh and authorize it. Prints the key path.
_ssh_make_key() {
	local u="$1" dir="$2/.ssh" kf="$2/.ssh/fedora-harden-login_ed25519" ak="$2/.ssh/authorized_keys"
	if [[ ! -d "$dir" ]]; then
		runuser -u "$u" -- install -d -m 700 "$dir" || return 1 # kept on rollback: it may hold other keys later
	fi
	if [[ ! -f "$kf" ]]; then
		# No passphrase here: the key only opens this same account, whose files it
		# sits in. The instructions ask to add one on the device it is copied to.
		runuser -u "$u" -- ssh-keygen -q -t ed25519 -a 100 -N "" \
			-C "$u@$(hostname -s 2>/dev/null || echo this-machine) login" -f "$kf" </dev/null || return 1
		record_change FILE_CREATE "$kf"
		record_change FILE_CREATE "$kf.pub"
	fi
	if [[ -f "$ak" ]]; then
		backup_file "$ak" >&2 || return 1 # stdout carries only the key path
	else
		record_change FILE_CREATE "$ak"
	fi
	# shellcheck disable=SC2016 # $1 expands in the inner shell
	runuser -u "$u" -- sh -c 'cat >>"$1" && chmod 600 "$1"' _ "$ak" <"$kf.pub" || return 1
	restorecon -R "$dir" 2>/dev/null || true
	printf '%s\n' "$kf"
}

# True when the system log has a login by <user> with the key <fingerprint> since <epoch>.
_ssh_key_login_seen() {
	journalctl --since "@$3" -o cat --no-pager 2>/dev/null | grep -F "Accepted publickey for $1 " | grep -qF "$2"
}

sec_07_ssh() {
	should_run 7 || return 0
	section 7 "SSH hardening"
	# No SSH server, nothing to harden: installing one would add a service to expose.
	if ! pkg_cached openssh-server; then
		info "No SSH server installed — nothing to harden (section 7 skipped)."
		return 0
	fi

	if ! confirm "You are about to harden sshd (key-only logins once a key works, no root login, limited users). Continue?"; then

		info "Skipped SSH hardening."
		return 0
	fi

	# Validate TARGET_USER to prevent shell injection
	if [[ -n "$TARGET_USER" && ! "$TARGET_USER" =~ ^[a-zA-Z0-9._-]+$ ]]; then
		err "Invalid username: $TARGET_USER (must be alphanumeric, dots, dashes, underscores)"
		return 1
	fi

	# Password logins go off only once the account that may log in (TARGET_USER with
	# AllowUsers, otherwise root's keys) has a key that is known to work.
	local key_home="${HOME:-/root}" key_owner="root"
	if [[ -n "$TARGET_USER" ]]; then
		key_home="$(user_home "$TARGET_USER")"
		key_owner="$TARGET_USER"
	fi
	local key_file="${key_home}/.ssh/authorized_keys" keep_passwords=0 pend_user="" pend_fp="" pend_ts=""
	[[ -f "$SSH_KEY_PENDING" ]] && read -r pend_user pend_fp pend_ts <"$SSH_KEY_PENDING"
	# Key types: ssh-ed25519/ssh-rsa/ssh-dss, ecdsa-sha2-*, sk-* (FIDO); optionally after options.
	if ! grep -qE '(^|[[:space:]])(ssh-(ed25519|rsa|dss)|ecdsa-sha2-[a-z0-9]+|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)[[:space:]]+AAAA' \
		"$key_file" 2>/dev/null; then
		keep_passwords=1
		warn "No public SSH key found in $key_file (user: $key_owner)."
		local kf=""
		if [[ "$key_owner" == root ]]; then
			info "Root logins are turned off, so no key is made for root. Name the account that logs in with --user."
		elif ((DRY_RUN)); then
			info "Would create a login key for $key_owner in $key_home/.ssh and keep password logins on until it is used."
		elif confirm "Create an SSH login key for $key_owner now? Password logins stay on until you have logged in with it."; then
			kf="$(_ssh_make_key "$key_owner" "$key_home")" || kf=""
			if [[ -n "$kf" ]]; then
				pend_user="$key_owner" pend_fp="$(_ssh_fp "$kf.pub")" pend_ts="$(date +%s)"
				install -d -m 700 "$FH_STATE" 2>/dev/null || true
				[[ -f "$SSH_KEY_PENDING" ]] || record_change FILE_CREATE "$SSH_KEY_PENDING"
				printf '%s %s %s\n' "$pend_user" "$pend_fp" "$pend_ts" >"$SSH_KEY_PENDING"
				chmod 600 "$SSH_KEY_PENDING" 2>/dev/null || true
				ok "Created $kf and added it to $key_file ($pend_fp)."
			else
				warn "Could not create a login key for $key_owner."
			fi
		fi
		if [[ -n "$kf" ]]; then
			add_action_item 7 HIGH "SSH_KEY_NOT_YET_USED" \
				"Log in once with the new key, then password logins can go: on your other device, while passwords still work, run scp ${key_owner}@this-machine:${kf#"$key_home"/} ~/.ssh/ then ssh-keygen -p -f ~/.ssh/${kf##*/} (adds a passphrase) and ssh -i ~/.ssh/${kf##*/} ${key_owner}@this-machine. Then on this machine delete ${kf} (keep the .pub) and re-run: sudo ./fedora-harden.sh --only 7"
		else
			add_action_item 7 HIGH "SSH_NO_PUBLIC_KEY" \
				"Password logins stay on until ${key_owner} has a key: from your client run ssh-copy-id ${key_owner}@this-machine (or re-run section 7 here and let it create one), then: sudo ./fedora-harden.sh --only 7"
		fi
	elif [[ -n "$pend_fp" && "$pend_user" == "$key_owner" ]]; then
		# The save point: a key this script made is waiting for its first login.
		if _ssh_key_login_seen "$pend_user" "$pend_fp" "$pend_ts"; then
			ok "A login with the new key ($pend_fp) was seen: turning password logins off."
			rm -f "$SSH_KEY_PENDING"
		elif grep -E 'AAAA' "$key_file" 2>/dev/null | grep -qvF "$(cut -d' ' -f2 "$key_home/.ssh/fedora-harden-login_ed25519.pub" 2>/dev/null || echo none)"; then
			# Another key was added since (ssh-copy-id from the user's own device).
			info "Another key is authorized for $key_owner: turning password logins off."
			rm -f "$SSH_KEY_PENDING"
		else
			keep_passwords=1
			warn "No login with the new key ($pend_fp) yet, so password logins stay on."
			add_action_item 7 HIGH "SSH_KEY_NOT_YET_USED" \
				"Log in once with the key from your other device (ssh -i ~/.ssh/fedora-harden-login_ed25519 ${key_owner}@this-machine), then re-run: sudo ./fedora-harden.sh --only 7"
		fi
	fi

	# sshd keeps the FIRST value it reads for each option, and Fedora ships
	# 40-redhat-crypto-policies.conf and 50-redhat.conf (X11Forwarding yes, system
	# crypto policy). The hardening drop-in must therefore sort before them.
	local drop="/etc/ssh/sshd_config.d/10-hardening.conf"
	local legacy_drop="/etc/ssh/sshd_config.d/99-hardening.conf"

	local allow_users_line=""
	[[ -n "$TARGET_USER" ]] && allow_users_line="AllowUsers $TARGET_USER"

	local pw_lines="PasswordAuthentication no
KbdInteractiveAuthentication no
"
	((keep_passwords)) && pw_lines="# Password logins stay on until a key login works; re-run section 7 after one.
"

	local desired
	desired="# Managed by fedora-harden.sh. Sorts before 40-redhat-*/50-redhat.conf so these
# values take precedence (sshd uses the first value it reads for each option).
PermitRootLogin no
${pw_lines}PermitEmptyPasswords no
Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com
MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com
KexAlgorithms curve25519-sha256,curve25519-sha256@libssh.org
MaxAuthTries 3
MaxSessions 2
ClientAliveInterval 300
ClientAliveCountMax 1
X11Forwarding no
AllowAgentForwarding no
${allow_users_line}"

	if ((DRY_RUN)); then
		info "Would write hardened drop-in to $drop"
		[[ -f "$legacy_drop" ]] && info "Would remove legacy drop-in $legacy_drop (overridden by Fedora defaults)"
		run "/usr/sbin/sshd -t"
		run "systemctl restart sshd"
		return 0
	fi

	local changed=0
	install -d -m 755 /etc/ssh/sshd_config.d 2>/dev/null || true
	if [[ -f "$legacy_drop" ]] && grep -q 'fedora-harden' "$legacy_drop" 2>/dev/null; then
		backup_file "$legacy_drop" || return 0
		if rm -f "$legacy_drop"; then
			changed=1
			info "Removed legacy drop-in $legacy_drop (its settings were overridden by Fedora defaults)"
		fi
	fi
	if [[ -f "$drop" ]] && [[ "$(<"$drop")" == "$desired" ]]; then
		ok "$drop already up to date."
	else
		backup_file "$drop" || return 0
		if ! printf '%s\n' "$desired" >"$drop"; then
			warn "Failed to write $drop (filesystem may be read-only or full)"
			add_action_item 7 HIGH "SSHD_DROPIN_WRITE_FAILED" "Could not write $drop — check the filesystem, then re-run: sudo ./fedora-harden.sh --only 7"
			return 0
		fi
		chmod 644 "$drop" 2>/dev/null || true
		changed=1
		ok "Wrote $drop"
	fi

	# Never restart sshd on a configuration it rejects: that is how remote lockouts happen.
	local sshd_test
	if ! sshd_test="$(/usr/sbin/sshd -t 2>&1)"; then
		err "sshd rejected the configuration: ${sshd_test}"
		if ((changed)); then
			warn "Removing $drop so the sshd configuration stays valid."
			rm -f "$drop"
		fi
		add_action_item 7 HIGH "SSHD_CONFIG_INVALID" \
			"sshd -t failed after hardening (${sshd_test//$'\n'/ }). Fix the configuration, then: sudo sshd -t && sudo systemctl restart sshd"
		return 0
	fi
	ok "sshd -t: configuration valid."

	if ((! changed)); then
		info "sshd configuration unchanged — no restart needed."
	elif systemctl is-active --quiet sshd 2>/dev/null; then
		if ! run "systemctl restart sshd"; then
			err "sshd failed to restart — check: journalctl -u sshd"
			add_action_item 7 HIGH "SSHD_RESTART_FAILED" \
				"sshd failed to restart after hardening: sudo journalctl -u sshd; sudo systemctl restart sshd"
			return 0
		fi
	else
		info "sshd is not running — the new configuration applies when it starts."
	fi
	if ((keep_passwords)); then
		info "Password logins are still on for now (see the follow-up items)."
	else
		warn "IMPORTANT: Before closing this session, open a SECOND terminal and confirm"
		warn "you can still SSH in with your key. If not, you still have this session to fix it."
	fi
}
