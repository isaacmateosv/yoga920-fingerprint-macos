"""yogafpd - root fingerprint service for the Synaptics 06cb:0081 (Lenovo Yoga 920) on macOS.

Protocol: JSON lines over a UNIX socket. The client sends one request line; the daemon streams
event lines and finishes with {"done": true, "ok": bool, ...}. Closing the socket cancels.

Authorization (caller identity comes from the kernel via LOCAL_PEERCRED, never from the request):
  status                      anyone
  verify                      own uid; root may name any uid (the sudo PAM module runs as root)
  enroll / add / delete       root (for any uid), or a user for their own uid when either
                                - root granted an enrollment window (grant_enroll), or
                                - they first pass a fingerprint verify in the same request
  grant_enroll, setup         root only
  watch                       a user gets live events of PAM authentications for their own uid
                              (the menu bar app shows a "touch the sensor / use password" panel)
  cancel_auth                 the target user (or root) can cancel a running PAM verify -> password
                              (cancel only ever denies; it can never approve)
Failed verifies are rate limited per uid.
"""
import os, re, sys, json, time, ctypes, select, socket, struct, threading, logging, signal

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))                                  # yogafp package
sys.path.insert(0, os.environ.get('YOGAFP_VALIDITY_SRC', os.path.join(os.path.dirname(HERE), 'vendor')))

from yogafp import core, vhid as vhid_mod, __version__ as VERSION

SOCK = os.environ.get('YOGAFP_SOCKET', '/var/run/yogafpd.sock')
DATA = os.environ.get('YOGAFP_DATA', '/Library/Application Support/yoga-fp')

GRANT_SECONDS = 300
FAIL_WINDOW, FAIL_MAX, LOCKOUT = 120, 5, 60
CRED_FAIL_WINDOW, CRED_FAIL_MAX, CRED_LOCKOUT = 300, 5, 60
PASSWORD_MAX_AGE = 48 * 3600     # like Touch ID: fingerprint needs a password within the last 48 h
HISTORY_MAX = 25
TEMPLATE_CACHE_TTL = 300         # root-RAM template cache (cleared on mutation, lockout, or 5 min idle)
MAX_CONCURRENT_CONNS = 32
MAX_WATCHERS_PER_UID = 8
FINGER_NAME_RE = re.compile(r'^[A-Za-z0-9 _.-]{1,32}$')
TRUSTED_UNLOCK_BINS = ('/Applications/YogaFP.app/Contents/MacOS/YogaFP',)

log = logging.getLogger('yogafpd')

SOL_LOCAL, LOCAL_PEERCRED, LOCAL_PEERPID = 0, 1, 2


def peer_uid(conn):
    raw = conn.getsockopt(SOL_LOCAL, LOCAL_PEERCRED, 4 + 4 + 2 + 2 + 16 * 4)
    version, uid = struct.unpack_from('<II', raw)
    return uid


def peer_pid(conn):
    try:
        return struct.unpack('<i', conn.getsockopt(SOL_LOCAL, LOCAL_PEERPID, 4))[0]
    except OSError:
        return -1


_libsystem = ctypes.CDLL('/usr/lib/libSystem.B.dylib')
_libsystem.proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
_libsystem.proc_pidpath.restype = ctypes.c_int
_libsystem.csops.argtypes = [ctypes.c_int, ctypes.c_uint, ctypes.c_void_p, ctypes.c_size_t]
_libsystem.csops.restype = ctypes.c_int

CS_OPS_STATUS = 0
CS_VALID = 0x00000001
CS_RESTRICT = 0x00000800
CS_RUNTIME = 0x00010000
CS_DEBUGGED = 0x10000000


def peer_exe_path(pid):
    if pid <= 0:
        return None
    buf = ctypes.create_string_buffer(4096)
    n = _libsystem.proc_pidpath(int(pid), buf, len(buf))
    if n <= 0:
        return None
    return os.path.realpath(buf.value.decode('utf-8', 'replace'))


def peer_cs_flags(pid):
    if pid <= 0:
        return None
    flags = ctypes.c_uint32(0)
    if _libsystem.csops(int(pid), CS_OPS_STATUS, ctypes.byref(flags), ctypes.sizeof(flags)) != 0:
        return None
    return int(flags.value)


def cs_flags_trusted(flags):
    return (flags is not None
            and (flags & CS_VALID) != 0
            and (flags & (CS_RUNTIME | CS_RESTRICT)) != 0
            and (flags & CS_DEBUGGED) == 0)


def is_trusted_unlock_caller(caller, pid):
    if caller == 0:
        return True
    exe = peer_exe_path(pid)
    if not exe or exe not in TRUSTED_UNLOCK_BINS:
        return False
    try:
        st = os.stat(exe)
        if not (st.st_uid == 0 and (st.st_mode & 0o022) == 0):
            return False
    except OSError:
        return False
    return cs_flags_trusted(peer_cs_flags(pid))


