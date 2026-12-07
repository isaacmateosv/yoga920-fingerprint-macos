"""Virtual HID keyboard bridge using Karabiner-DriverKit-VirtualHIDDevice (v8.9.0, protocol v7)."""
import os, json, time, subprocess
from yogafp import core

VHID_APP = '/Applications/.Karabiner-VirtualHIDDevice-Manager.app'
VHID_SOCK = '/Library/Application Support/org.pqrs/tmp/rootonly/karabiner_virtual_hid_device_service.sock'
VHID_HELPER_PATHS = (
    '/usr/local/libexec/yoga-fp/yogafp-vhid',
    os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), 'vhid', 'yogafp-vhid'),
)


class VirtualHID:
    def __init__(self, helper_path=None, runner=None):
        self.helper_path = helper_path
        self.runner = runner or subprocess.run
        self._cache = (0.0, None)

    def helper(self):
        candidates = [self.helper_path] if self.helper_path else list(VHID_HELPER_PATHS)
        return next((p for p in candidates if p and os.path.isfile(p) and os.access(p, os.X_OK)), None)

    def installed(self):
        return os.path.exists(VHID_APP) or os.path.exists(VHID_SOCK)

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

    def type_secret(self, secret, press_enter=True, clear_first=False):
        if not isinstance(secret, str) or not secret:
            raise core.FPError('empty secret')
        h = self.helper()
        if not h:
            raise core.FPError('Virtual HID helper missing')
        args = [h, '--type']
        if press_enter:
            args.append('--enter')
        if clear_first:
            args.append('--clear-first')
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
