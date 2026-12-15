#!/usr/bin/env bash
# dnf mode test: a fresh Fedora container with systemd running, the real package from
# Anthropic. A normal user with sudo runs setup, status and remove exactly as the README
# says. Proves the hardened service builds as its own account, dnf installs the package
# with signature checking on, the app files are byte for byte Anthropic's, rpm -V is
# clean, your user can read the repository but not write it or read the key, a newer
# build arrives with dnf upgrade, rebuilds and replayed older indexes change nothing,
# hostile packages are refused, and remove leaves nothing behind. Needs podman and network.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IMAGE=${SANDBOX_IMAGE:-registry.fedoraproject.org/fedora:44}
command -v podman >/dev/null || { echo "SKIP: podman not installed"; exit 0; }

box=claude-desktop-dnf-test-$$
trap 'podman rm -f -t 0 "$box" >/dev/null 2>&1 || true' EXIT

echo "== boot Fedora with systemd"
# Install systemd and the harness, then hand PID 1 to systemd, so the real units run.
# systemd builds the service's sandbox from capabilities and /proc files that podman holds
# back by default; on a real system it has them. --privileged hands them over, and rootless
# podman still confines the container to your own user's rights.
podman run -d --name "$box" --systemd=always --privileged --network=host -v "$ROOT:/src:ro,Z" "$IMAGE" \
  bash -c 'dnf -y -q install systemd sudo shadow-utils util-linux findutils diffutils binutils desktop-file-utils >/dev/null && exec /usr/sbin/init' >/dev/null
state=starting
for _ in $(seq 300); do
  [ "$(podman inspect -f '{{.State.Running}}' "$box")" = true ] || { podman logs "$box" | tail -20; echo "FAIL: container stopped"; exit 1; }
  state=$(podman exec "$box" systemctl is-system-running 2>/dev/null || true)
  case "$state" in running|degraded) break ;; esac
  sleep 2
done
case "$state" in running|degraded) echo "  ok: systemd is up ($state)" ;; *) echo "FAIL: systemd did not start ($state)"; exit 1 ;; esac

# The test itself runs inside the container, as root; the user's steps go through as_user.
podman exec -i "$box" bash -s <<'TEST'
set -euo pipefail
pass=0
fail() { echo "FAIL: $*" >&2; journalctl -u claude-desktop-dnf --no-pager 2>/dev/null | tail -30 >&2; exit 1; }
check() { local what=$1; shift; if "$@"; then echo "  ok: $what"; pass=$((pass + 1)); else fail "$what"; fi; }
refuse() { local what=$1; shift; if "$@" >/dev/null 2>&1; then fail "$what"; else echo "  ok: $what"; pass=$((pass + 1)); fi; }
as_user() { runuser -u tester -- env HOME=/home/tester "$@"; }
as_builder() { runuser -u claude-desktop-dnf -- env HOME=/var/lib/claude-desktop-dnf "$@"; }
dnfmode() { as_user bash /home/tester/cdr/claude-desktop-dnf.sh "$@"; }
repo_snapshot() { ls -l --time-style=+%s /var/lib/claude-desktop-dnf/repo; }
S=/var/lib/claude-desktop-dnf

useradd -m tester
# --privileged shows the container the host's SELinux, but not a policy it can use, so
# rpm's SELinux plugin (it comes with rpm-build) would fail every scriptlet. Container only:
# a real Fedora system has both.
echo '%__transaction_selinux %{nil}' > /etc/rpm/macros.zz-container-no-selinux
# Skip PAM account and session checks: they fail in rootless podman on Ubuntu hosts (CI).
printf "Defaults !pam_acct_mgmt, !pam_session\ntester ALL=(ALL) NOPASSWD: ALL\n" > /etc/sudoers.d/tester
as_user mkdir /home/tester/cdr
as_user cp /src/claude-desktop-rpm.sh /src/claude-desktop-dnf.sh /home/tester/cdr/

