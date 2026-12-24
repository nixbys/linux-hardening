#!/bin/sh
# Section 17 on image-based systems: runs inside the throwaway Fedora container that
# scans the host, which is mounted read-only at /host. Arguments go to
# "oscap xccdf eval" (profile, tailoring, results and report paths).
#
# oscap-chroot follows absolute symlinks in /host into this container's own root:
# /host/etc/pam.d/system-auth points at /etc/authselect/system-auth, so without the
# copy below the container's file is judged instead of the host's (#75). Each such
# target is copied from the host to the same path here. Only regular, non-executable
# files under /etc or /usr/share are copied: configuration, never programs.
dnf -y -q install openscap-scanner scap-security-guide >/dev/null || exit 1
find /host/etc -type l -lname '/*' 2>/dev/null | while IFS= read -r link; do
	target="$(readlink "$link")"
	case "$target" in
	/etc/* | /usr/share/*) ;;
	*) continue ;;
	esac
	src="/host$target"
	if [ -f "$src" ] && [ ! -L "$src" ] && [ ! -x "$src" ]; then
		mkdir -p "${target%/*}" && cp -f "$src" "$target"
	fi
done
exec oscap-chroot /host xccdf eval "$@" /usr/share/xml/scap/ssg/content/ssg-fedora-ds.xml