class Daemon:
    def __init__(self, store=None, sensor=None, async_adapt=False, password_verifier=None, creds=None, vhid=None,
                 caller_verifier=None):
        self.store = store or core.Store(DATA)
        self.creds = creds or core.CredStore(self.store)
        self.password_verifier = password_verifier or core.verify_od_password
        self.vhid = vhid or vhid_mod.VirtualHID()
        self.caller_verifier = caller_verifier or is_trusted_unlock_caller
        self.sensor = sensor
        self.async_adapt = async_adapt
        self.lock = threading.Lock()
        self._adapt_lock = threading.Lock()
        self._conn_sem = threading.BoundedSemaphore(MAX_CONCURRENT_CONNS)
        self.grants = {}           # uid -> expiry
        self.fails = {}            # uid -> [timestamps]
        self.locked_until = {}
        self.cred_fails = {}       # uid -> [timestamps]
        self.cred_locked_until = {}
        self.watchers = {}         # id -> (uid, emit)
        self.wlock = threading.Lock()
        self.auth = None           # running PAM verify: {'id', 'uid', 'service', 'cancel': Event}
        self._auth_seq = 0
        self._ui_cancel = None     # running non-privileged verify cancel Event (preemptible by sudo/admin)
        self._mosaics = {}         # uid -> (template mtime, clusters)
        self._meta_cache = {}      # uid -> (template key, finger_names, finger_details)
        self._tpl_cache = {}       # uid -> (template key, loaded_ts, samples, labels, guided, pre_rs)
        self._hit_order = {}       # uid -> list of sample indices ordered by most recent match
        self._present_cache = (0.0, None)   # (ts, bool) for USB presence when sensor is not yet ready
        self.history = {}          # uid -> recent auth/management events (in memory only, no biometrics)
        self.password_at = {}      # uid -> last successful password authentication (sudo / admin dialog)
        self.password_required = set()   # uids that must use their password once (e.g. after 5 failures)
        self.matches = {}          # one-time nonce -> (uid, time): proof of a real match for the auth plugin
        self.mlock = threading.Lock()

    MATCH_TTL = 20

    def invalidate_uid_cache(self, uid):
        self._meta_cache.pop(uid, None)
        self._tpl_cache.pop(uid, None)
        self._hit_order.pop(uid, None)

    def load_meta_cached(self, uid):
        """Short-lived root-RAM cache of decrypted templates + precomputed RootSIFT descriptors."""
        p = self.store.path(uid)
        try:
            st = os.stat(p)
        except FileNotFoundError:
            self.invalidate_uid_cache(uid)
            raise core.FPError('no fingerprint enrolled for uid %d' % uid)
        key = (st.st_mtime_ns, st.st_size)
        now = time.time()
        c = self._tpl_cache.get(uid)
        if c and c[0] == key and now - c[1] <= TEMPLATE_CACHE_TTL:
            return c[2], c[3], c[4], c[5]
        samples, labels, guided = self.store.load_meta(uid)
        pre_rs = [core._rootsift(de) for _, de in samples]
        self._tpl_cache[uid] = (key, now, samples, labels, guided, pre_rs)
        return samples, labels, guided, pre_rs

    def bump_hit_order(self, uid, idx, total):
        if idx < 0 or idx >= total:
            return
        cur = [i for i in self._hit_order.get(uid, []) if 0 <= i < total and i != idx]
        cur.insert(0, idx)
        self._hit_order[uid] = cur[:total]

    def record_history(self, uid, service, outcome, finger=None):
        ev = {'ts': int(self.now()), 'service': str(service), 'outcome': str(outcome)}
        if finger:
            ev['finger'] = str(finger)
        h = self.history.setdefault(uid, [])
        h.insert(0, ev)
        del h[HISTORY_MAX:]

    def finger_summary(self, uid):
        """Cached per-finger summary keyed by template mtime, so `status` avoids Keychain + AES + np.load."""
        p = self.store.path(uid)
        try:
            st = os.stat(p)
        except FileNotFoundError:
            self._meta_cache.pop(uid, None)
            return [], []
        key = (st.st_mtime_ns, st.st_size)
        cached = self._meta_cache.get(uid)
        if cached and cached[0] == key:
            return cached[1], cached[2]
        _, labels, guided = self.store.load_meta(uid)
        names = list(dict.fromkeys(labels))
        details = [
            {'name': name,
             'guided': sum(1 for l, g in zip(labels, guided) if l == name and g),
             'learned': sum(1 for l, g in zip(labels, guided) if l == name and not g)}
            for name in names
        ]
        self._meta_cache[uid] = (key, names, details)
        return names, details

    def sensor_present_cached(self):
        s = self.sensor
        if s is None:
            return None
        if s.ready:
            return True
        now = time.time()
        if now - self._present_cache[0] < 5.0 and self._present_cache[1] is not None:
            return self._present_cache[1]
        val = s.present()
        self._present_cache = (now, val)
        return val

    def notify_status(self, uid):
        self.broadcast(uid, {'event': 'status_changed'})

    def record_match(self, nonce, uid):
        if not nonce:
            return
        with self.mlock:
            now = time.time()
            for k in [k for k, (_, t) in self.matches.items() if now - t > self.MATCH_TTL]:
                del self.matches[k]
            self.matches[nonce] = (uid, now)

    def broadcast(self, uid, obj):
        with self.wlock:
            targets = [e for (u, e) in self.watchers.values() if u == uid or u == 0]
        for e in targets:
            e(obj)

    # ------------------------------------------------------------ helpers
    def config_path(self):
        return os.path.join(self.store.root, 'config.json')

    def _config(self):
        p = self.config_path()
        try:
            st = os.stat(p)
        except FileNotFoundError:
            return {}
        if st.st_uid != 0 and os.geteuid() == 0:
            log.warning('ignoring %s: not owned by root', p)
            return {}
        try:
            return json.load(open(p))
        except Exception as e:
            log.warning('bad config.json (%s)', e)
            return {}

    def method(self):
        m = self._config().get('method', 'best')
        return m if m in ('best', 'mosaic') else 'best'

    def mosaic(self, uid, samples):
        """Assembled template, cached until the enrollment file changes."""
        key = os.path.getmtime(self.store.path(uid))
        c = self._mosaics.get(uid)
        if c and c[0] == key:
            return c[1]
        m = core.build_mosaic(samples)
        self._mosaics[uid] = (key, m)
        log.info('assembled template uid=%d: %s', uid, core.mosaic_stats(m))
        return m

    def scores(self, uid, ft, samples):
        best, top = core.score(ft, samples)
        mos = core.score_mosaic(ft, self.mosaic(uid, samples))
        return best, top, mos

    def threshold(self):
        """Root-only config (<data>/config.json, {"threshold": N}); read on every verify, no restart needed."""
        try:
            p = self.config_path()
            st = os.stat(p)
            if st.st_uid != 0 and os.geteuid() == 0:
                log.warning('ignoring %s: not owned by root', p)
                return core.THRESHOLD
            t = int(json.load(open(p)).get('threshold', core.THRESHOLD))
            return max(core.THRESHOLD_MIN[self.method()], min(60, t))
        except FileNotFoundError:
            return core.THRESHOLD
        except Exception as e:
            log.warning('bad config.json (%s); using default threshold', e)
            return core.THRESHOLD

    def get_sensor(self):
        if self.sensor is None:
            self.sensor = core.Sensor()
        return self.sensor

    def rate_limited(self, uid):
        return time.time() < self.locked_until.get(uid, 0)

    # ------------------------------------------------------------ password policy (as Touch ID does)
    def now(self):
        return time.time()

    def login_time(self, uid):
        """When uid took ownership of the console = when they logged in with their password (FileVault: no
        auto-login). After a restart this is the first password of the boot."""
        try:
            st = os.stat('/dev/console')
            return st.st_ctime if st.st_uid == uid else 0
        except OSError:
            return 0

    def last_password(self, uid):
        return max(self.password_at.get(uid, 0), self.login_time(uid))

    def policy_block(self, uid):
        """Reason the fingerprint may not be used right now, or None."""
        if uid in self.password_required:
            return 'password required after too many failed fingerprint attempts'
        if self.now() - self.last_password(uid) > PASSWORD_MAX_AGE:
            return 'password required (not used in the last 48 hours)'
        return None

    def note_password(self, uid):
        self.password_at[uid] = self.now()
        self.password_required.discard(uid)
        self.fails.pop(uid, None)
        self.locked_until.pop(uid, None)

    def note_result(self, uid, ok):
        if ok:
            self.fails.pop(uid, None)
            return
        now = time.time()
        f = [t for t in self.fails.get(uid, []) if now - t < FAIL_WINDOW] + [now]
        self.fails[uid] = f
        if len(f) >= FAIL_MAX:
            self.locked_until[uid] = now + LOCKOUT
            self.fails[uid] = []
            self.password_required.add(uid)
            self._tpl_cache.pop(uid, None)
            log.warning('uid %d locked out for %ds after %d failed verifies', uid, LOCKOUT, FAIL_MAX)

    def adapt(self, uid, ft, score_, finger=None):
        """Add a certain match that covers new area to the template (encrypted), within the caps."""
        with self._adapt_lock:
            try:
                if score_ >= core.ADAPT_NOVEL_MAX * len(ft[0]):
                    return                                    # mostly a repeat of something already enrolled
                samples, labels, guided = self.store.load_meta(uid)
                if finger is None or finger not in labels:
                    finger = labels[max(range(len(samples)), key=lambda i: core.inliers(ft, samples[i]))]
                samples, labels, guided = samples + [ft], labels + [finger], guided + [False]
                learned = [i for i in range(len(samples)) if labels[i] == finger and not guided[i]]
                for i in reversed(learned[:-core.ADAPT_MAX_LEARNED] if len(learned) > core.ADAPT_MAX_LEARNED else []):
                    del samples[i], labels[i], guided[i]      # oldest learned of this finger go first
                self.store.save(uid, samples, labels=labels, guided=guided)
                self.invalidate_uid_cache(uid)
                log.info('template learned a new area uid=%d finger=%r (guided %d + learned %d)', uid, finger,
                         sum(1 for i in range(len(samples)) if labels[i] == finger and guided[i]),
                         sum(1 for i in range(len(samples)) if labels[i] == finger and not guided[i]))
            except Exception as e:
                log.warning('template adaptation skipped: %s', e)

    def do_verify(self, uid, cap, tries, timeout, learn=True, instant=False):
        block = self.policy_block(uid)
        if block:
            log.info('verify uid=%d refused: %s', uid, block)
            raise core.FPError(block)
        if self.rate_limited(uid):
            raise core.FPError('too many failed attempts; try again in a minute')
        samples, labels, _, pre_rs = self.load_meta_cached(uid)
        thr, method = self.threshold(), self.method()
        cap.take_blank(instant=instant)
        for i in range(tries):
            cap.emit({'event': 'place', 'msg': 'Touch the fingerprint sensor', 'try': i + 1, 'of': tries})
            ft = cap.probe(timeout)
            if ft is None:
                return False, 'timeout', None
            if method == 'mosaic':
                mos = core.score_mosaic(ft, self.mosaic(uid, samples))
                ok = mos >= thr
                best_idx = max(range(len(samples)), key=lambda k: core.inliers(ft, samples[k])) if ok else -1
                best = mos
                matched_finger = labels[best_idx] if best_idx >= 0 else None
                used = mos
            else:
                best, best_idx, ok, matched_finger = core.score_fast(
                    ft, samples, labels, thr, order=self._hit_order.get(uid), pre_rs=pre_rs)
                mos = 0
                used = best
            log.info('verify uid=%d try=%d/%d method=%s best=%d mosaic=%d threshold=%d keypoints=%d %s', uid,
                     i + 1, tries, method, best, mos, thr, len(ft[0]), 'MATCH' if ok else 'no-match')  # numbers only
            self.note_result(uid, ok)
            if ok:
                self.bump_hit_order(uid, best_idx, len(samples))
                cap.emit({'event': 'matched', 'finger': matched_finger})
                if learn and used >= core.ADAPT_FACTOR * thr and used < core.ADAPT_NOVEL_MAX * len(ft[0]):
                    if self.async_adapt:
                        threading.Thread(target=self.adapt, args=(uid, ft, best, matched_finger), daemon=True).start()
                    else:
                        self.adapt(uid, ft, best, matched_finger)
                return True, 'match', matched_finger
            cap.emit({'event': 'nomatch', 'msg': 'Not recognized - try again'})
            if self.rate_limited(uid) or uid in self.password_required:
                return False, 'locked', None
            if i + 1 < tries:
                cap.wait_lift(timeout=min(15, timeout))
        return False, 'nomatch', None

    # ------------------------------------------------------------ request handling
    def handle(self, req, caller, emit, cancelled, pid=-1):
        op = req.get('op')
        is_root = caller == 0
        uid = int(req.get('uid', caller)) if is_root else caller
        if not is_root and 'uid' in req and int(req['uid']) != caller:
            raise core.FPError('not allowed to act for another user')

        if op == 'status':
            s = self.sensor
            names, details = self.finger_summary(uid)
            now = self.now()
            lp = self.last_password(uid)
            recent_fails = [t for t in self.fails.get(uid, []) if now - t < FAIL_WINDOW]
            lock_rem = max(0, int(self.locked_until.get(uid, 0) - now))
            a = self.auth
            auth_active = bool(a and (is_root or a['uid'] == uid))
            return {'version': VERSION, 'uid': uid, 'enrolled': bool(names), 'threshold': self.threshold(),
                    'method': self.method(), 'threshold_min': dict(core.THRESHOLD_MIN),
                    'max_fingers': core.MAX_FINGERS, 'password_needed': self.policy_block(uid),
                    'password_age_s': (max(0, int(now - lp)) if lp else None),
                    'password_max_age_s': PASSWORD_MAX_AGE,
                    'failed_attempts': len(recent_fails), 'fail_max': FAIL_MAX,
                    'lockout_remaining_s': lock_rem,
                    'fingers': names, 'finger_details': details,
                    'history': list(self.history.get(uid, [])[:15]),
                    'sensor_present': self.sensor_present_cached(), 'sensor_ready': bool(s and s.ready),
                    'auth_active': auth_active,
                    'auth_id': (a['id'] if auth_active else None),
                    'auth_service': (a['service'] if auth_active else None),
                    'grant': self.grants.get(uid, 0) > time.time(),
                    'has_unlock_cred': self.creds.has(uid),
                    **self.vhid.status()}

        if op == 'history':
            return {'history': list(self.history.get(uid, []))}

        if op == 'watch':
            wid = object()
            with self.wlock:
                if sum(1 for (u, _) in self.watchers.values() if u == uid) >= MAX_WATCHERS_PER_UID:
                    raise core.FPError('too many active watchers')
                self.watchers[wid] = (uid, emit)
            try:
                emit({'event': 'watching'})
                a = self.auth
                if a and (uid == 0 or a['uid'] == uid):
                    emit({'event': 'auth_start', 'auth': a['service'], 'auth_id': a['id']})
                while not cancelled():
                    time.sleep(0.5)
            finally:
                with self.wlock:
                    self.watchers.pop(wid, None)
            return {}

        if op == 'cancel_auth':
            a = self.auth
            if a and (is_root or a['uid'] == caller):
                a['cancel'].set()
                return {'cancelled': True}
            return {'cancelled': False}

        if op == 'set_threshold':
            if not is_root:
                raise core.FPError('root only')
            cfg = dict(self._config())
            if 'method' in req:
                if req['method'] not in ('best', 'mosaic'):
                    raise core.FPError('method must be best or mosaic')
                cfg['method'] = req['method']
            m = cfg.get('method', 'best')
            if 'threshold' in req:
                t = int(req['threshold'])
                if not core.THRESHOLD_MIN[m] <= t <= 60:
                    raise core.FPError('threshold for %s must be between %d and 60' % (m, core.THRESHOLD_MIN[m]))
                cfg['threshold'] = t
            elif 'threshold' in cfg and cfg['threshold'] < core.THRESHOLD_MIN[m]:
                cfg['threshold'] = core.THRESHOLD_MIN[m]     # switching method never leaves an unsafe threshold
            tmp = self.config_path() + '.tmp'
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, 'w') as f:
                json.dump(cfg, f)
            os.replace(tmp, self.config_path())
            log.info('config set: %s', cfg)
            self.notify_status(uid)
            return cfg

        if op == 'password_ok':        # root only: PAM / auth plugin report a successful password authentication
            if not is_root:
                raise core.FPError('root only')
            self.note_password(uid)
            self.record_history(uid, 'password', 'ok')
            self.notify_status(uid)
            log.info('password authentication recorded for uid=%d', uid)
            return {'recorded': True}

        if op == 'consume_match':      # the auth plugin's root step: was there a real match for this nonce+uid?
            if not is_root:
                raise core.FPError('root only')
            nonce = str(req.get('nonce', ''))
            with self.mlock:
                entry = self.matches.pop(nonce, None)
            ok = bool(entry and entry[0] == uid and time.time() - entry[1] <= self.MATCH_TTL)
            log.info('consume_match uid=%d %s', uid, 'ok' if ok else 'rejected')
            res = {'valid': ok}
            if ok and req.get('include_cred') and self.creds.has(uid):
                try:
                    res['password'] = self.creds.load(uid)
                except core.FPError as e:
                    log.warning('consume_match cred load failed uid=%d: %s', uid, e)
            return res

        if op == 'set_cred':
            if not self.caller_verifier(caller, pid):
                log.warning('set_cred rejected for untrusted caller uid=%d pid=%d', caller, pid)
                raise core.FPError('unauthorized caller for set_cred')
            now = self.now()
            if now < self.cred_locked_until.get(uid, 0):
                raise core.FPError('too many wrong password attempts; try again in a minute')
            pw = req.get('password')
            if not isinstance(pw, str) or not pw or len(pw) > 256:
                raise core.FPError('password must be 1-256 characters')
            if not self.password_verifier(uid, pw):
                fails = [t for t in self.cred_fails.get(uid, []) if now - t < CRED_FAIL_WINDOW] + [now]
                self.cred_fails[uid] = fails
                if len(fails) >= CRED_FAIL_MAX:
                    self.cred_locked_until[uid] = now + CRED_LOCKOUT
                    self.cred_fails[uid] = []
                    log.warning('set_cred locked out for %ds uid=%d', CRED_LOCKOUT, uid)
                raise core.FPError('incorrect account password')
            self.cred_fails.pop(uid, None)
            self.cred_locked_until.pop(uid, None)
            self.creds.save(uid, pw)
            self.note_password(uid)
            self.record_history(uid, 'vault', 'saved')
            self.notify_status(uid)
            log.info('unlock credential saved for uid=%d', uid)
            return {'saved': True, 'has_unlock_cred': True}

        if op == 'clear_cred':
            if not self.caller_verifier(caller, pid):
                log.warning('clear_cred rejected for untrusted caller uid=%d pid=%d', caller, pid)
                raise core.FPError('unauthorized caller for clear_cred')
            self.creds.delete(uid)
            self.record_history(uid, 'vault', 'cleared')
            self.notify_status(uid)
            log.info('unlock credential cleared for uid=%d', uid)
            return {'cleared': True, 'has_unlock_cred': False}

        if op == 'grant_enroll':
            if not is_root:
                raise core.FPError('root only')
            self.grants[uid] = time.time() + GRANT_SECONDS
            self.notify_status(uid)
            return {'granted_until': self.grants[uid]}

        if op not in ('verify', 'unlock_type', 'enroll', 'add', 'delete', 'setup', 'test', 'add_finger', 'remove_finger', 'rename_finger'):
            raise core.FPError('unknown op')

        finger = req.get('finger')
        if finger is not None:
            finger = str(finger).strip()
            if not FINGER_NAME_RE.fullmatch(finger):
                raise core.FPError('finger name must be 1-32 alphanumeric/space/._- characters')
        new_name = req.get('new_name')
        if new_name is not None:
            new_name = str(new_name).strip()
            if not FINGER_NAME_RE.fullmatch(new_name):
                raise core.FPError('new finger name must be 1-32 alphanumeric/space/._- characters')
        if op == 'add_finger':
            have, _ = self.finger_summary(uid)
            if not finger:
                raise core.FPError('give the new finger a name, e.g. "Left index"')
            if finger in have:
                raise core.FPError('a finger named %r is already enrolled' % finger)
            if len(have) >= core.MAX_FINGERS:
                raise core.FPError('at most %d fingers per account' % core.MAX_FINGERS)
            if not have:
                op = 'enroll'                              # first finger: same as a normal enrollment
        if op == 'remove_finger' and finger not in self.finger_summary(uid)[0]:
            raise core.FPError('no finger named %r' % finger)
        if op == 'rename_finger':
            have, _ = self.finger_summary(uid)
            if not finger or finger not in have:
                raise core.FPError('no finger named %r' % finger)
            if not new_name:
                raise core.FPError('give the finger a new name')
            if new_name != finger and new_name in have:
                raise core.FPError('a finger named %r is already enrolled' % new_name)

        if op == 'unlock_type' and not self.caller_verifier(caller, pid):
            log.warning('unlock_type rejected for untrusted caller uid=%d pid=%d', caller, pid)
            raise core.FPError('unauthorized caller for unlock_type')

        # Privileged sudo/admin verify (and unlock_type) preempts a casual UI sensor test instead of failing with 'busy'.
        is_privileged_verify = (op == 'verify' and bool(req.get('service') or req.get('nonce'))) or op == 'unlock_type'
        if not self.lock.acquire(blocking=False):
            uc = self._ui_cancel
            if is_privileged_verify and uc is not None:
                uc.set()
                if not self.lock.acquire(timeout=1.5):
                    raise core.FPError('busy: another fingerprint operation is in progress')
            else:
                raise core.FPError('busy: another fingerprint operation is in progress')
        try:
            sensor = self.get_sensor()
            cap = core.Capture(sensor, emit, cancelled, ref_path=os.path.join(self.store.root, 'blank-ref.npy'))

            if op == 'setup':
                if not is_root:
                    raise core.FPError('root only')
                if sensor.ready and not req.get('force'):
                    # Already open: re-initializing a live session makes this sensor reboot (and drop off USB).
                    return {'sensor_ready': True, 'note': 'already open'}
                emit({'event': 'status', 'msg': 'Pairing / loading firmware / calibrating (may reboot the sensor)'})
                sensor.open()
                self._present_cache = (0.0, None)
                self.notify_status(uid)
                return {'sensor_ready': True}

            if op == 'verify':
                tries = max(1, min(5, int(req.get('tries', 3))))
                tmo = max(1.0, min(30.0, float(req.get('timeout', 10))))
                service = str(req.get('service', ''))[:32] if is_root else ''
                nonce = str(req.get('nonce', ''))
                if nonce and not re.fullmatch(r'[0-9a-f]{32,64}', nonce):
                    raise core.FPError('bad nonce')
                if not service:
                    ui_cancel = threading.Event() if not nonce else None
                    if ui_cancel is not None:
                        self._ui_cancel = ui_cancel
                    cap_v = core.Capture(sensor, emit, lambda: cancelled() or bool(ui_cancel and ui_cancel.is_set()),
                                         ref_path=os.path.join(self.store.root, 'blank-ref.npy'))
                    try:
                        ok, why, matched = self.do_verify(uid, cap_v, tries, tmo)
                    finally:
                        if ui_cancel is not None and self._ui_cancel is ui_cancel:
                            self._ui_cancel = None
                    self.record_history(uid, 'admin' if nonce else 'verify', 'match' if ok else why, matched)
                    if ok:
                        self.record_match(nonce, uid)
                    return {'match': ok, 'reason': why, **({'finger': matched} if matched else {})}
                # PAM authentication (e.g. sudo): mirror progress to the user's menu bar app, allow cancel.
                cancel = threading.Event()
                self._auth_seq += 1
                auth_id = self._auth_seq
                self.auth = {'id': auth_id, 'uid': uid, 'service': service, 'cancel': cancel}

                def emit2(ev):
                    emit(ev)
                    self.broadcast(uid, {**ev, 'auth': service, 'auth_id': auth_id})
                cap2 = core.Capture(sensor, emit2, lambda: cancelled() or cancel.is_set(),
                                    ref_path=os.path.join(self.store.root, 'blank-ref.npy'))
                self.broadcast(uid, {'event': 'auth_start', 'auth': service, 'auth_id': auth_id})
                result = 'error'
                matched = None
                try:
                    ok, why, matched = self.do_verify(uid, cap2, tries, tmo)
                    result = 'match' if ok else why
                    self.record_history(uid, service, result, matched)
                    if ok:
                        self.record_match(nonce, uid)
                    return {'match': ok, 'reason': why, **({'finger': matched} if matched else {})}
                except core.FPError as e:
                    result = 'cancelled' if cancel.is_set() else 'error'
                    self.record_history(uid, service, result)
                    if cancel.is_set():
                        raise core.FPError('cancelled: use your password')
                    raise
                finally:
                    self.auth = None
                    end_ev = {'event': 'auth_end', 'auth': service, 'auth_id': auth_id, 'result': result}
                    if matched:
                        end_ev['finger'] = matched
                    self.broadcast(uid, end_ev)

            if op == 'unlock_type':
                service = str(req.get('service', 'passwords'))[:32]
                if service not in ('passwords', 'coreauth', 'touchfill', 'lockscreen'):
                    raise core.FPError('invalid unlock_type service')
                tries = max(1, min(5, int(req.get('tries', 3))))
                tmo = max(1.0, min(30.0, float(req.get('timeout', 15))))
                instant = bool(req.get('instant', False)) and (service == 'lockscreen')
                press_enter = bool(req.get('press_enter', True))
                clear_first = bool(req.get('clear_first', False))
                raw_layout = req.get('layout_id')
                layout_id = (raw_layout.strip()
                             if isinstance(raw_layout, str) and re.fullmatch(r'[A-Za-z0-9._ -]{1,128}', raw_layout.strip())
                             else None)
                raw_caps = req.get('caps')
                caps = (int(raw_caps)
                        if isinstance(raw_caps, int) and not isinstance(raw_caps, bool) and raw_caps in (0, 1)
                        else None)
                secret_override = req.get('secret_override')
                if secret_override is not None and (not isinstance(secret_override, str) or not secret_override or len(secret_override) > 1024):
                    raise core.FPError('invalid secret_override')
                if service == 'touchfill' and secret_override is None:
                    raise core.FPError('touchfill requires secret_override')
                if secret_override is None and not self.creds.has(uid):
                    raise core.FPError('no unlock credential saved')
                if not self.vhid.is_ready():
                    raise core.FPError('Virtual HID keyboard is not ready')
                ok, why, matched = self.do_verify(uid, cap, tries, tmo, instant=instant)
                if not ok:
                    self.record_history(uid, service, why)
                    return {'match': False, 'typed': False, 'reason': why}
                # Fail-CLOSED context guards immediately before releasing Virtual HID keystrokes.
                if service == 'lockscreen':
                    if self.vhid.is_screen_locked(uid) is not True:
                        self.record_history(uid, service, 'skipped_unlocked', matched)
                        return {'match': True, 'typed': False, 'reason': 'not_locked',
                                **({'finger': matched} if matched else {})}
                elif service in ('passwords', 'coreauth'):
                    if self.vhid.is_screen_locked(uid) is not False:
                        self.record_history(uid, service, 'skipped_locked', matched)
                        return {'match': True, 'typed': False, 'reason': 'screen_locked',
                                **({'finger': matched} if matched else {})}
                    if self.vhid.is_secure_input(uid) is not True:
                        self.record_history(uid, service, 'skipped_unsecure', matched)
                        return {'match': True, 'typed': False, 'reason': 'not_secure_input',
                                **({'finger': matched} if matched else {})}
                    if self.vhid.is_verified_secure_target(uid) is not True:
                        self.record_history(uid, service, 'skipped_unverified_target', matched)
                        return {'match': True, 'typed': False, 'reason': 'not_secure_target',
                                **({'finger': matched} if matched else {})}
                elif service == 'touchfill':
                    if self.vhid.is_screen_locked(uid) is not False:
                        self.record_history(uid, service, 'skipped_locked', matched)
                        return {'match': True, 'typed': False, 'reason': 'screen_locked',
                                **({'finger': matched} if matched else {})}
                secret = secret_override if secret_override is not None else self.creds.load(uid)
                self.vhid.type_secret(secret, press_enter=press_enter, clear_first=clear_first,
                                      uid=uid, layout_id=layout_id, caps=caps)
                del secret
                self.record_history(uid, service, 'match', matched)
                return {'match': True, 'typed': True, **({'finger': matched} if matched else {})}

            if op == 'test':           # diagnostic scores for threshold tuning; own uid only for non-root
                samples = self.store.load(uid)
                thr, method = self.threshold(), self.method()
                emit({'event': 'status', 'msg': 'assembled template: %s' % core.mosaic_stats(self.mosaic(uid, samples))})
                cap.take_blank()
                scores = []
                for i in range(max(1, min(30, int(req.get('tries', 10))))):
                    emit({'event': 'place', 'msg': 'Touch the sensor', 'try': i + 1})
                    ft = cap.probe(20)
                    if ft is None:
                        break
                    best, top, mos = self.scores(uid, ft, samples)
                    used = mos if method == 'mosaic' else best
                    scores.append({'best': best, 'mosaic': mos})
                    emit({'event': 'score', 'try': i + 1, 'score': best, 'top': top, 'mosaic': mos,
                          'match': used >= thr})
                    cap.wait_lift()
                return {'scores': scores, 'threshold': thr, 'method': method}

            # enroll / add / delete / rename: authorize
            if not is_root:
                granted = self.grants.get(uid, 0) > time.time()
                if not granted:
                    if not self.store.enrolled(uid):
                        raise core.FPError('first enrollment needs an administrator: run `sudo yogafp grant-enroll`')
                    emit({'event': 'status', 'msg': 'Confirm with an enrolled finger first'})
                    ok, why, _ = self.do_verify(uid, cap, 3, 10, learn=False)
                    if not ok:
                        raise core.FPError('fingerprint not confirmed (%s)' % why)
                    cap.wait_lift()
                self.grants.pop(uid, None)          # a grant is single-use

            if op == 'delete':
                self.store.delete(uid)
                self.invalidate_uid_cache(uid)
                self.record_history(uid, 'manage', 'deleted')
                self.notify_status(uid)
                return {'deleted': True}

            if op == 'rename_finger':
                samples, labels, guided = self.store.load_meta(uid)
                labels = [new_name if l == finger else l for l in labels]
                self.store.save(uid, samples, labels=labels, guided=guided)
                self.invalidate_uid_cache(uid)
                names, _ = self.finger_summary(uid)
                self.record_history(uid, 'manage', 'renamed', new_name)
                self.notify_status(uid)
                log.info('finger %r renamed to %r for uid=%d', finger, new_name, uid)
                return {'renamed': [finger, new_name], 'fingers': names}

            if op == 'remove_finger':
                samples, labels, guided = self.store.load_meta(uid)
                keep = [i for i in range(len(samples)) if labels[i] != finger]
                if not keep:
                    self.store.delete(uid)
                else:
                    self.store.save(uid, [samples[i] for i in keep], labels=[labels[i] for i in keep],
                                    guided=[guided[i] for i in keep])
                self.invalidate_uid_cache(uid)
                names, _ = self.finger_summary(uid)
                self.record_history(uid, 'manage', 'removed', finger)
                self.notify_status(uid)
                log.info('finger %r removed for uid=%d', finger, uid)
                return {'removed': finger, 'fingers': names}

            cap.take_blank(trusted=(op in ('enroll', 'add_finger')))
            if op == 'add':                                # extra touches for an area that is often missed
                samples, labels, guided = self.store.load_meta(uid)
                target = finger or labels[0]
                if target not in labels:
                    raise core.FPError('no finger named %r' % target)
                regions = [('extra', req.get('label', 'Touch the area that is often not recognized'),
                            max(1, min(30, int(req.get('count', 5)))))]
                new = cap.enroll([], regions)
                self.store.save(uid, samples + new, labels=labels + [target] * len(new),
                                guided=guided + [True] * len(new))
                self.invalidate_uid_cache(uid)
                self.record_history(uid, 'manage', 'improved', target)
                self.notify_status(uid)
                return {'samples': len(samples) + len(new), 'finger': target}
            if op == 'add_finger':
                samples, labels, guided = self.store.load_meta(uid)
                new = cap.enroll([], core.REGIONS)
                self.store.save(uid, samples + new, labels=labels + [finger] * len(new),
                                guided=guided + [True] * len(new))
                self.invalidate_uid_cache(uid)
                names, _ = self.finger_summary(uid)
                self.record_history(uid, 'manage', 'added', finger)
                self.notify_status(uid)
                log.info('finger %r added for uid=%d (%d touches)', finger, uid, len(new))
                return {'samples': len(new), 'finger': finger, 'fingers': names}
            # enroll: fresh enrollment of one finger, replacing everything
            new = cap.enroll([], core.REGIONS)
            name = finger or core.DEFAULT_FINGER
            self.store.save(uid, new, labels=[name] * len(new), guided=[True] * len(new))
            self.invalidate_uid_cache(uid)
            self.record_history(uid, 'manage', 'enrolled', name)
            self.notify_status(uid)
            return {'samples': len(new), 'finger': name, 'fingers': [name]}
        finally:
            self.lock.release()

    def serve_conn(self, conn):
        if not self._conn_sem.acquire(blocking=False):
            try:
                conn.sendall(b'{"done": true, "ok": false, "error": "server busy"}\n')
            except OSError:
                pass
            try:
                conn.close()
            except OSError:
                pass
            return
        caller = peer_uid(conn)
        pid = peer_pid(conn)
        closed = {'v': False}
        write_lock = threading.Lock()
        f = conn.makefile('rwb', buffering=0)

        def emit(obj):
            if closed['v']:
                return
            payload = (json.dumps(obj) + '\n').encode()
            with write_lock:
                if closed['v']:
                    return
                try:
                    conn.sendall(payload)
                except OSError:
                    closed['v'] = True
                    try:
                        conn.shutdown(socket.SHUT_RDWR)
                    except OSError:
                        pass

        def cancelled():
            if closed['v']:
                return True
            try:
                r, _, _ = select.select([conn], [], [], 0)
                if r:
                    d = conn.recv(1, socket.MSG_PEEK | getattr(socket, 'MSG_DONTWAIT', 0))
                    if d == b'':
                        closed['v'] = True
            except BlockingIOError:
                pass
            except OSError:
                closed['v'] = True
            return closed['v']

        try:
            line = f.readline(4096)
            req = json.loads(line or b'{}')
            if req.get('op') == 'watch':
                conn.settimeout(2.0)   # a stalled watcher must never block broadcast/verify
            quiet = req.get('op') in ('status', 'watch', 'cancel_auth')
            (log.debug if quiet else log.info)('request op=%s caller_uid=%d pid=%d', req.get('op'), caller, pid)
            res = self.handle(req, caller, emit, cancelled, pid=pid)
            emit({'done': True, 'ok': True, **(res or {})})
            (log.debug if quiet else log.info)('done op=%s ok', req.get('op'))
        except core.FPError as e:
            emit({'done': True, 'ok': False, 'error': str(e)})
            log.info('done error: %s', e)
        except Exception as e:
            log.exception('internal error')
            emit({'done': True, 'ok': False, 'error': 'internal error: %s' % type(e).__name__})
        finally:
            try:
                f.close()
            except OSError:
                pass
            try:
                conn.close()
            except OSError:
                pass
            self._conn_sem.release()


