#!/bin/bash
# yoga-fp installer for the Synaptics 06cb:0081 fingerprint sensor (Lenovo Yoga 920) on macOS.
#
#   sudo ./install.sh install --fwext /path/to/6_07f_Lenovo.xpfwext
#   sudo ./install.sh install --lenovo-exe /path/to/n1cgn08w.exe      (needs `innoextract`)
#   sudo ./install.sh enable-sudo        # after enrolling: use the fingerprint for sudo
#   sudo ./install.sh disable-sudo
#   sudo ./install.sh admin-test         # try fingerprint for admin dialogs on a private test right (safe)
#   sudo ./install.sh enable-admin       # use it for real admin dialogs (backup + automatic rollback)
#   sudo ./install.sh disable-admin      # restore the original admin-dialog definitions
#   sudo ./install.sh update             # upgrade dependencies (security fixes) and restart
#   sudo ./install.sh uninstall [--purge]   # --purge also deletes fingerprint data and the key
#   ./install.sh status
#
# The Lenovo firmware file is not redistributed; get n1cgn08w.exe from Lenovo support (DS120491).
set -euo pipefail
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin:/opt/local/bin:$PATH"

PREFIX=/usr/local/libexec/yoga-fp
DATA="/Library/Application Support/yoga-fp"
PAMDIR=/usr/local/lib/pam
PAMMOD="$PAMDIR/pam_yogafp.so"
BIN=/usr/local/bin/yogafp
ASKPASS_BIN=/usr/local/bin/yogafp-askpass
LABEL=com.yogafp.yogafpd
PLIST=/Library/LaunchDaemons/$LABEL.plist
SOCK=/var/run/yogafpd.sock
SUDO_LOCAL=/etc/pam.d/sudo_local
SCREENSAVER_PAMS=(/etc/pam.d/screensaver /etc/pam.d/screensaver_new)
APP=/Applications/YogaFP.app
AUTHPLUGIN=/Library/Security/SecurityAgentPlugins/YogaFPAuth.bundle
SELFCHECK="/usr/local/libexec/yoga-fp/YogaFP Self-Check"   # name shown in the test dialogs ("... wants to make changes")
AUTHDB_BACKUP="$DATA/authdb-backup"
# Admin prompts handled by the plugin. System Settings uses one right per pane, not just system.preferences.
# Excluded on purpose: panes that extract the administrator's PASSWORD from the authorization afterwards
# (Users & Groups creates/edits accounts with it; Privacy & Security for FileVault etc.). A fingerprint approval
# carries no password, so those panes must keep the standard password dialog.
# Not system.preferences: loginwindow evaluates it non-interactively during login (FileVault auto-login).
ADMIN_RIGHTS=(system.privilege.admin system.install.software
              com.apple.ServiceManagement.blesshelper system.keychain.modify
              com.apple.trust-settings.admin com.apple.Safari.allow-apple-events-to-run-javascript
              system.preferences.network system.preferences.sharing system.preferences.datetime
              system.preferences.energysaver system.preferences.printing system.preferences.startupdisk
              system.preferences.timemachine)
NEEDS_PASSWORD_RIGHTS=(system.preferences.accounts system.preferences.security)
# Rights an older version switched that must go back to Apple's definition (restored by enable/disable-admin).
RETIRED_RIGHTS=(system.preferences)
TEST_RIGHT=com.yogafp.test
CHECK_SVC=/etc/pam.d/yogafp-check
PAM_LINE="auth       sufficient     $PAMMOD"

FWEXT_SHA256=45f6e553ca59b0b3a17b4b93f6353ba43d71a7aa7d26205f732ca819365aa339
LENOVO_SHA512=d839fa65adf4c952ecb4a5c4b2fc5b5bdedd8e02a421564bdc7fae1d281be4ea26fcde2333f2ab78d56cef0fdccce0a3cf429300b89544cdc9cfee6d0fe0db55
VHID_VERSION=8.9.0
VHID_PKG_URL="https://github.com/pqrs-org/Karabiner-DriverKit-VirtualHIDDevice/releases/download/v${VHID_VERSION}/Karabiner-DriverKit-VirtualHIDDevice-${VHID_VERSION}.pkg"
VHID_PKG_SHA256=bf2416f20094346fc5400a9b82a595ca857aa51d683ceed386f1c91b47663df8
VHID_MGR=/Applications/.Karabiner-VirtualHIDDevice-Manager.app/Contents/MacOS/Karabiner-VirtualHIDDevice-Manager
VHID_DAEMON="/Library/Application Support/org.pqrs/Karabiner-DriverKit-VirtualHIDDevice/Applications/Karabiner-VirtualHIDDevice-Daemon.app/Contents/MacOS/Karabiner-VirtualHIDDevice-Daemon"
VHID_LABEL=com.yogafp.vhid-daemon
VHID_PLIST=/Library/LaunchDaemons/$VHID_LABEL.plist
VHID_SOCK="/Library/Application Support/org.pqrs/tmp/rootonly/karabiner_virtual_hid_device_service.sock"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
say()  { printf '\033[1m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }
need_root() { [[ $EUID -eq 0 ]] || die "run with sudo"; }

sensor_present() {   # 06cb:0081 = idVendor 1739, idProduct 129, in the same IOUSB device node
  ioreg -p IOUSB -l -w0 | awk '/\+-o /{if(v&&p)f=1; v=p=0} /"idVendor" = 1739$/{v=1} /"idProduct" = 129$/{p=1} END{if(v&&p)f=1; exit !f}'
}

find_python() {
  for p in "${PYTHON:-}" /Library/Frameworks/Python.framework/Versions/Current/bin/python3 /opt/homebrew/bin/python3 /usr/local/bin/python3; do
    [[ -n "$p" && -x "$p" ]] || continue
    if "$p" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 11) else 1)' 2>/dev/null; then echo "$p"; return; fi
  done
  die "Python 3.11+ not found (install from python.org or Homebrew, or set PYTHON=/path/to/python3)"
}

