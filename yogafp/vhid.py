"""Virtual HID keyboard bridge using Karabiner-DriverKit-VirtualHIDDevice (v8.9.0, protocol v7)."""
import os, re, pwd, json, time, atexit, select, logging, plistlib, threading, subprocess
from yogafp import core

log = logging.getLogger('yogafpd')

_LAYOUT_RE = re.compile(r'^[A-Za-z0-9._ -]{1,128}$')
KEYBOARDTYPE_PLIST = '/Library/Preferences/com.apple.keyboardtype.plist'


def _vhid_kbd_type(plist_path=KEYBOARDTYPE_PLIST):
    try:
        with open(plist_path, 'rb') as f:
            data = plistlib.load(f)
        val = (data.get('keyboardtype') or {}).get('10203-5824-33')
        if isinstance(val, int) and val > 0:
            return val
    except Exception:
        pass
    return 40


def _hitoolbox_layout(uid=None):
    try:
        home = pwd.getpwuid(int(uid)).pw_dir if uid is not None else os.path.expanduser('~')
        path = os.path.join(home, 'Library', 'Preferences', 'com.apple.HIToolbox.plist')
        with open(path, 'rb') as f:
            data = plistlib.load(f)
        sources = data.get('AppleSelectedInputSources') or []
        if isinstance(sources, list):
            for src in sources:
                if not isinstance(src, dict):
                    continue
                if src.get('InputSourceKind') not in (None, 'Keyboard Layout'):
                    continue
                cand = src.get('Input Source ID') or src.get('KeyboardLayout Name')
                if isinstance(cand, str) and _LAYOUT_RE.fullmatch(cand.strip()):
                    return cand.strip()
        cur = data.get('AppleCurrentKeyboardLayoutInputSourceID')
        if isinstance(cur, str) and _LAYOUT_RE.fullmatch(cur.strip()):
            return cur.strip()
    except Exception:
        pass
    return None

VHID_APP = '/Applications/.Karabiner-VirtualHIDDevice-Manager.app'
VHID_SOCK = '/Library/Application Support/org.pqrs/tmp/rootonly/karabiner_virtual_hid_device_service.sock'
VHID_HELPER_PATHS = (
    '/usr/local/libexec/yoga-fp/yogafp-vhid',
    os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), 'vhid', 'yogafp-vhid'),
)


