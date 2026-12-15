#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# dnf mode for claude-desktop-rpm: turn Anthropic's signed Claude Desktop .deb into a
# signed RPM in a local dnf repository, so `dnf upgrade` and GNOME Software install
# Claude updates like any other package.
#
# - The RPM holds Anthropic's files unmodified (no stripping, no rewriting), plus the
#   launcher fixes from claude-desktop-rpm.sh and the registration files Anthropic's
#   Debian install script creates.
# - Builds run in a locked-down system service under its own system account, not as you:
#   only that account can write the repository and use its signing key, so nothing
#   running as your user can slip a package into what dnf installs as root.
# - The package and its signing key never leave this computer. Nothing is redistributed.
set -euo pipefail

DNF_SELF=$(readlink -f "${BASH_SOURCE[0]}")
DNF_HERE=$(dirname "$DNF_SELF")
# Reuse the download and verification code. Sourced, the helper only sets variables,
# defines functions and refuses root, so the builder never runs as root either.
# shellcheck source=claude-desktop-rpm.sh
source "$DNF_HERE/claude-desktop-rpm.sh"

NAME=claude-desktop-dnf              # the service, its system account and its folders
STATE=/var/lib/$NAME                 # StateDirectory: the repository (readable by all) and the key
WORK_ROOT=/var/cache/$NAME           # CacheDirectory: build space, private (the .deb unpacks to ~700 MB)
REPO_DIR=$STATE/repo
KEY_HOME=$STATE/signing-key          # 0700, the build account only
FPR_FILE=$STATE/signing-key.fpr      # the key's fingerprint, readable by all (for `remove`)
PUBKEY_NAME=RPM-GPG-KEY-claude-desktop-local
BUILT_FILE=$STATE/built-version
LIBEXEC=/usr/local/libexec/$NAME     # root-owned copies of the scripts the service runs
SYSTEMD_DIR=/etc/systemd/system
SYSUSERS_FILE=/etc/sysusers.d/$NAME.conf
REPO_FILE=/etc/yum.repos.d/claude-desktop-local.repo
SHIM=/usr/libexec/$NAME              # inside the RPM: the xdg-open link fix
KEY_UID="Claude Desktop local RPM signing key <$NAME@localhost>"
KEEP_RPMS=2                          # the newest two stay, so `dnf downgrade` works once

case "$ARCH" in amd64) RPM_ARCH=x86_64 ;; arm64) RPM_ARCH=aarch64 ;; *) die "unsupported architecture $ARCH" ;; esac

# Debian "upstream-revision" → RPM version and release. RPM forbids "-" in both.
rpm_version() { local v=$1; [[ $v == *-* ]] && echo "${v%-*}" || echo "$v"; }
rpm_release() { local v=$1; [[ $v == *-* ]] && echo "${v##*-}.local" || echo "1.local"; }
valid_rpm_part() { [[ $1 =~ ^[A-Za-z0-9._+~^]+$ ]]; }

built_version() { cat "$BUILT_FILE" 2>/dev/null || echo none; }

# ------------------------------------------------------------------ the package

write_launcher_system() { # $1: path. The same fixes as write_launcher, with paths resolved at run time.
  cat > "$1" <<'LAUNCHER'
#!/bin/sh
# Written by claude-desktop-dnf: Claude Desktop with the fixes from claude-desktop-rpm.
# Electron ignores GNOME's dark style (the portal's color-scheme) and reads only the
# GTK theme name, so the "System" theme shows light. Pick a dark GTK theme instead.
if [ -z "${GTK_THEME:-}" ] && gsettings get org.gnome.desktop.interface color-scheme 2>/dev/null | grep -q dark; then
  export GTK_THEME=Adwaita:dark
fi
# Links Claude opens go through this package's xdg-open (a root-owned folder, so newer
# builds use it too), so a browser that Claude starts does not pose as Claude.
export PATH="/usr/libexec/claude-desktop-dnf:$PATH"
# The app asks GNOME for its Quick Entry shortcut on every start and GNOME keeps prompting;
# the shortcut never fires on GNOME Wayland (anthropics/claude-code#89160), so skip it there.
case "${XDG_CURRENT_DESKTOP:-}" in *GNOME*) set -- --disable-features=GlobalShortcutsPortal "$@" ;; esac
exec /usr/lib/claude-desktop/claude-desktop "$@"
LAUNCHER
  chmod 755 "$1"
}

