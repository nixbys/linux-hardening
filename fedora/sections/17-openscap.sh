# shellcheck shell=bash
# ============================================================================
#  SECTION 17 — OpenSCAP
# ============================================================================
# A first compliance scan against the security baseline (on image-based systems, from a
# container).
sec_17_openscap() {
	should_run 17 || return 0
	section 17 "OpenSCAP compliance scanner"
	_scap_profile
	if ((IS_OSTREE)); then
		_oscap_in_container
	else
		_oscap_on_host || return 0
	fi
	_oscap_report
}

# _scap_profile - Sets SCAP_PROFILE, and SCAP_TAILORING when the machine is a
# single-user desktop (a desktop session and no SSH server): the tailoring leaves out
# rules that do not apply there, each with its reason in the file. Home servers and
# anything reachable over SSH are scanned with the full standard profile.
_scap_profile() {
	local tailoring="$SCRIPT_DIR/fedora/scap/desktop-tailoring.xml"
	SCAP_PROFILE=xccdf_org.ssgproject.content_profile_standard
	SCAP_TAILORING=""
	if ((! HAS_DESKTOP)) || [[ ! -f "$tailoring" ]] || systemctl is-enabled --quiet sshd 2>/dev/null; then
		return 0
	fi
	SCAP_TAILORING="$tailoring"
	if ((IS_OSTREE)); then
		SCAP_PROFILE=xccdf_org.linux-hardening_profile_standard_desktop_image
	else
		SCAP_PROFILE=xccdf_org.linux-hardening_profile_standard_desktop
	fi
	info "Desktop without an SSH server: the scan leaves out $(_scap_skipped) rules that do not apply to a single-user desktop (reasons in $tailoring)."
}

# _scap_skipped - How many rules the chosen tailored profile leaves out.
_scap_skipped() {
	awk -v p="$SCAP_PROFILE" '
		index($0, "id=\"" p "\"") { on = 1 }
		on && /selected="false"/ { n++ }
		on && /<\/xccdf:Profile>/ { on = 0 }
		END { print n + 0 }
	' "$SCAP_TAILORING"
}