echo "== setup, as a normal user with sudo"
weak() { dnf repoquery --installed --qf '%{name} %{reason}\n' 2>/dev/null | grep 'Weak Dependency$' | sort; }
weak_before=$(weak)
dnfmode setup || fail "setup"
check "setup installed no optional extras (weak dependencies)" test "$(weak)" = "$weak_before"
check "the build ran as the service (result: success)" test "$(systemctl show -p Result --value claude-desktop-dnf.service)" = success
check "the timer is enabled and active" bash -c "systemctl is-enabled -q claude-desktop-dnf.timer && systemctl is-active -q claude-desktop-dnf.timer"
check "units pass systemd-analyze verify" systemd-analyze verify --man=no /etc/systemd/system/claude-desktop-dnf.service /etc/systemd/system/claude-desktop-dnf.timer
echo "        $(systemd-analyze security claude-desktop-dnf.service 2>/dev/null | tail -n1)"
version=$(cat $S/built-version)
check "installed: $(rpm -q claude-desktop)" test "$(rpm -q --qf '%{VERSION}' claude-desktop)" = "$version"
check "rpm -V claude-desktop is clean" rpm -V claude-desktop
check "the repository's package verifies with the trusted key" bash -c "rpmkeys --checksig $S/repo/claude-desktop-*.rpm | grep -q 'signatures OK'"
check "status shows the built and installed version" bash -c "runuser -u tester -- bash /home/tester/cdr/claude-desktop-dnf.sh status | grep -q \"installed:  $version-\""

echo "== who can touch what"
check "the build account is a system account with no shell" bash -c '[ "$(id -u claude-desktop-dnf)" -lt 1000 ] && getent passwd claude-desktop-dnf | grep -q nologin$'
check "the repository belongs to the build account" test "$(stat -c %U $S/repo)" = claude-desktop-dnf
check "the signing key folder is private (0700)" test "$(stat -c %a:%U $S/signing-key)" = 700:claude-desktop-dnf
refuse "your user cannot write the repository" as_user touch $S/repo/x.rpm
refuse "your user cannot read the signing key" as_user ls $S/signing-key
check "your user can query the repository without sudo" bash -c "runuser -u tester -- dnf -q repoquery --repo claude-desktop-local claude-desktop | grep -q claude-desktop"
check "the build space is private and empty after a build" bash -c '[ "$(stat -c %a /var/cache/claude-desktop-dnf)" = 700 ] && [ -z "$(ls -A /var/cache/claude-desktop-dnf)" ]'

echo "== the app files match the .deb, byte for byte"
mkdir /tmp/deb && chown tester: /tmp/deb
cat > /tmp/getdeb.sh <<"EOS"
set -euo pipefail
cd /tmp/deb
source /home/tester/cdr/claude-desktop-rpm.sh
IFS=$'\t' read -r v f s <<< "$(latest_package "$PWD")"
curl -fsSL -o pkg.deb "$REPO/$f"
[ "$(sha256sum pkg.deb | cut -d" " -f1)" = "$s" ] || { echo "checksum mismatch for $v"; exit 1; }
EOS
as_user bash /tmp/getdeb.sh
mkdir /tmp/deb/d /tmp/deb/r && (cd /tmp/deb/d && ar x ../pkg.deb) && tar -xpf /tmp/deb/d/data.tar.* -C /tmp/deb/r
check "every file under /usr/lib/claude-desktop matches the .deb" diff -r /tmp/deb/r/usr/lib/claude-desktop /usr/lib/claude-desktop
check "file modes match the .deb (chrome-sandbox setuid, as Anthropic ships it)" \
  diff <(cd /tmp/deb/r/usr/lib/claude-desktop && find . -type f -printf "%m %p\n" | sort) \
       <(cd /usr/lib/claude-desktop && find . -type f -printf "%m %p\n" | sort)
check "chrome-sandbox is root-owned" test "$(stat -c %U /usr/lib/claude-desktop/chrome-sandbox)" = root

echo "== the launcher fixes and registration files"
check "launcher runs the app" grep -qx 'exec /usr/lib/claude-desktop/claude-desktop "$@"' /usr/bin/claude-desktop
check "launcher has the dark mode fix" grep -q GTK_THEME=Adwaita:dark /usr/bin/claude-desktop
check "launcher skips the GNOME shortcut prompt" grep -q GlobalShortcutsPortal /usr/bin/claude-desktop
check "link fix sits in a root-owned folder" test "$(stat -c %U /usr/libexec/claude-desktop-dnf/xdg-open)" = root
check "link fix drops CHROME_DESKTOP" grep -qx "unset CHROME_DESKTOP" /usr/libexec/claude-desktop-dnf/xdg-open
check "desktop entry is valid" desktop-file-validate /usr/share/applications/com.anthropic.Claude.desktop
check "GNOME search provider registered" test -f /usr/share/gnome-shell/search-providers/com.anthropic.Claude.search-provider.ini
check "MIME types registered" test -f /usr/share/mime/packages/com.anthropic.Claude.xml
check "AppStream entry for GNOME Software" grep -q "<id>com.anthropic.Claude</id>" /usr/share/metainfo/com.anthropic.Claude.metainfo.xml