write_xdg_open_shim() { # $1: path
  cat > "$1" <<'SHIM'
#!/bin/sh
# Written by claude-desktop-dnf. Opens links from Claude without Claude's CHROME_DESKTOP,
# which would make the browser pose as Claude (wrong dock icon, sign-in stalls).
unset CHROME_DESKTOP
PATH=${PATH#"/usr/libexec/claude-desktop-dnf:"}
exec xdg-open "$@"
SHIM
  chmod 755 "$1"
}

write_metainfo() { # $1: path, $2: version. Lets GNOME Software show the app as "Claude".
  cat > "$1" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<component type="desktop-application">
  <id>com.anthropic.Claude</id>
  <metadata_license>MIT</metadata_license>
  <project_license>LicenseRef-proprietary</project_license>
  <name>Claude</name>
  <summary>Anthropic's Claude Desktop (Linux beta)</summary>
  <developer id="com.anthropic"><name>Anthropic</name></developer>
  <description>
    <p>Anthropic's official Claude Desktop, packaged on this computer from Anthropic's
    signed Debian package by claude-desktop-dnf. The app's files are unmodified.</p>
  </description>
  <launchable type="desktop-id">com.anthropic.Claude.desktop</launchable>
  <url type="homepage">https://claude.ai/download</url>
  <releases><release version="$2" date="$(date -u +%Y-%m-%d)"/></releases>
</component>
EOF
}

# $1: unpacked .deb root, $2: Debian version, $3: stage dir to fill.
# Anthropic's files are copied as they are; only registration files are added, the same
# ones Anthropic's postinst creates on Debian (search provider, MIME types, ccd link).
stage_files() {
  local root=$1 version=$2 st=$3 res outside
  [ -d "$root/usr/lib/claude-desktop" ] || die "the package has no usr/lib/claude-desktop"
  outside=$(cd "$root" && find . -mindepth 1 -maxdepth 1 ! -name usr)
  [ -z "$outside" ] || die "the package has files outside /usr: $outside"
  mkdir -p "$st"
  cp -a "$root/usr" "$st/"
  rm -rf "$st/usr/share/lintian" # Debian's package checker only
  res=$st/usr/lib/claude-desktop/resources
  # Anthropic ships chrome-sandbox setuid (4755) as the fallback sandbox; unpacking as a
  # normal user drops that bit, so put Anthropic's mode back (rpm records owner root).
  if [ -f "$st/usr/lib/claude-desktop/chrome-sandbox" ]; then chmod 4755 "$st/usr/lib/claude-desktop/chrome-sandbox"; fi

  rm -f "$st/usr/bin/claude-desktop" # Anthropic's link to the binary; the launcher replaces it
  mkdir -p "$st/usr/bin" "$st$SHIM" "$st/usr/share/metainfo"
  write_launcher_system "$st/usr/bin/claude-desktop"
  write_xdg_open_shim "$st$SHIM/xdg-open"
  write_metainfo "$st/usr/share/metainfo/com.anthropic.Claude.metainfo.xml" "$version"

  if [ -f "$res/gnome-search-provider/com.anthropic.Claude.search-provider.ini" ]; then
    mkdir -p "$st/usr/share/gnome-shell/search-providers" "$st/usr/share/dbus-1/services"
    cp "$res/gnome-search-provider/com.anthropic.Claude.search-provider.ini" "$st/usr/share/gnome-shell/search-providers/"
    cp "$res/gnome-search-provider/com.anthropic.Claude.SearchProvider.service" "$st/usr/share/dbus-1/services/"
  fi
  if [ -f "$res/linux-mime/com.anthropic.Claude.xml" ]; then
    mkdir -p "$st/usr/share/mime/packages"
    cp "$res/linux-mime/com.anthropic.Claude.xml" "$st/usr/share/mime/packages/"
  fi
  if [ -x "$res/bin/ccd" ]; then ln -s ../lib/claude-desktop/resources/bin/ccd "$st/usr/bin/ccd"; fi
}

# Everything staged goes in the package: whole folders the package owns, and single
# files elsewhere. Names with RPM glob characters would be read as patterns, so refuse them.
file_list() { # $1: stage dir
  local st=$1 owned=(usr/lib/claude-desktop "${SHIM#/}" usr/share/doc/claude-desktop) d p
  for d in "${owned[@]}"; do if [ -e "$st/$d" ]; then echo "/$d"; fi; done
  (cd "$st" && find usr \( -type f -o -type l \) | sort) | while IFS= read -r p; do
    for d in "${owned[@]}"; do [[ $p == "$d"/* ]] && continue 2; done
    [[ $p =~ ^[A-Za-z0-9._/+@-]+$ ]] || die "unexpected file name in the package: $p"
    echo "/$p"
  done
}

write_spec() { # $1: spec path, $2: Debian version
  local v r
  v=$(rpm_version "$2"); r=$(rpm_release "$2")
  if ! valid_rpm_part "$v" || ! valid_rpm_part "$r"; then die "can't turn Debian version $2 into an RPM version"; fi
  cat > "$1" <<EOF
# Generated by claude-desktop-dnf from Anthropic's claude-desktop_$2 .deb.
# Keep Anthropic's files exactly as shipped: no stripping, no debug split, no shebang or
# rpath rewriting, no automatic dependencies from the bundled Electron libraries.
%global __os_install_post %{nil}
%global debug_package %{nil}
%global _build_id_links none
%global __brp_mangle_shebangs %{nil}
%global _binary_payload w3T.zstdio
AutoReqProv: no

Name:           claude-desktop
Version:        $v
Release:        $r
Summary:        Claude Desktop by Anthropic (built locally from Anthropic's signed .deb)
License:        LicenseRef-proprietary
URL:            https://claude.ai/download
ExclusiveArch:  $RPM_ARCH
# Fedora names for the .deb's Depends.
Requires:       gtk3 libnotify nss xdg-utils at-spi2-core libdrm mesa-libgbm libxcb libsecret
Requires:       glib2 glibc libXtst libuuid pipewire-libs xdg-desktop-portal

%description
Anthropic's official Claude Desktop (Linux beta), built on this computer by
claude-desktop-dnf from Anthropic's signed Debian package claude-desktop_$2.
The app's files are unmodified. Only a launcher with desktop fixes and the
registration files Anthropic's Debian install script creates are added.

%install
cp -a %{_sourcedir}/stage/. %{buildroot}/

%files -f %{_sourcedir}/files.list
%defattr(-,root,root,-)

%changelog
* $(LC_ALL=C date -u '+%a %b %d %Y') $NAME <$NAME@localhost> - $v-$r
- Built from Anthropic's claude-desktop_$2.deb
EOF
}

# $1: unpacked .deb root, $2: Debian version, $3: work dir. Prints the built RPM's path.
build_rpm() {
  local root=$1 version=$2 work=$3 top=$3/rpmbuild rpm
  mkdir -p "$top/SOURCES" "$top/SPECS" "$top/RPMS"
  stage_files "$root" "$version" "$top/SOURCES/stage"
  file_list "$top/SOURCES/stage" > "$top/SOURCES/files.list"
  write_spec "$top/SPECS/claude-desktop.spec" "$version"
  rpmbuild -bb --quiet --define "_topdir $top" --define "_sourcedir $top/SOURCES" \
    "$top/SPECS/claude-desktop.spec" >&2 || die "rpmbuild failed"
  rpm=$(find "$top/RPMS" -name "claude-desktop-*.$RPM_ARCH.rpm" | head -n1)
  [ -n "$rpm" ] || die "rpmbuild made no package"
  echo "$rpm"
}

# ------------------------------------------------------------------ signing and the repository

ensure_key() {
  local fpr=""
  [ -s "$FPR_FILE" ] && fpr=$(cat "$FPR_FILE")
  if [ -z "$fpr" ] || ! GNUPGHOME=$KEY_HOME gpg -q --batch --list-secret-keys "$fpr" >/dev/null 2>&1; then
    log "creating this computer's package signing key"
    rm -rf "$KEY_HOME"; mkdir -p "$STATE"; mkdir -m 700 "$KEY_HOME"
    GNUPGHOME=$KEY_HOME gpg -q --batch --passphrase '' --quick-gen-key "$KEY_UID" ed25519 sign never 2>/dev/null \
      || die "could not create the signing key"
    fpr=$(GNUPGHOME=$KEY_HOME gpg -q --batch --with-colons --list-secret-keys "$KEY_UID" 2>/dev/null | awk -F: '/^fpr/ {print $10; exit}')
    [ -n "$fpr" ] || die "the signing key has no fingerprint"
    echo "$fpr" > "$FPR_FILE"
  fi
  # Publish the public key next to the packages; rewrite it only when it changed.
  mkdir -p "$REPO_DIR"
  GNUPGHOME=$KEY_HOME gpg -q --batch --armor --export "$fpr" > "$STATE/pubkey.new" 2>/dev/null
  if cmp -s "$STATE/pubkey.new" "$REPO_DIR/$PUBKEY_NAME"; then rm -f "$STATE/pubkey.new"
  else mv "$STATE/pubkey.new" "$REPO_DIR/$PUBKEY_NAME"; fi
}

# $1: rpm, $2: work dir. Sign, prove the signature verifies against the published public
# key alone, then add it to the repository.
publish_rpm() {
  local rpm=$1 db=$2/rpmdb
  rpmsign --addsign --define "_gpg_name $(cat "$FPR_FILE")" --define "_gpg_path $KEY_HOME" "$rpm" >/dev/null 2>&1 \
    || die "could not sign the package"
  mkdir -p "$db"
  rpmkeys --dbpath "$db" --import "$REPO_DIR/$PUBKEY_NAME" || die "could not load the public key for checking"
  rpmkeys --dbpath "$db" --checksig "$rpm" >/dev/null 2>&1 || die "the signed package does not verify"
  mv "$rpm" "$REPO_DIR/"
  # Keep the newest few; the repository metadata always matches what is on disk.
  find "$REPO_DIR" -maxdepth 1 -name 'claude-desktop-*.rpm' -printf '%T@ %p\n' | sort -rn \
    | tail -n +$((KEEP_RPMS + 1)) | cut -d' ' -f2- | xargs -r rm -f --
  createrepo_c --quiet --update "$REPO_DIR" >/dev/null || die "createrepo_c failed"
}

# ------------------------------------------------------------------ commands

# The service's job: build when Anthropic publishes a newer version. $1: "" or --force.
cmd_build() {
  local mode=${1:-} line version file sha current rpm
  need curl gpg ar tar sha256sum awk cmp rpmbuild rpmsign rpmkeys createrepo_c
  mkdir -p "$WORK_ROOT" "$REPO_DIR"
  work=$(mktemp -d "$WORK_ROOT/build.XXXXXX"); trap 'rm -rf "$work"' EXIT
  ensure_key

  log "checking Anthropic's signed repository"
  line=$(latest_package "$work")
  IFS=$'\t' read -r version file sha <<< "$line"
  if [ -z "$version" ] || [ -z "$file" ] || [ -z "$sha" ]; then die "could not find claude-desktop in the index"; fi
  case "$file" in pool/main/c/claude-desktop/*.deb) ;; *) die "unexpected package path: $file" ;; esac
  [ "${file#pool/main/c/claude-desktop/}" = "${file##*/}" ] || die "unexpected package path: $file"

  current=$(built_version)
  if [ "$current" = "$version" ] && [ "$mode" != --force ]; then log "already built ($version)"; return; fi
  # A replayed older index (still inside Valid-Until) must not roll the package back.
  if [ "$current" != none ] && [ "$mode" != --force ] \
    && [ "$(printf '%s\n' "$current" "$version" | sort -V | tail -n1)" != "$version" ]; then
    die "the index offers $version, older than the built $current; use build --force to downgrade"
  fi

  log "downloading $version (last built: $current)"
  curl "${CURL_OPTS[@]}" -fsSL -o "$work/pkg.deb" "$REPO/$file"
  [ "$(sha256sum "$work/pkg.deb" | cut -d' ' -f1)" = "$sha" ] || die "package checksum mismatch"
  mkdir "$work/deb" "$work/root"
  (cd "$work/deb" && ar x ../pkg.deb)
  tar -xf "$work"/deb/data.tar.* -C "$work/root"

  log "building the RPM"
  rpm=$(build_rpm "$work/root" "$version" "$work")
  publish_rpm "$rpm" "$work"
  echo "$version" > "$BUILT_FILE"
  log "built claude-desktop $version: dnf upgrade and GNOME Software offer it"
}

sysusers_conf() { echo "u $NAME - \"Claude Desktop RPM builder\" $STATE /usr/sbin/nologin"; }

unit_files() { # $1: dir to write the service and timer into
  cat > "$1/$NAME.service" <<EOF
[Unit]
Description=Build Claude Desktop RPM updates from Anthropic's signed repository
Documentation=https://github.com/mhamdim7/claude-desktop-rpm
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$LIBEXEC/claude-desktop-dnf.sh build
# Its own system account: only it can write the repository or use the signing key.
User=$NAME
Group=$NAME
StateDirectory=$NAME
StateDirectoryMode=0755
CacheDirectory=$NAME
CacheDirectoryMode=0700
Environment=HOME=$STATE
UMask=0022
Nice=10
IOSchedulingClass=idle
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
RestrictNamespaces=yes
RestrictRealtime=yes
# No RestrictSUIDSGID: it blocks openat2, which breaks tar, and the build must stage
# Anthropic's setuid chrome-sandbox (owned by this account, so the bit grants nothing).
LockPersonality=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
SystemCallArchitectures=native
EOF
  cat > "$1/$NAME.timer" <<EOF
[Unit]
Description=Check for Claude Desktop releases every 6 hours

[Timer]
OnBootSec=15min
OnCalendar=*-*-* 00/6:00:00
RandomizedDelaySec=30min
Persistent=true

[Install]
WantedBy=timers.target
EOF
}

repo_file() {
  cat <<EOF
# Written by claude-desktop-dnf. Packages built on this computer from Anthropic's signed
# Claude Desktop .deb, signed with this computer's own key. Undo with: claude-desktop-dnf.sh remove
[claude-desktop-local]
name=Claude Desktop (built locally from Anthropic's signed package)
baseurl=file://$REPO_DIR
enabled=1
gpgcheck=1
repo_gpgcheck=0
gpgkey=file://$REPO_DIR/$PUBKEY_NAME
metadata_expire=1h
EOF
}

cmd_setup() {
  [ "$DISTRO" = fedora ] || die "dnf mode is for Fedora"
  command -v systemctl >/dev/null || die "dnf mode needs systemd"
  tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT # global: the trap runs after this function returns

  # No optional extras: rpm-build's elfutils recommends yama-ptrace-enable, which turns off
  # the kernel's ptrace protection (kernel.yama.ptrace_scope 1 -> 0) for the whole system.
  log "installing the build tools from Fedora (sudo)"
  sudo dnf install -y --setopt=install_weak_deps=False rpm-build rpm-sign createrepo_c curl gnupg2 binutils tar

  log "creating the $NAME system account and installing the builder (sudo)"
  sysusers_conf > "$tmp/sysusers"
  sudo install -D -m 644 "$tmp/sysusers" "$SYSUSERS_FILE"
  sudo systemd-sysusers "$SYSUSERS_FILE"
  sudo install -D -m 755 "$DNF_SELF" "$LIBEXEC/claude-desktop-dnf.sh"
  sudo install -D -m 755 "$DNF_HERE/claude-desktop-rpm.sh" "$LIBEXEC/claude-desktop-rpm.sh"

  log "installing the $NAME service and timer (sudo)"
  unit_files "$tmp"
  sudo install -m 644 "$tmp/$NAME.service" "$tmp/$NAME.timer" "$SYSTEMD_DIR/"
  sudo systemctl daemon-reload
  sudo systemctl enable -q --now "$NAME.timer"

  log "building the package (a few minutes: download, then about 700 MB to pack)"
  sudo systemctl start "$NAME.service" || die "the build failed; see: journalctl -u $NAME"

  log "adding the local repository and its key to dnf (sudo)"
  repo_file > "$tmp/repo"
  sudo install -m 644 "$tmp/repo" "$REPO_FILE"
  sudo rpmkeys --import "$REPO_DIR/$PUBKEY_NAME"

  log "installing claude-desktop with dnf (sudo)"
  sudo dnf install -y --setopt=install_weak_deps=False claude-desktop

  log "done: Claude updates now come with dnf upgrade and GNOME Software"
  if [ -x "$HOME/.local/lib/claude-desktop/claude-desktop" ]; then
    echo "    Your old copy in ~/.local still comes first in the app menu. To switch:"
    echo "    quit Claude (tray icon > Quit), run: claude-desktop-rpm uninstall"
    echo "    and open Claude again. Your sign-in and chats in ~/.config/Claude stay."
  fi
}

cmd_status() {
  echo "built:      $(built_version)"
  echo "installed:  $(rpm -q --qf '%{VERSION}-%{RELEASE}\n' claude-desktop 2>/dev/null || echo 'not installed')"
  echo "timer:      $(systemctl is-active "$NAME.timer" 2>/dev/null || true)"
  echo "next check: $(systemctl show -p NextElapseUSecRealtime --value "$NAME.timer" 2>/dev/null || true)"
  echo "last build: $(systemctl show -p Result --value "$NAME.service" 2>/dev/null || true) (journalctl -u $NAME)"
  if [ -f "$REPO_FILE" ]; then echo "repository: $REPO_FILE"; else echo "repository: not set up"; fi
}

cmd_remove() {
  local fpr="" keyid
  [ -s "$FPR_FILE" ] && fpr=$(cat "$FPR_FILE")
  log "removing the service, timer, repository and builder (sudo)"
  sudo systemctl disable -q --now "$NAME.timer" 2>/dev/null || true
  sudo rm -f "$SYSTEMD_DIR/$NAME.service" "$SYSTEMD_DIR/$NAME.timer" "$REPO_FILE"
  sudo systemctl daemon-reload
  sudo rm -rf "$LIBEXEC"
  if rpm -q claude-desktop >/dev/null 2>&1; then
    log "removing the claude-desktop package (sudo); your sign-in and chats in ~/.config/Claude stay"
    sudo dnf remove -y claude-desktop
  fi
  # Forget this computer's signing key (rpm 6 deletes by fingerprint, older rpm by package).
  if [ -n "$fpr" ] && ! sudo rpmkeys --delete "$fpr" >/dev/null 2>&1; then
    keyid=$(rpm -q gpg-pubkey --qf '%{NAME}-%{VERSION}-%{RELEASE} %{PACKAGER}\n' 2>/dev/null | awk "/$NAME@localhost/ {print \$1}")
    if [ -n "$keyid" ]; then sudo rpm -e "$keyid"; fi
  fi
  sudo rm -rf "$STATE" "$WORK_ROOT"
  if getent passwd "$NAME" >/dev/null; then sudo userdel "$NAME"; fi
  sudo rm -f "$SYSUSERS_FILE"
  log "removed dnf mode; to use the ~/.local install again: claude-desktop-rpm install"
}

# Sourced (by tests): define functions only.
[ "${BASH_SOURCE[0]:-$0}" = "$0" ] || return 0

case "${1:-}" in
  setup)  cmd_setup ;;
  status) cmd_status ;;
  remove) cmd_remove ;;
  build)  cmd_build "${2:-}" ;;
  *) echo "usage: $0 {setup|status|remove|build [--force]}"; exit 1 ;;
esac