# _scap_rule_section - The section whose mapping lists an SSG rule (short ID), if any.
_scap_rule_section() {
	awk -v r="$1" '
		/^section:/ { s = $2 }
		/^[^ #]/ { k = ($0 ~ /^scap-security-guide/) }
		k && $1 == "-" && $2 == r { print s; exit }
	' "$SCRIPT_DIR"/fedora/mappings/*.yaml 2>/dev/null | head -n 1
}

# Image-based systems: scan the host read-only from a throwaway Fedora container
# (oscap-chroot) instead of layering OpenSCAP.
_oscap_in_container() {
	local release="${FEDORA_MAJOR:-0}"
	((release > 0)) || release="$(rpm -E %fedora 2>/dev/null || echo 44)"
	local image="registry.fedoraproject.org/fedora:${release}"
	if ! cmd_exists podman; then
		warn "podman is not available — OpenSCAP scan skipped."
		return 0
	fi
	info "Image-based system: OpenSCAP runs in a throwaway $image container and reads the host read-only (nothing is layered)."
	if confirm "Run a baseline scan now (results in /root/scap-report.html)?"; then
		# Host networking: the container only downloads the scanner, and this avoids
		# depending on the container network stack (nested setups, unusual firewalls).
		# Its package cache lives in memory: the container is thrown away anyway.
		# oscap exits 2 when rules fail, so success is judged by the results file.
		((DRY_RUN)) || rm -f /root/scap-results.xml /root/scap-report.html
		# scan-in-container.sh installs the scanner and points the host's absolute
		# symlinks (PAM, crypto policies) at the host's files before scanning (#75).
		local mount="" tf=""
		if [[ -n "$SCAP_TAILORING" ]]; then
			mount="-v '$SCAP_TAILORING:/tailoring.xml:ro'"
			tf="--tailoring-file /tailoring.xml"
		fi
		run "podman run --rm --network host --tmpfs /var/cache/libdnf5:rw,size=2g --tmpfs /tmp:rw,size=512m --security-opt label=disable -v /:/host:ro -v /root:/out -v '$SCRIPT_DIR/fedora/scap/scan-in-container.sh:/scan.sh:ro' $mount '$image' sh /scan.sh $tf --profile $SCAP_PROFILE --results /out/scap-results.xml --report /out/scap-report.html || true"
		if ((DRY_RUN)); then
			return 0
		elif [[ -s /root/scap-results.xml ]]; then
			ok "Report: /root/scap-report.html"
		else
			local why=""
			[[ -s "${ERROR_CAPTURE_FILE:-}" ]] && why="$(tail -n 3 "$ERROR_CAPTURE_FILE" | tr '\n' ' ')"
			warn "The OpenSCAP container produced no results${why:+: $why}"
			add_action_item 17 MEDIUM "SCAP_CONTAINER_FAILED" \
				"The OpenSCAP scan container did not produce results${why:+ ($why)}. Check network access to registry.fedoraproject.org and re-run section 17."
		fi
	fi
}

# Package-based systems: install OpenSCAP and scan. Returns 1 to skip.
_oscap_on_host() {
	pkg_install openscap-scanner scap-security-guide
	# On rpm-ostree, packages are staged — oscap may not be available until reboot.
	# Use cmd_exists check only; do not hard-fail if missing.
	ensure_command_dep oscap "OpenSCAP compliance scan" openscap-scanner || true
	if ! cmd_exists oscap; then
		warn "oscap command is unavailable after dependency checks — skipping section 17."
		return 1
	fi
	local content="/usr/share/xml/scap/ssg/content/ssg-fedora-ds.xml"
	if [[ ! -f "$content" ]]; then
		warn "SSG content missing at expected path; retrying dependency install and alternate path lookup."
		pkg_install scap-security-guide
		if [[ ! -f "$content" ]]; then
			local alt_content=""
			local candidate
			for candidate in /usr/share/xml/scap/ssg/content/ssg-fedora*-ds.xml; do
				[[ -f "$candidate" ]] || continue
				alt_content="$candidate"
				break
			done
			if [[ -n "$alt_content" ]]; then
				content="$alt_content"
				info "Using alternate SSG content path: $content"
			else
				warn "No Fedora SSG datastream found; skipping OpenSCAP scan."
				return 1
			fi
		fi
	fi
	info "Available profiles:"
	run "oscap info '$content' | grep -E '^(Profile|Title)' | head -20 || true"
	if confirm "Run a baseline scan now (results in /root/scap-report.html)?"; then
		local tf=""
		[[ -n "$SCAP_TAILORING" ]] && tf="--tailoring-file '$SCAP_TAILORING'"
		run "oscap xccdf eval $tf \
            --profile $SCAP_PROFILE \
            --results /root/scap-results.xml \
            --report  /root/scap-report.html \
            '$content' || true"
		ok "Report: /root/scap-report.html"
	fi
}

# Parse an XCCDF results file. Prints "<pass> <fail> <notchecked>", or with "failing"
# the IDs of failed rules. Each result is a <rule-result idref=...> element with a
# nested <result>fail</result>, not a result="..." attribute.
# Usage: scap_results <results.xml> [counts|failing]
scap_results() {
	awk -v want="${2:-counts}" '
		/<rule-result[ >]/ {
			id = ""
			if (match($0, /idref="[^"]*"/)) id = substr($0, RSTART + 7, RLENGTH - 8)
		}
		/<result>[a-z]+<\/result>/ {
			r = $0
			sub(/.*<result>/, "", r)
			sub(/<\/result>.*/, "", r)
			n[r]++
			if (want == "failing" && r == "fail" && id != "") print id
		}
		END { if (want == "counts") print n["pass"] + 0, n["fail"] + 0, n["notchecked"] + 0 }
	' "$1"
}

# Copy results to the user's results folder and summarise them.
_oscap_report() {
	if ((! DRY_RUN)); then
		copy_to_user_results /root/scap-report.html "section-22-openscap-${REPORT_DATE}.html"
		copy_to_user_results /root/scap-results.xml "section-22-openscap-results-${REPORT_DATE}.xml"
		local pass_count="?" fail_count="?" notchecked_count="?"
		if [[ -f /root/scap-results.xml ]]; then
			read -r pass_count fail_count notchecked_count < <(
				scap_results /root/scap-results.xml 2>/dev/null || printf '? ? ?\n'
			)
			info "OpenSCAP results — pass: $pass_count  fail: $fail_count  not-checked: $notchecked_count"
			{
				printf '=== Section 17: OpenSCAP Compliance Summary ===\n'
				printf 'Generated: %s\n\n' "$RUN_STAMP_HUMAN"
				printf 'Results XML:  /root/scap-results.xml\n'
				printf 'HTML report:  /root/scap-report.html\n\n'
				printf 'Pass:         %s\n' "$pass_count"
				printf 'Fail:         %s\n' "$fail_count"
				printf 'Not checked:  %s\n' "$notchecked_count"
				printf 'Profile:      %s\n' "$SCAP_PROFILE"
				if [[ -n "$SCAP_TAILORING" ]]; then
					printf 'Tailoring:    %s rules left out for a single-user desktop; reasons in %s\n' \
						"$(_scap_skipped)" "$SCAP_TAILORING"
				fi
				printf '\n--- Top 25 failing rules ("section N": that section of this script fixes it) ---\n'
				local rule short sec
				scap_results /root/scap-results.xml failing 2>/dev/null | head -25 |
					while read -r rule; do
						short="${rule#xccdf_org.ssgproject.content_rule_}"
						sec="$(_scap_rule_section "$short")"
						printf '%s%s\n' "$short" "${sec:+  (section $sec)}"
					done ||
					printf '(no failures found or XML parse error)\n'
			} | write_user_report "section-22-openscap-summary-${REPORT_DATE}.txt" || true
			local fail_n
			fail_n="${fail_count//[^0-9]/}"
			if [[ -n "$fail_n" ]] && ((fail_n > 0)) 2>/dev/null; then
				add_action_item 17 HIGH "SCAP_FAILED_RULES" \
					"OpenSCAP: $fail_count rule(s) failed — review $USER_RESULTS_DIR/section-22-openscap-${REPORT_DATE}.html"
			else
				ok "OpenSCAP scan: $pass_count passing, $fail_count failing."
			fi
		else
			add_action_item 17 MEDIUM "SCAP_NO_SCAN" \
				"OpenSCAP scan was skipped or results not found — rerun section 17 to generate compliance report."
		fi
	fi
}