get_fwext() {   # $1 = output path
  local out="$1" tmp
  if [[ -n "${FWEXT:-}" ]]; then
    [[ -f "$FWEXT" ]] || die "no such file: $FWEXT"
    cp "$FWEXT" "$out"
  elif [[ -n "${LENOVO_EXE:-}" ]]; then
    [[ -f "$LENOVO_EXE" ]] || die "no such file: $LENOVO_EXE"
    [[ "$(shasum -a 512 "$LENOVO_EXE" | cut -d' ' -f1)" == "$LENOVO_SHA512" ]] || die "n1cgn08w.exe checksum mismatch"
    command -v innoextract >/dev/null || die "innoextract not found (e.g. sudo port install innoextract / brew install innoextract)"
    tmp="$(mktemp -d)"
    innoextract -q -d "$tmp" "$LENOVO_EXE" >/dev/null
    local f; f="$(find "$tmp" -name '6_07f_Lenovo.xpfwext' -print -quit)"
    [[ -n "$f" ]] || { rm -rf "$tmp"; die "6_07f_Lenovo.xpfwext not found inside the Lenovo package"; }
    cp "$f" "$out"; rm -rf "$tmp"
  else
    die "pass --fwext <6_07f_Lenovo.xpfwext> or --lenovo-exe <n1cgn08w.exe>"
  fi
  [[ "$(shasum -a 256 "$out" | cut -d' ' -f1)" == "$FWEXT_SHA256" ]] || { rm -f "$out"; die "firmware file checksum mismatch"; }
}