def main():
    logging.basicConfig(level=logging.INFO, format='%(asctime)s %(levelname)s %(message)s')
    if os.geteuid() != 0 and not os.environ.get('YOGAFP_DEV'):
        sys.exit('yogafpd must run as root (set YOGAFP_DEV=1 for development)')
    os.makedirs(DATA, mode=0o700, exist_ok=True)
    os.environ.setdefault('YOGAFP_VALIDITY_DIR', os.path.join(DATA, 'validity'))
    d = Daemon(async_adapt=True)
    if os.path.exists(SOCK):
        os.unlink(SOCK)
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    old = os.umask(0o111)
    srv.bind(SOCK)                     # 0666: any local user may connect; identity is checked per request
    os.umask(old)
    srv.listen(8)
    def _on_term(*_a):
        a = d.auth
        if a:
            d.broadcast(a['uid'], {'event': 'auth_end', 'auth': a['service'], 'auth_id': a['id'], 'result': 'cancelled'})
        try:
            d.vhid.close()
        except Exception:
            pass
        try:
            srv.close()
        except OSError:
            pass
        sys.exit(0)
    signal.signal(signal.SIGTERM, _on_term)
    log.info('yogafpd %s listening on %s', VERSION, SOCK)
    try:
        d.get_sensor().open()
        log.info('sensor ready')
    except Exception as e:
        log.warning('sensor not ready yet: %s', e)
    if d.vhid.installed():
        threading.Thread(target=d.vhid.status, daemon=True).start()
    while True:
        conn, _ = srv.accept()
        threading.Thread(target=d.serve_conn, args=(conn,), daemon=True).start()


if __name__ == '__main__':
    main()