echo "== rebuilds change nothing, replays are refused"
before=$(repo_snapshot)
systemctl start claude-desktop-dnf.service
check "same version again: nothing rebuilt" bash -c "journalctl -u claude-desktop-dnf --no-pager | tail -n 5 | grep -q 'already built'"
check "…repository untouched" test "$before" = "$(repo_snapshot)"
echo 999999 > $S/built-version
refuse "an index older than the last build fails the service" systemctl start claude-desktop-dnf.service
check "…with a clear reason in the journal" bash -c "journalctl -u claude-desktop-dnf --no-pager | tail -n 5 | grep -q 'older than the built 999999'"
check "…repository untouched" test "$before" = "$(repo_snapshot)"
echo "$version" > $S/built-version

echo "== a newer build arrives with dnf upgrade"
# A tiny stand-in for a future Anthropic release, built and published by the build account.
mkdir -p /tmp/next/root/usr/lib/claude-desktop /tmp/next/root/usr/share/applications
printf '#!/bin/sh\necho next\n' > /tmp/next/root/usr/lib/claude-desktop/claude-desktop
chmod 755 /tmp/next/root/usr/lib/claude-desktop/claude-desktop
cp /usr/share/applications/com.anthropic.Claude.desktop /tmp/next/root/usr/share/applications/
chown -R claude-desktop-dnf: /tmp/next
cat > /tmp/next/publish.sh <<"EOS"
set -euo pipefail
source /usr/local/libexec/claude-desktop-dnf/claude-desktop-dnf.sh
publish_rpm "$(build_rpm /tmp/next/root 999.0.0-2 /tmp/next)" /tmp/next
EOS
as_builder bash /tmp/next/publish.sh
dnf -y -q upgrade --refresh claude-desktop >/dev/null
check "dnf upgrade installed it ($(rpm -q claude-desktop))" test "$(rpm -q --qf '%{VERSION}-%{RELEASE}' claude-desktop)" = 999.0.0-2.local
check "the old version's files are gone" test ! -e /usr/lib/claude-desktop/resources
check "the repository keeps the newest two packages" test "$(find $S/repo -maxdepth 1 -name '*.rpm' | wc -l)" = 2

echo "== hostile packages are refused"
lib() { printf '%s\n' "source /home/tester/cdr/claude-desktop-dnf.sh" "$1" > /tmp/lib.sh; as_user bash /tmp/lib.sh; }
mkdir -p /tmp/evil1/usr/lib/claude-desktop /tmp/evil1/etc/cron.daily && touch /tmp/evil1/etc/cron.daily/claude
mkdir -p /tmp/evil2/usr/lib/claude-desktop /tmp/evil2/usr/share/applications && touch "/tmp/evil2/usr/share/applications/x[1].desktop"
chown -R tester: /tmp/evil1 /tmp/evil2
refuse "a package with files outside /usr is refused" lib "stage_files /tmp/evil1 1.0 /tmp/s1"
refuse "file names RPM would read as patterns are refused" lib "stage_files /tmp/evil2 1.0 /tmp/s2 && file_list /tmp/s2"
refuse "versions RPM cannot hold are refused" lib "write_spec /tmp/x.spec '1.0;rm -rf'"
check "Debian revisions become RPM releases" lib '[ "$(rpm_version 1.2.3-4)/$(rpm_release 1.2.3-4)" = 1.2.3/4.local ]'

echo "== remove leaves nothing behind"
dnfmode remove || fail "remove"
refuse "claude-desktop is uninstalled" rpm -q claude-desktop
for f in /usr/lib/claude-desktop /usr/bin/claude-desktop /usr/libexec/claude-desktop-dnf \
  /etc/systemd/system/claude-desktop-dnf.service /etc/systemd/system/claude-desktop-dnf.timer \
  /etc/yum.repos.d/claude-desktop-local.repo /etc/sysusers.d/claude-desktop-dnf.conf \
  /usr/local/libexec/claude-desktop-dnf $S /var/cache/claude-desktop-dnf; do
  check "$f gone" test ! -e "$f"
done
refuse "the build account is gone" getent passwd claude-desktop-dnf
refuse "rpm no longer trusts the local signing key" bash -c "rpm -q gpg-pubkey --qf '%{PACKAGER}\n' 2>/dev/null | grep -q claude-desktop-dnf@localhost"

echo
echo "PASS ($pass checks)"
TEST