# Private, root-owned copy of the Python runtime (python.org framework builds): the daemon must not run on a
# runtime that admin-group code can modify. Trimmed (no tests/Tk/docs), every absolute library link rewritten to
# @loader_path, re-signed ad hoc. Dependencies are installed into it directly (no venv). Falls back to a venv on
# non-framework Pythons (e.g. Homebrew) with a warning.
make_runtime() {   # $1 = source python, $2 = destination dir
  local py="$1" dest="$2" base
  base="$("$py" -I -c 'import sys; print(sys.base_prefix)')"
  if [[ ! -f "$base/Python" ]]; then return 1; fi
  local stamp; stamp="$base $(shasum -a 256 "$base/Python" | cut -d' ' -f1)"
  if [[ -f "$PREFIX/runtime/.yogafp-runtime" && "$(cat "$PREFIX/runtime/.yogafp-runtime")" == "$stamp" ]]; then
    mv "$PREFIX/runtime" "$dest"; say "Python runtime: reusing the private copy"; return 0
  fi
  say "Python runtime: building a private root-owned copy (one time, ~140 MB)"
  local v; v="$(basename "$base")"
  rsync -a --exclude "lib/python$v/test" --exclude "lib/python$v/idlelib" --exclude "lib/python$v/tkinter" \
    --exclude "lib/python$v/turtledemo" --exclude "lib/python$v/site-packages/*" --exclude share --exclude Frameworks \
    --exclude include --exclude __pycache__ --exclude _CodeSignature --exclude "lib/python$v/lib-dynload/_tkinter*" \
    "$base/" "$dest/"
  local f d dep rel idl
  while IFS= read -r f; do
    [[ -L "$f" ]] && continue
    file "$f" | grep -q Mach-O || continue
    d="$(dirname "$f")"
    for dep in $(otool -L "$f" | tail -n +2 | awk '{print $1}' | grep "^$base/" || true); do
      rel="$("$py" -I -c 'import os,sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))' "$dest${dep#$base}" "$d")"
      install_name_tool -change "$dep" "@loader_path/$rel" "$f" 2>/dev/null || true
    done
    idl="$(otool -D "$f" 2>/dev/null | tail -n +2)"
    [[ "$idl" == "$base/"* ]] && install_name_tool -id "@rpath/$(basename "$idl")" "$f" 2>/dev/null
    codesign --force -s - "$f" 2>/dev/null || true
  done < <(find "$dest" -type f \( -perm -u+x -o -name '*.so' -o -name '*.dylib' -o -name Python \))
  if DYLD_PRINT_LIBRARIES=1 "$dest/bin/python3" -I -c 'import ssl, sqlite3, ctypes' 2>&1 | grep -q "$base/"; then
    rm -rf "$dest"; warn "relocated runtime still references $base; falling back"; return 1
  fi
  "$dest/bin/python3" -I -m ensurepip >/dev/null 2>&1 || { rm -rf "$dest"; return 1; }
  echo "$stamp" > "$dest/.yogafp-runtime"
}

wait_socket() {   # until the daemon actually answers (a stale socket file is not enough)
  for _ in $(seq 1 90); do "$BIN" status >/dev/null 2>&1 && return 0; sleep 0.5; done; return 1
}

console_user() {   # who is logged in at the screen (for postinstall / app-triggered runs)
  local u; u="$(stat -f %Su /dev/console 2>/dev/null || true)"
  [[ -n "$u" && "$u" != root && "$u" != _mbsetupuser ]] && echo "$u"
}

target_user() {    # the user an enable/test step is for: sudo caller, --user, or the console user
  local u="${SUDO_USER:-${OPT_USER:-}}"
  [[ -z "$u" || "$u" == root ]] && u="$(console_user)"
  [[ -n "$u" && "$u" != root ]] || die "cannot tell which user this is for; pass --user NAME"
  id "$u" >/dev/null 2>&1 || die "no such user: $u"
  echo "$u"
}

cmd_install() {
  need_root
  [[ "$(uname)" == Darwin ]] || die "macOS only"
  sensor_present || die "Synaptics 06cb:0081 not found on USB"
  local PB="$HERE/prebuilt"
  [[ -d "$PB" ]] && say "Using prebuilt components from the package (no compiler or download needed)"

  say "Installing to $PREFIX"
  launchctl bootout system/$LABEL 2>/dev/null || true
  rm -f "$SOCK"
  rm -rf "$PREFIX.new"; mkdir -p "$PREFIX.new"
  cp -R "$HERE/yogafp" "$HERE/vendor" "$HERE/requirements.txt" "$PREFIX.new/"
  find "$PREFIX.new" -name '__pycache__' -prune -exec rm -rf {} +

  # Python runtime (private, root-owned)
  if [[ -x "$PB/runtime/bin/python3" ]]; then
    ditto "$PB/runtime" "$PREFIX.new/runtime"; say "Python runtime: bundled private copy"
  elif [[ -z "${PYTHON:-}" && -x "$PREFIX/runtime/bin/python3" ]] && \
       "$PREFIX/runtime/bin/python3" -I -c 'import numpy, cv2, cryptography, usb, libusb_package' 2>/dev/null; then
    ditto "$PREFIX/runtime" "$PREFIX.new/runtime"; say "Python runtime: reusing existing private copy"
  else
    local py; py="$(find_python)"
    say "Python: $py ($("$py" -V 2>&1))"
    if ! make_runtime "$py" "$PREFIX.new/runtime"; then
      warn "$py is not a python.org framework build: using a venv. Its base runtime stays admin-writable (see README)."
      "$py" -m venv "$PREFIX.new/runtime"
    fi
    "$PREFIX.new/runtime/bin/python3" -I -m pip install -q --no-cache-dir --disable-pip-version-check --root-user-action=ignore --upgrade \
        --only-binary=:all: pip -r "$HERE/requirements.txt"
  fi

  # Native components: PAM module, self-check, authorization plugin, OpenDirectory check helper, Virtual HID helper
  if [[ -f "$PB/pam_yogafp.so" && -f "$PB/pamcheck" && -d "$PB/YogaFPAuth.bundle" && -f "$PB/authtest" && -f "$PB/yogafp-odcheck" && -f "$PB/yogafp-vhid" ]]; then
    cp "$PB/pam_yogafp.so" "$PB/pamcheck" "$PREFIX.new/"
    ditto "$PB/YogaFPAuth.bundle" "$PREFIX.new/YogaFPAuth.bundle"
    cp "$PB/authtest" "$PREFIX.new/YogaFP Self-Check"
    cp "$PB/yogafp-odcheck" "$PREFIX.new/yogafp-odcheck"
    cp "$PB/yogafp-vhid" "$PREFIX.new/yogafp-vhid"
  else
    command -v cc >/dev/null || die "a C compiler is required (xcode-select --install), or use the .pkg"
    local build; build="$(mktemp -d)"; cp "$HERE/pam/"*.c "$HERE/pam/Makefile" "$build/"
    make -s -C "$build" >/dev/null || die "building the PAM module failed"
    cp "$build/pamcheck" "$build/pam_yogafp.so" "$PREFIX.new/"; rm -rf "$build"
    build="$(mktemp -d)"; cp "$HERE/authplugin/"*.m "$HERE/authplugin/"*.c "$HERE/authplugin/Info.plist" "$HERE/authplugin/Makefile" "$build/"
    make -s -C "$build" >/dev/null || die "building the authorization plugin failed"
    ditto "$build/YogaFPAuth.bundle" "$PREFIX.new/YogaFPAuth.bundle"
    cp "$build/authtest" "$PREFIX.new/YogaFP Self-Check"
    cp "$build/yogafp-odcheck" "$PREFIX.new/yogafp-odcheck"
    rm -rf "$build"
    build="$(mktemp -d)"; cp "$HERE/vhid/"*.c "$HERE/vhid/"*.m "$HERE/vhid/Makefile" "$build/"
    make -s -C "$build" >/dev/null || die "building the Virtual HID helper failed"
    cp "$build/yogafp-vhid" "$PREFIX.new/yogafp-vhid"
    rm -rf "$build"
  fi
  # admin helper & VirtualHID LaunchDaemon plist
  cp "$0" "$PREFIX.new/yogafp-admin.sh"; chmod 755 "$PREFIX.new/yogafp-admin.sh"
  [[ -f "$HERE/launchd/com.yogafp.vhid-daemon.plist" ]] && cp "$HERE/launchd/com.yogafp.vhid-daemon.plist" "$PREFIX.new/com.yogafp.vhid-daemon.plist"
  chown -R root:wheel "$PREFIX.new"; chmod -R go-w "$PREFIX.new"
  rm -rf "$PREFIX"; mv "$PREFIX.new" "$PREFIX"

  say "Data directory (root-only): $DATA"
  mkdir -p "$DATA/validity"; chmod 700 "$DATA" "$DATA/validity"; chown -R root:wheel "$DATA"
  if [[ ! -f "$DATA/validity/6_07f_Lenovo.xpfwext" ]]; then
    if [[ -f "$PB/6_07f_Lenovo.xpfwext" ]]; then FWEXT="$PB/6_07f_Lenovo.xpfwext"; fi
    if [[ -n "${FWEXT:-}${LENOVO_EXE:-}" ]]; then
      get_fwext "$DATA/validity/6_07f_Lenovo.xpfwext"; chmod 600 "$DATA/validity/6_07f_Lenovo.xpfwext"
    else
      warn "Lenovo firmware file not provided. Fine if this sensor was already set up by yoga-fp on this Mac"
      warn "(it keeps its firmware and pairing). Otherwise rerun with --lenovo-exe n1cgn08w.exe or --fwext FILE."
    fi
  fi

  if [[ -f "$SUDO_LOCAL" ]] && grep -qF "$PAMMOD" "$SUDO_LOCAL"; then
    say "PAM module: $PAMMOD (sudo fingerprint stays enabled)"
  else
    say "PAM module: $PAMMOD (not enabled for sudo yet)"
  fi
  mkdir -p "$PAMDIR"; install -m 444 -o root -g wheel "$PREFIX/pam_yogafp.so" "$PAMMOD"
  cleanup_legacy_screensaver_pam

  # A fresh macOS install has no /usr/local/bin.
  mkdir -p "$(dirname "$BIN")"
  cat > "$BIN" <<EOF
#!/bin/sh
exec "$PREFIX/runtime/bin/python3" -I "$PREFIX/yogafp/cli.py" "\$@"
EOF
  chmod 755 "$BIN"; chown root:wheel "$BIN"
  cat > "$ASKPASS_BIN" <<EOF
#!/bin/sh
exec "$PREFIX/runtime/bin/python3" -I "$PREFIX/yogafp/askpass.py" "\$@"
EOF
  chmod 755 "$ASKPASS_BIN"; chown root:wheel "$ASKPASS_BIN"

  if [[ -d "$AUTHPLUGIN" ]]; then          # admin-dialog plugin already in use: refresh it with this version
    say "Authorization plugin: updating $AUTHPLUGIN"
    install_authplugin
  fi

  # Menu bar app
  pkill -x YogaFP 2>/dev/null || true
  local prev_app_hash=""
  [[ -f "$APP/Contents/MacOS/YogaFP" ]] && prev_app_hash="$(shasum -a 256 "$APP/Contents/MacOS/YogaFP" 2>/dev/null | cut -d' ' -f1 || true)"
  if [[ -d "$PB/YogaFP.app" ]]; then
    rm -rf "$APP"; ditto "$PB/YogaFP.app" "$APP"; say "Menu bar app: $APP"
  elif [[ -d "$HERE/app/build/YogaFP.app" ]] && [[ -z "$(find "$HERE/app/Sources" -newer "$HERE/app/build/YogaFP.app/Contents/MacOS/YogaFP" 2>/dev/null)" ]]; then
    rm -rf "$APP"; ditto "$HERE/app/build/YogaFP.app" "$APP"; say "Menu bar app: $APP (reused local build)"
  elif command -v swiftc >/dev/null; then
    say "Menu bar app: $APP"
    local abuild; abuild="$(mktemp -d)"; cp -R "$HERE/app/Sources" "$HERE/app/build.sh" "$HERE/app/make_icon.swift" "$abuild/"
    if bash "$abuild/build.sh" >/dev/null 2>&1; then
      rm -rf "$APP"; cp -R "$abuild/build/YogaFP.app" "$APP"
    else
      warn "menu bar app build failed (the service and sudo still work)"
    fi
    rm -rf "$abuild"
  else
    warn "swiftc not found: skipping the menu bar app (install Xcode or the Command Line Tools, or use the .pkg)"
  fi
  if [[ -d "$APP" ]]; then
    chown -R root:admin "$APP"; chmod -R go-w "$APP"
    local new_app_hash=""
    [[ -f "$APP/Contents/MacOS/YogaFP" ]] && new_app_hash="$(shasum -a 256 "$APP/Contents/MacOS/YogaFP" 2>/dev/null | cut -d' ' -f1 || true)"
    # Ad-hoc binaries change CDHash on every update, leaving a stale ON toggle in System Settings.
    if [[ -n "$prev_app_hash" && -n "$new_app_hash" && "$prev_app_hash" != "$new_app_hash" ]] && codesign -dv "$APP" 2>&1 | grep -q 'Signature=adhoc'; then
      tccutil reset Accessibility com.yogafp.menubar >/dev/null 2>&1 || true
    fi
  fi

  sed -e "s#@PREFIX@#$PREFIX#g" -e "s#@DATA@#$DATA#g" -e "s#@LABEL@#$LABEL#g" "$HERE/launchd/yogafpd.plist.in" > "$PLIST"
  chown root:wheel "$PLIST"; chmod 644 "$PLIST"
  launchctl bootstrap system "$PLIST"
  wait_socket || die "daemon did not start; see /var/log/yogafpd.log"
  say "Daemon running. Pairing/firmware/calibration happen on first start (the sensor may reboot a few times)."
  "$BIN" setup || warn "sensor setup reported a problem; see /var/log/yogafpd.log"
  echo
  local who="${SUDO_USER:-}"; [[ -z "$who" || "$who" == root ]] && who="$(console_user)"
  local enrolled_ok=0
  if [[ -n "$who" ]] && sudo -u "$who" "$BIN" status 2>/dev/null | grep -q '"enrolled": true'; then
    enrolled_ok=1
    say "Your fingerprint enrollment was kept."
  else
    say "Next: click YogaFP in your menu bar to enroll your finger and turn on sudo / Lock Screen / Passwords."
  fi
  if [[ -d "$APP" && -n "$who" ]]; then
    local app_arg="--open"
    [[ "$enrolled_ok" -eq 1 ]] && app_arg="--background"
    launchctl asuser "$(id -u "$who")" sudo -u "$who" open "$APP" --args "$app_arg" 2>/dev/null || true
  fi
  [[ -d "$APP" ]] && say "Menu bar app: $APP (runs silently in the menu bar tray at login)"
}

cmd_enable_sudo() {
  need_root
  [[ -S "$SOCK" ]] || die "yoga-fp is not installed/running"
  local user; user="$(target_user)"
  sudo -u "$user" "$BIN" status | grep -q '"enrolled": true' || die "$user has no enrolled fingerprint; run: sudo yogafp grant-enroll && yogafp enroll"
  [[ -f "$PAMMOD" ]] || die "PAM module missing"

  say "Step 1/3: test the module in an isolated PAM service (touch the sensor when asked)"
  printf '%s\nauth       required       pam_deny.so\n' "$PAM_LINE" > "$CHECK_SVC"
  if ! "$PREFIX/pamcheck" yogafp-check "$user"; then
    rm -f "$CHECK_SVC"; die "fingerprint check did not succeed; sudo was NOT changed"
  fi
  rm -f "$CHECK_SVC"

  say "Step 2/3: add the module to $SUDO_LOCAL (backup kept)"
  local bak=""
  if [[ -f "$SUDO_LOCAL" ]]; then
    grep -qF "$PAMMOD" "$SUDO_LOCAL" && { say "already enabled"; return 0; }
    bak="$SUDO_LOCAL.yogafp-backup.$(date +%Y%m%d%H%M%S)"; cp -p "$SUDO_LOCAL" "$bak"
    { echo "$PAM_LINE"; cat "$bak"; } > "$SUDO_LOCAL.tmp"
  else
    printf '# sudo_local: local config file which survives system update and is included for sudo\n%s\n' "$PAM_LINE" > "$SUDO_LOCAL.tmp"
  fi
  chown root:wheel "$SUDO_LOCAL.tmp"; chmod 444 "$SUDO_LOCAL.tmp"; mv "$SUDO_LOCAL.tmp" "$SUDO_LOCAL"

  say "Step 3/3: verify the sudo PAM stack still loads (touch the sensor once more)"
  local rc=0; "$PREFIX/pamcheck" sudo "$user" >/tmp/yogafp-pamcheck.$$ 2>&1 || rc=$?
  if grep -qiE 'pam_start|system error|Unable to load|module is unknown' /tmp/yogafp-pamcheck.$$; then
    warn "sudo PAM stack failed to load; rolling back"
    if [[ -n "$bak" ]]; then mv "$bak" "$SUDO_LOCAL"; else rm -f "$SUDO_LOCAL"; fi
    rm -f /tmp/yogafp-pamcheck.$$; die "rolled back; sudo unchanged"
  fi
  rm -f /tmp/yogafp-pamcheck.$$
  say "Enabled. sudo now asks for your fingerprint first (3 tries), then your password. SSH sessions always use the password."
}

cmd_disable_sudo() {
  need_root
  if [[ -f "$SUDO_LOCAL" ]] && grep -qF "$PAMMOD" "$SUDO_LOCAL"; then
    grep -vF "$PAMMOD" "$SUDO_LOCAL" > "$SUDO_LOCAL.tmp" || true
    chown root:wheel "$SUDO_LOCAL.tmp"; chmod 444 "$SUDO_LOCAL.tmp"; mv "$SUDO_LOCAL.tmp" "$SUDO_LOCAL"
    say "fingerprint removed from sudo"
  else
    say "sudo was not using the fingerprint"
  fi
}

cleanup_legacy_screensaver_pam() {
  local f changed=0
  for f in "${SCREENSAVER_PAMS[@]}"; do
    if [[ -f "$f" ]] && grep -qF "$PAMMOD" "$f"; then
      grep -vF "$PAMMOD" "$f" > "$f.tmp" || true
      chown root:wheel "$f.tmp"; chmod 644 "$f.tmp"; mv "$f.tmp" "$f"
      changed=$((changed+1))
    fi
  done
  [[ $changed -gt 0 ]] && say "Restored factory macOS Lock Screen PAM ($changed file(s))" || true
}

cmd_uninstall() {
  need_root
  cmd_disable_sudo                       # always first: never leave sudo pointing at a missing module
  cleanup_legacy_screensaver_pam         # remove any legacy screensaver PAM entry cleanly
  cmd_disable_admin                      # and never leave admin dialogs pointing at a missing plugin
  launchctl bootout system/$LABEL 2>/dev/null || true
  launchctl bootout system/$VHID_LABEL 2>/dev/null || true
  pkill -x YogaFP 2>/dev/null || true
  rm -f "$PLIST" "$VHID_PLIST" "$BIN" "$ASKPASS_BIN" "$PAMMOD" "$CHECK_SVC" "$SOCK"; rm -rf "$APP" "$AUTHPLUGIN"
  rm -rf "$PREFIX" /usr/local/share/yoga-fp-installer
  pkgutil --forget com.yogafp.pkg >/dev/null 2>&1 || true     # package receipt, if installed from the .pkg
  if [[ "${1:-}" == --purge ]]; then
    rm -rf "$DATA"
    security delete-generic-password -a root -s yoga-fp-template-key /Library/Keychains/System.keychain >/dev/null 2>&1 || true
    say "removed yoga-fp, fingerprint data and the encryption key"
  else
    say "removed yoga-fp (fingerprint data kept in $DATA; use --purge to delete it)"
  fi
}

cmd_update() {   # upgrade Python dependencies to the newest stable releases in range, then restart
  need_root
  [[ -x "$PREFIX/runtime/bin/python3" ]] || die "yoga-fp is not installed"
  say "Upgrading dependencies"
  "$PREFIX/runtime/bin/python3" -I -m pip install -q --no-cache-dir --disable-pip-version-check --root-user-action=ignore --upgrade \
      --only-binary=:all: pip -r "$PREFIX/requirements.txt"
  chown -R root:wheel "$PREFIX"; chmod -R go-w "$PREFIX"
  "$PREFIX/runtime/bin/python3" -I -m pip list --format=freeze 2>/dev/null | grep -iE '^(numpy|opencv|cryptography|pyusb|libusb)'
  launchctl kickstart -k system/$LABEL
  wait_socket && say "updated and restarted" || die "daemon did not restart; see /var/log/yogafpd.log"
}

# ---------------------------------------------------------------- admin dialogs (authorization plugin)
MECH_COMMENT='yoga-fp: fingerprint or password in one dialog, root step decides; otherwise the original Apple definition. Restore with yogafp-admin.sh disable-admin'

right_def() {   # $1 = shared (true/false), $2 = timeout seconds -> test right shaped like Apple's admin rights
  # Class "user" with our mechanisms replacing only the password UI: authd keeps its own logic first (root callers,
  # credentials the requester already holds, the credential timeout), and asks the admin group membership itself.
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>allow-root</key><true/>
  <key>class</key><string>user</string>
  <key>comment</key><string>$MECH_COMMENT</string>
  <key>group</key><string>admin</string>
  <key>mechanisms</key><array>
    <string>YogaFPAuth:ui</string>
    <string>YogaFPAuth:grant,privileged</string>
  </array>
  <key>shared</key><$1/>
  <key>timeout</key><integer>$2</integer>
  <key>tries</key><integer>3</integer>
  <key>version</key><integer>1</integer>
</dict></plist>
EOF
}

with_mechanisms() {   # $1 = Apple's original definition (plist file) -> the same definition plus our mechanisms
  local t; t="$(mktemp)"; cp "$1" "$t"
  /usr/libexec/PlistBuddy -c "Delete :mechanisms" "$t" >/dev/null 2>&1 || true
  /usr/libexec/PlistBuddy -c "Delete :created" -c "Delete :modified" "$t" >/dev/null 2>&1 || true
  /usr/libexec/PlistBuddy -c "Add :mechanisms array" -c "Add :mechanisms:0 string YogaFPAuth:ui" \
    -c "Add :mechanisms:1 string YogaFPAuth:grant,privileged" "$t" >/dev/null
  /usr/libexec/PlistBuddy -c "Delete :comment" "$t" >/dev/null 2>&1 || true
  /usr/libexec/PlistBuddy -c "Add :comment string $MECH_COMMENT" "$t" >/dev/null
  cat "$t"; rm -f "$t"
}

install_authplugin() {
  if [[ -d "$PREFIX/YogaFPAuth.bundle" ]]; then             # installed copy (package installs: no compiler needed)
    rm -rf "$AUTHPLUGIN"; ditto "$PREFIX/YogaFPAuth.bundle" "$AUTHPLUGIN"
  else
    command -v cc >/dev/null || die "a C compiler is required (xcode-select --install)"
    local b; b="$(mktemp -d)"; cp "$HERE/authplugin/"*.m "$HERE/authplugin/"*.c "$HERE/authplugin/Info.plist" "$HERE/authplugin/Makefile" "$b/"
    make -s -C "$b" >/dev/null || { rm -rf "$b"; die "building the authorization plugin failed"; }
    rm -rf "$AUTHPLUGIN"; cp -R "$b/YogaFPAuth.bundle" "$AUTHPLUGIN"
    install -m 755 -o root -g wheel "$b/authtest" "$SELFCHECK"
    rm -rf "$b"
  fi
  chown -R root:wheel "$AUTHPLUGIN"; chmod -R go-w "$AUTHPLUGIN"
}

AUTHLOG=/var/log/yogafp-auth.log

authlog_since() {   # $1 = byte offset -> new lines of the root step's log
  [[ -f "$AUTHLOG" ]] && tail -c +$(( $1 + 1 )) "$AUTHLOG" || true
}

cmd_admin_test() {
  need_root
  [[ -S "$SOCK" ]] || die "yoga-fp is not installed/running"
  local user; user="$(target_user)"
  sudo -u "$user" "$BIN" status | grep -q '"enrolled": true' || die "$user has no enrolled fingerprint"
  say "Installing the authorization plugin: $AUTHPLUGIN"
  install_authplugin
  right_def false 0 | security authorizationdb write "$TEST_RIGHT" >/dev/null 2>&1 || die "could not create the test right"
  local def; def="$(security authorizationdb read "$TEST_RIGHT" 2>/dev/null | grep -c 'YogaFPAuth:' || true)"
  [[ "$def" == 2 ]] || { security authorizationdb remove "$TEST_RIGHT" >/dev/null 2>&1; die "test right was not stored as expected"; }
  say "Test right $TEST_RIGHT created and verified."
  touch "$AUTHLOG"; chmod 600 "$AUTHLOG"

  local o1 r1 l1 o2 r2 l2
  o1=$(stat -f %z "$AUTHLOG")
  say "Test 1/2: one dialog appears. TOUCH THE SENSOR (do not type anything)."
  r1="$(sudo -u "$user" "$SELFCHECK" "$TEST_RIGHT" 2>&1 || true)"
  l1="$(authlog_since "$o1")"; echo "    result: $r1"; sed 's/^/    root step: /' <<<"$l1" | tail -3
  o2=$(stat -f %z "$AUTHLOG")
  say "Test 2/2: the dialog appears again. TYPE YOUR PASSWORD and press OK (do not touch the sensor)."
  r2="$(sudo -u "$user" "$SELFCHECK" "$TEST_RIGHT" 2>&1 || true)"
  l2="$(authlog_since "$o2")"; echo "    result: $r2"; sed 's/^/    root step: /' <<<"$l2" | tail -3
  security authorizationdb remove "$TEST_RIGHT" >/dev/null 2>&1 || true

  local ok1=no ok2=no
  [[ "$r1" == granted ]] && grep -q "grant: fingerprint for .* accepted" <<<"$l1" && ok1=yes
  [[ "$r2" == granted ]] && grep -q "grant: password for .* accepted" <<<"$l2" && ok2=yes
  if [[ $ok1 == yes && $ok2 == yes ]]; then
    date > "$DATA/admin-test-passed"; chmod 600 "$DATA/admin-test-passed"
    say "PASS: the root step approved test 1 by fingerprint and test 2 by password."
    say "Real admin dialogs are unchanged; enable them with: sudo $0 enable-admin"
  else
    rm -f "$DATA/admin-test-passed"
    warn "not passed (fingerprint: $ok1, password: $ok2). Nothing system-wide was changed."
    [[ -n "$l1$l2" ]] || warn "the root step never ran (see ~/Library/Logs/yogafp-auth.log for the dialog side)"
    warn "a 'granted' without a root-step line means macOS answered from a cached authorization; wait 5 minutes and retry"
    exit 1
  fi
}

cmd_admin_test_define() {   # keep the private test right defined for manual/diagnostic requests
  need_root
  install_authplugin
  right_def false 0 | security authorizationdb write "$TEST_RIGHT" >/dev/null 2>&1 || die "could not create the test right"
  say "Test right $TEST_RIGHT is defined. Request it as your normal user (no sudo):"
  echo "      \"$SELFCHECK\" $TEST_RIGHT"
  say "Remove it with: sudo $0 admin-test-remove"
}

cmd_admin_test_remove() {
  need_root
  security authorizationdb remove "$TEST_RIGHT" >/dev/null 2>&1 || true
  say "test right removed"
}

user_has_unlock_cred() {
  local user="$1"
  [[ -S "$SOCK" ]] && sudo -u "$user" "$BIN" status 2>/dev/null | grep -q '"has_unlock_cred": true'
}

apply_password_panes() {
  local enable="$1" r cls grp
  mkdir -p "$AUTHDB_BACKUP"; chmod 700 "$AUTHDB_BACKUP"
  for r in "${NEEDS_PASSWORD_RIGHTS[@]}"; do
    if [[ ! -f "$AUTHDB_BACKUP/$r.plist" ]]; then
      security authorizationdb read "$r" > "$AUTHDB_BACKUP/$r.plist" 2>/dev/null || continue
    fi
    if [[ "$enable" == yes ]]; then
      cls=$(/usr/libexec/PlistBuddy -c "Print :class" "$AUTHDB_BACKUP/$r.plist" 2>/dev/null || true)
      grp=$(/usr/libexec/PlistBuddy -c "Print :group" "$AUTHDB_BACKUP/$r.plist" 2>/dev/null || true)
      if [[ "$cls" == user && "$grp" == admin ]]; then
        with_mechanisms "$AUTHDB_BACKUP/$r.plist" | security authorizationdb write "$r" >/dev/null 2>&1 || warn "could not update $r"
      fi
    else
      security authorizationdb write "$r" < "$AUTHDB_BACKUP/$r.plist" >/dev/null 2>&1 || true
    fi
  done
}

cmd_sync_admin_panes() {
  need_root
  local user; user="$(target_user)"
  security authorizationdb read system.privilege.admin 2>/dev/null | grep -q 'YogaFPAuth:' || return 0
  if [[ -n "${ALL_PANES:-}" ]] || user_has_unlock_cred "$user"; then
    apply_password_panes yes
    say "Enabled password-backed panes (Users & Groups, Privacy & Security)"
  else
    apply_password_panes no
    say "Restored Users & Groups and Privacy & Security to standard password prompt"
  fi
}

cmd_enable_admin() {
  need_root
  # --app-tested: the menu bar app ran both self-check tests itself, in the user's desktop session (an elevated
  # osascript context has no desktop, so dialogs from here would be invisible), and asks for no second self-check.
  if [[ -z "${APP_TESTED:-}" ]]; then
    [[ -f "$DATA/admin-test-passed" ]] || die "run 'sudo $0 admin-test' first (it must pass)"
  fi
  [[ -d "$AUTHPLUGIN" ]] || die "plugin missing; run admin-test again"
  local user; user="$(target_user)"
  mkdir -p "$AUTHDB_BACKUP"; chmod 700 "$AUTHDB_BACKUP"
  local r
  for r in "${ADMIN_RIGHTS[@]}"; do
    if [[ ! -f "$AUTHDB_BACKUP/$r.plist" ]]; then           # first enable: keep the pristine definition
      security authorizationdb read "$r" > "$AUTHDB_BACKUP/$r.plist" 2>/dev/null || die "could not back up $r"
    fi
  done
  local x
  for x in "${RETIRED_RIGHTS[@]}"; do   # undo an older version that switched these
    [[ -f "$AUTHDB_BACKUP/$x.plist" ]] && security authorizationdb write "$x" < "$AUTHDB_BACKUP/$x.plist" >/dev/null 2>&1 \
      && say "restored $x (keeps Apple's standard definition)"
  done
  local eligible=()
  for r in "${ADMIN_RIGHTS[@]}"; do                         # only plain "authenticate an admin" rules
    local cls grp
    cls=$(/usr/libexec/PlistBuddy -c "Print :class" "$AUTHDB_BACKUP/$r.plist" 2>/dev/null || true)
    grp=$(/usr/libexec/PlistBuddy -c "Print :group" "$AUTHDB_BACKUP/$r.plist" 2>/dev/null || true)
    if [[ "$cls" == user && "$grp" == admin ]]; then eligible+=("$r"); else warn "skipping $r (class '$cls', group '$grp')"; fi
  done
  say "Original definitions backed up to $AUTHDB_BACKUP"
  for r in "${eligible[@]}"; do    # Apple's definition unchanged (allow-root, timeout, shared, group) + our dialog
    with_mechanisms "$AUTHDB_BACKUP/$r.plist" | security authorizationdb write "$r" >/dev/null 2>&1 \
      || { cmd_disable_admin; die "writing $r failed; restored"; }
    [[ "$(security authorizationdb read "$r" 2>/dev/null | grep -c 'YogaFPAuth:')" == 2 ]] \
      || { cmd_disable_admin; die "$r was not stored as expected; restored"; }
  done
  if [[ -n "${ALL_PANES:-}" ]] || user_has_unlock_cred "$user"; then
    apply_password_panes yes
    eligible+=("${NEEDS_PASSWORD_RIGHTS[@]}")
  else
    apply_password_panes no
  fi
  if [[ -n "${APP_TESTED:-}" ]]; then
    say "Enabled for ${#eligible[@]} admin prompts (tested by the YogaFP app): ${eligible[*]}"
    return 0
  fi
  say "Self-check: an admin request appears now - touch the sensor (or use your password)."
  touch "$AUTHLOG"; local off; off=$(stat -f %z "$AUTHLOG")
  local res; res="$(sudo -u "$user" "$SELFCHECK" system.privilege.admin 2>&1 || true)"; echo "    -> $res"
  if [[ "$res" != granted ]] || ! authlog_since "$off" | grep -q "grant: .* accepted"; then
    warn "self-check failed ($res); restoring the original definitions"
    cmd_disable_admin
    exit 1
  fi
  say "Enabled for ${#eligible[@]} admin prompts: ${eligible[*]}"
  say "Your password always works in the dialog."
  say "Undo anytime with: sudo $0 disable-admin   (sudo with your password always works)"
}

cmd_disable_admin() {
  need_root
  local r n=0
  for r in "${ADMIN_RIGHTS[@]}" "${NEEDS_PASSWORD_RIGHTS[@]}" "${RETIRED_RIGHTS[@]}"; do
    if [[ -f "$AUTHDB_BACKUP/$r.plist" ]]; then
      security authorizationdb write "$r" < "$AUTHDB_BACKUP/$r.plist" >/dev/null 2>&1 && n=$((n+1)) || warn "could not restore $r"
    fi
  done
  security authorizationdb remove "$TEST_RIGHT" >/dev/null 2>&1 || true
  say "restored $n admin-dialog definition(s)"
}

cmd_enable_vhid() {
  need_root
  local pkg="${VHID_PKG:-}" tmp=""
  if [[ ! -x "$VHID_MGR" || ! -x "$VHID_DAEMON" ]]; then
    if [[ -z "$pkg" ]]; then
      tmp="$(mktemp -d)"
      pkg="$tmp/Karabiner-DriverKit-VirtualHIDDevice-${VHID_VERSION}.pkg"
      say "Downloading Karabiner-DriverKit-VirtualHIDDevice v${VHID_VERSION}..."
      curl -fsSL "$VHID_PKG_URL" -o "$pkg" || { rm -rf "$tmp"; die "download failed (pass --pkg FILE for offline install)"; }
    else
      [[ -f "$pkg" ]] || die "no such pkg: $pkg"
    fi
    [[ "$(shasum -a 256 "$pkg" | cut -d' ' -f1)" == "$VHID_PKG_SHA256" ]] \
      || { [[ -n "$tmp" ]] && rm -rf "$tmp"; die "VirtualHIDDevice pkg SHA-256 mismatch"; }
    say "Installing Karabiner-DriverKit-VirtualHIDDevice v${VHID_VERSION}..."
    installer -pkg "$pkg" -target / || { [[ -n "$tmp" ]] && rm -rf "$tmp"; die "installer failed"; }
    [[ -n "$tmp" ]] && rm -rf "$tmp"
  else
    say "Karabiner-DriverKit-VirtualHIDDevice is already installed"
  fi

  if ! defaults read /Library/Preferences/com.apple.keyboardtype keyboardtype 2>/dev/null | grep -q '"10203-5824-33"'; then
    defaults write /Library/Preferences/com.apple.keyboardtype keyboardtype -dict-add "10203-5824-33" -int 40 2>/dev/null || true
  fi

  local vplist_src=""
  if [[ -f "$HERE/launchd/com.yogafp.vhid-daemon.plist" ]]; then
    vplist_src="$HERE/launchd/com.yogafp.vhid-daemon.plist"
  elif [[ -f "$PREFIX/com.yogafp.vhid-daemon.plist" ]]; then
    vplist_src="$PREFIX/com.yogafp.vhid-daemon.plist"
  fi
  if [[ -n "$vplist_src" && -x "$VHID_DAEMON" ]]; then
    say "Starting VirtualHIDDevice Daemon ($VHID_LABEL)..."
    launchctl bootout system/$VHID_LABEL 2>/dev/null || true
    cp "$vplist_src" "$VHID_PLIST"
    chown root:wheel "$VHID_PLIST"; chmod 644 "$VHID_PLIST"
    launchctl bootstrap system "$VHID_PLIST"
  fi

  if [[ -x "$VHID_MGR" ]]; then
    say "Activating VirtualHIDDevice Driver Extension..."
    "$VHID_MGR" activate || true
  fi
  for _ in $(seq 1 16); do
    [[ -S "$VHID_SOCK" ]] && break
    sleep 0.25
  done
  local vhid_ok=1
  if [[ -S "$SOCK" && -x "$BIN" ]]; then
    "$BIN" status 2>/dev/null | grep -q '"vhid_ready": true' && vhid_ok=0
  elif [[ -x "$PREFIX/yogafp-vhid" ]]; then
    "$PREFIX/yogafp-vhid" --check >/dev/null 2>&1 && vhid_ok=0
  fi
  if [[ "$vhid_ok" -eq 0 ]]; then
    say "Virtual HID keyboard is active and ready!"
  else
    warn "Virtual HID keyboard is installed, waiting for Driver Extension approval."
    echo "    Open: System Settings -> General -> Login Items & Extensions -> Driver Extensions"
    echo "    Enable: .Karabiner-VirtualHIDDevice-Manager, then re-run: sudo $0 vhid-status"
  fi
}

cmd_vhid_status() {
  if [[ -S "$SOCK" && -x "$BIN" ]]; then
    local st
    if st="$("$BIN" status 2>/dev/null)"; then
      echo "$st" | "$PREFIX/runtime/bin/python3" -c 'import sys, json; d=json.load(sys.stdin); print(json.dumps({"vhid_installed": d.get("vhid_installed"), "vhid_ready": d.get("vhid_ready"), "vhid_reason": d.get("vhid_reason")}))' 2>/dev/null || echo "$st"
      echo "$st" | grep -q '"vhid_ready": true'
      return $?
    fi
  fi
  if [[ -x "$PREFIX/yogafp-vhid" ]]; then
    "$PREFIX/yogafp-vhid" --check || true
  else
    echo "yogafp-vhid not installed"
    return 1
  fi
}

cmd_status() {
  echo "sensor on USB:    $(sensor_present && echo yes || echo no)"
  echo "daemon:           $([[ -S "$SOCK" ]] && echo running || echo 'not running')"
  echo "sudo fingerprint: $([[ -f "$SUDO_LOCAL" ]] && grep -qF "$PAMMOD" "$SUDO_LOCAL" && echo enabled || echo disabled)"
  [[ -S "$SOCK" ]] && "$BIN" status || true
}

cmd="${1:-}"; shift || true
while [[ $# -gt 0 ]]; do
  case "$1" in
    --fwext) FWEXT="$2"; shift 2 ;;
    --lenovo-exe) LENOVO_EXE="$2"; shift 2 ;;
    --purge) PURGE=--purge; shift ;;
    --user) OPT_USER="$2"; shift 2 ;;
    --app-tested) APP_TESTED=1; shift ;;
    --all-panes) ALL_PANES=1; shift ;;
    --pkg) VHID_PKG="$2"; shift 2 ;;
    *) die "unknown option $1" ;;
  esac
done
case "$cmd" in
  install) cmd_install ;;
  enable-sudo) cmd_enable_sudo ;;
  disable-sudo) cmd_disable_sudo ;;
  enable-vhid) cmd_enable_vhid ;;
  vhid-status) cmd_vhid_status ;;
  uninstall) cmd_uninstall "${PURGE:-}" ;;
  update) cmd_update ;;
  admin-test) cmd_admin_test ;;
  admin-test-define) cmd_admin_test_define ;;
  admin-test-remove) cmd_admin_test_remove ;;
  enable-admin) cmd_enable_admin ;;
  disable-admin) cmd_disable_admin ;;
  sync-admin-panes) cmd_sync_admin_panes ;;
  status) cmd_status ;;
  *) sed -n '2,12p' "$0"; exit 1 ;;
esac