class VirtualHID:
    def __init__(self, helper_path=None, runner=None, sock_path=None, use_serve=None):
        self.helper_path = helper_path
        self.runner = runner or subprocess.run
        self.sock_path = sock_path or VHID_SOCK
        self._use_serve = (runner is None) if use_serve is None else bool(use_serve)
        self._cache = (0.0, None)
        self._lock = threading.Lock()
        self._proc = None
        self._closed = False
        if self._use_serve:
            atexit.register(self.close)

    def helper(self):
        candidates = [self.helper_path] if self.helper_path else list(VHID_HELPER_PATHS)
        return next((p for p in candidates if p and os.path.isfile(p) and os.access(p, os.X_OK)), None)

    def installed(self):
        return os.path.exists(VHID_APP) or os.path.exists(self.sock_path)

    def _kill_proc_locked(self):
        proc = self._proc
        self._proc = None
        if proc is None:
            return
        for stream in (proc.stdin, proc.stdout):
            if stream is not None:
                try:
                    stream.close()
                except OSError:
                    pass
        if proc.poll() is None:
            try:
                proc.kill()
            except OSError:
                pass
        try:
            proc.wait(timeout=1.0)
        except Exception:
            pass

    def close(self):
        with self._lock:
            self._closed = True
            proc = self._proc
            if proc is not None and proc.poll() is None and proc.stdin is not None:
                try:
                    proc.stdin.write(b'QUIT\n')
                    proc.stdin.flush()
                    proc.wait(timeout=1.0)
                except Exception:
                    pass
            self._kill_proc_locked()

    def _ensure_proc_locked(self):
        if self._closed:
            return None
        if self._proc is not None:
            if self._proc.poll() is None:
                return self._proc
            self._kill_proc_locked()
        h = self.helper()
        if not h or not os.path.exists(self.sock_path):
            return None
        try:
            self._proc = subprocess.Popen(
                [h, '--serve', '--socket', self.sock_path],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                bufsize=0,
                close_fds=True,
            )
            return self._proc
        except OSError:
            self._proc = None
            return None

    def _serve_exchange(self, payload_bytes, timeout=5.0):
        with self._lock:
            is_fresh = self._proc is None or self._proc.poll() is not None
            proc = self._ensure_proc_locked()
            if proc is None or proc.stdin is None or proc.stdout is None:
                return None
            eff_timeout = max(timeout, 8.0) if is_fresh else timeout
            try:
                proc.stdin.write(payload_bytes)
                proc.stdin.flush()
                fd = proc.stdout.fileno()
                deadline = time.monotonic() + eff_timeout
                buf = bytearray()
                while True:
                    rem = deadline - time.monotonic()
                    if rem <= 0:
                        self._kill_proc_locked()
                        return None
                    rlist, _, _ = select.select([fd], [], [], rem)
                    if not rlist:
                        self._kill_proc_locked()
                        return None
                    chunk = os.read(fd, 4096)
                    if not chunk:
                        self._kill_proc_locked()
                        return None
                    buf.extend(chunk)
                    nl = buf.find(b'\n')
                    if nl >= 0:
                        line = bytes(buf[:nl]).decode('utf-8', 'replace').strip()
                        return json.loads(line or '{}')
            except Exception:
                self._kill_proc_locked()
                return None

    def status(self, force=False):
        now = time.time()
        if not force and self._cache[1] is not None and now - self._cache[0] < 4.0:
            return dict(self._cache[1])
        inst = self.installed()
        h = self.helper()
        if not h:
            res = {'vhid_installed': inst, 'vhid_ready': False, 'vhid_reason': 'helper_missing'}
            self._cache = (now, res)
            return dict(res)
        if not inst:
            res = {'vhid_installed': False, 'vhid_ready': False, 'vhid_reason': 'not_installed'}
            self._cache = (now, res)
            return dict(res)
        if self._use_serve:
            if not os.path.exists(self.sock_path):
                with self._lock:
                    self._kill_proc_locked()
                info = {'connected': False}
            else:
                info = self._serve_exchange(b'STATUS\n', timeout=4.0)
                if info is None:
                    info = self._serve_exchange(b'STATUS\n', timeout=4.0) or {}
        else:
            try:
                r = self.runner([h, '--check'], capture_output=True, text=True, timeout=4.0)
                info = json.loads((r.stdout or '{}').strip() or '{}')
            except Exception:
                info = {}
        ready = bool(info.get('keyboard_ready'))
        if ready:
            reason = 'ready'
        elif not info.get('connected'):
            reason = 'daemon_offline'
        elif info.get('version_mismatched'):
            reason = 'version_mismatched'
        elif not info.get('driver_activated'):
            reason = 'driver_not_approved'
        else:
            reason = 'not_ready'
        res = {'vhid_installed': True, 'vhid_ready': ready, 'vhid_reason': reason}
        self._cache = (now, res)
        return dict(res)

    def is_ready(self):
        return bool(self.status()['vhid_ready'])

    def get_layout_info(self, uid=None, fallback_layout=None, fallback_caps=None):
        kbd_type = _vhid_kbd_type()
        caps = fallback_caps if fallback_caps in (0, 1) else None
        if isinstance(fallback_layout, str) and _LAYOUT_RE.fullmatch(fallback_layout.strip()):
            return fallback_layout.strip(), kbd_type, caps

        layout_id = _hitoolbox_layout(uid)
        if not layout_id and (os.geteuid() != 0 or uid in (None, 0)):
            h = self.helper()
            if h:
                try:
                    r = self.runner([h, '--layout-info'], capture_output=True, text=True, timeout=2.0)
                    stderr = r.stderr or ''
                    if r.returncode == 0 and 'Connection Invalid' not in stderr:
                        info = json.loads((r.stdout or '{}').strip() or '{}')
                        lid = info.get('layout_id')
                        if isinstance(lid, str) and _LAYOUT_RE.fullmatch(lid.strip()):
                            layout_id = lid.strip()
                        if caps is None and info.get('caps') in (0, 1):
                            caps = int(info['caps'])
                except Exception:
                    pass
        return layout_id or '', kbd_type, caps

    def type_secret(self, secret, press_enter=True, clear_first=False, uid=None, layout_id=None, caps=None):
        if not isinstance(secret, str) or not secret:
            raise core.FPError('empty secret')
        h = self.helper()
        if not h:
            raise core.FPError('Virtual HID helper missing')
        if self._use_serve:
            raw = secret.encode('utf-8')
            if not (1 <= len(raw) <= 1024):
                raise core.FPError('secret length out of range')
            eff_layout, kbd_type, eff_caps = self.get_layout_info(
                uid=uid, fallback_layout=layout_id, fallback_caps=caps)
            log.info('vhid type_secret layout=%r kbd_type=%d caps=%s enter=%s clear=%s',
                     eff_layout or 'default-us', kbd_type, eff_caps, press_enter, clear_first)
            caps_arg = -1 if eff_caps is None else (1 if eff_caps else 0)
            if eff_layout:
                header = f'TYPE {1 if press_enter else 0} {1 if clear_first else 0} {caps_arg} {len(raw)} {kbd_type} {eff_layout}\n'.encode('ascii')
            else:
                header = f'TYPE {1 if press_enter else 0} {1 if clear_first else 0} {caps_arg} {len(raw)}\n'.encode('ascii')
            payload = header + raw
            resp = self._serve_exchange(payload, timeout=15.0)
            if resp is None:
                resp = self._serve_exchange(payload, timeout=15.0)
            if resp is None:
                raise core.FPError('Virtual HID typing failed')
            if not resp.get('ok'):
                raise core.FPError(resp.get('error') or 'Virtual HID typing failed')
            return True
        args = [h, '--type']
        if press_enter:
            args.append('--enter')
        if clear_first:
            args.append('--clear-first')
        if isinstance(layout_id, str) and _LAYOUT_RE.fullmatch(layout_id.strip()):
            args.extend(['--layout', layout_id.strip(), '--kbd-type', str(_vhid_kbd_type())])
        if caps in (0, 1):
            args.append(f'--caps={int(caps)}')
        r = self.runner(args, input=secret.encode('utf-8'), capture_output=True, timeout=15.0)
        if r.returncode != 0:
            err = (r.stderr or b'').decode('utf-8', 'replace').strip()
            raise core.FPError(err or 'Virtual HID typing failed')
        return True

    def _session_flag(self, flag, uid=None):
        h = self.helper()
        if not h:
            return None
        cmd = [h, flag]
        if os.geteuid() == 0 and uid is not None and int(uid) != 0:
            cmd = ['/bin/launchctl', 'asuser', str(int(uid)), h, flag]
        try:
            r = self.runner(cmd, capture_output=True, timeout=2.0)
            if r.returncode == 0:
                return True
            if r.returncode == 1:
                return False
            return None
        except Exception:
            return None

    def is_screen_locked(self, uid=None):
        return self._session_flag('--is-locked', uid=uid)

    def is_secure_input(self, uid=None):
        return self._session_flag('--is-secure-input', uid=uid)

    def is_verified_secure_target(self, uid=None):
        return self._session_flag('--verify-secure-target', uid=uid)
