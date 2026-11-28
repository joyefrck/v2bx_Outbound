"""Strict systemd 219 (CentOS 7) and modern systemd launch simulators for background jobs."""
import json
import unittest

import test_jobs
from test_lightweight import Fixture
import test_manager

# Mirrors CentOS 7: no Type=exec, no RuntimeMaxSec, no systemctl --value.
# SIM_COLLECT=yes models RHEL builds that backported --collect.
SIM_219 = r'''
systemd-run() {
    local arg
    case ${1:-} in
        --version) printf 'systemd 219\n+PAM +AUDIT +SELINUX +IMA -APPARMOR\n'; return 0;;
        --help)
            printf 'systemd-run [OPTIONS...] {COMMAND} [ARGS...]\n'
            [[ ${SIM_COLLECT:-yes} != yes ]] || printf '  -G --collect   Unload unit after it ran, even when failed\n'
            return 0;;
    esac
    for arg in "$@"; do
        case $arg in
            --property=Type=exec) printf 'Unknown assignment Type=exec.\nFailed to create bus message: Invalid argument\n' >&2; return 1;;
            --property=RuntimeMaxSec=*) printf 'Unknown assignment %s.\n' "${arg#--property=}" >&2; return 1;;
            --collect) [[ ${SIM_COLLECT:-yes} == yes ]] || { printf "systemd-run: unrecognized option '--collect'\n" >&2; return 1; };;
        esac
    done
    printf '%s\n' "$@" > "$SIM_LOG"
}
systemctl() {
    local arg
    for arg in "$@"; do
        [[ $arg != --value ]] || { printf "systemctl: unrecognized option '--value'\n" >&2; return 1; }
    done
    [[ ${1:-} == show ]] || return 1
    printf 'ActiveState=%s\n' "${SIM_STATE:-inactive}"
}
export -f systemd-run systemctl
export SIM_LOG SIM_COLLECT SIM_STATE
'''

SIM_MODERN = r'''
systemd-run() {
    case ${1:-} in
        --version) printf 'systemd 255 (255.4-1ubuntu8.4)\n+PAM +AUDIT +SELINUX\n'; return 0;;
        --help) printf '  -G --collect   Unload unit after it ran, even when failed\n'; return 0;;
    esac
    printf '%s\n' "$@" > "$SIM_LOG"
}
systemctl() { printf 'ActiveState=%s\n' "${SIM_STATE:-inactive}"; }
export -f systemd-run systemctl
export SIM_LOG SIM_STATE
'''


class HelperLaunchTests(Fixture):
    """Reuses the private SOCKS job fixture; never contacts the host's systemd."""
    prep = test_jobs.JobTests.prep

    def submit(self, sim, action='apply', env='', check=True):
        return self.shell(self.prep() + 'SIM_LOG=$WORK_DIR/dispatch\n' + env + '\n' + sim + '''
exec 8>"$WORK_DIR/lock"
submit_job ''' + action + '''
[[ $BACKGROUND_SUBMITTED == true ]] || exit 2
''', check=check)

    def dispatch(self):
        return (self.root / 'dispatch').read_text().splitlines()

    def test_legacy_systemd_launches_add_remove_and_restore(self):
        for action in ['apply', 'remove', 'restore']:
            with self.subTest(action=action):
                (self.root / 'dispatch').unlink(missing_ok=True)
                self.submit(SIM_219, action)
                args = self.dispatch()
                self.assertIn('--property=Type=simple', args)
                self.assertIn('--collect', args)
                self.assertNotIn('--property=Type=exec', args)
                self.assertFalse(any(a.startswith('--property=RuntimeMaxSec') for a in args))
                limiter = next(i for i, a in enumerate(args) if a.endswith('/timeout'))
                self.assertEqual(args[limiter + 1:limiter + 5], ['--signal=TERM', '--kill-after=60', '180', '/bin/bash'])
                self.assertIn('--worker', args)
                self.assertNotIn('test:user', '\n'.join(args))

    def test_legacy_systemd_without_collect_backport(self):
        self.submit(SIM_219, env='SIM_COLLECT=no')
        args = self.dispatch()
        self.assertNotIn('--collect', args)
        self.assertIn('--property=Type=simple', args)

    def test_modern_systemd_keeps_exec_and_runtime_limit(self):
        self.submit(SIM_MODERN)
        args = self.dispatch()
        for expected in ['--collect', '--property=Type=exec', '--property=RuntimeMaxSec=180', '--property=TimeoutStopSec=60']:
            self.assertIn(expected, args)
        self.assertFalse(any(a.endswith('/timeout') for a in args))

    def test_legacy_job_state_is_read_without_value_option(self):
        result = self.shell(self.prep() + SIM_219 + '''
prepare_job apply || exit 2
SIM_STATE=active
check_running_jobs && exit 3
SIM_STATE=inactive
show_last_job
''')
        self.assertIn('正在后台处理', result.stdout)
        self.assertIn('未确认完成', result.stdout)

    def test_rejected_launch_shows_raw_log_and_never_touches_service(self):
        result = self.submit(r'''
systemd-run() {
    case ${1:-} in --version) printf 'systemd 219\n'; return 0;; --help) return 0;; esac
    printf 'Unknown assignment Fixture=rejected.\n' >&2; return 1
}
systemctl() { printf 'ActiveState=inactive\n'; }
''', check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Unknown assignment Fixture=rejected.', result.stderr)
        self.assertIn('launch.log', result.stderr)
        self.assertIn('后台任务启动失败', result.stderr)
        self.assertFalse((self.root / 'calls').exists())
        job = next((self.root / 'socks-helper-jobs').glob('job-*'))
        self.assertFalse((job / 'v2bx-socks.work').exists())
        self.assertEqual(json.loads((job / 'result.json').read_text())['status'], 'failed')


class CoreLaunchTests(unittest.TestCase):
    setUp = test_manager.ManagerTests.setUp
    run_shell = test_manager.ManagerTests.run_shell
    mock_core = test_manager.ManagerTests.mock_core

    def submit(self, sim, check=True):
        (self.cfg / 'config.json').write_text('{}')
        return self.run_shell(self.mock_core() + '''
M_SELF=$1/v2bx-manager.sh
SIM_LOG=$M_CONFIG/dispatch
m_installed() { return 0; }
''' + sim + '\nm_core_job_submit update\n', check=check)

    def dispatch(self):
        return (self.cfg / 'dispatch').read_text().splitlines()

    def test_legacy_systemd_core_job_uses_timeout(self):
        self.submit(SIM_219)
        args = self.dispatch()
        self.assertIn('--property=Type=simple', args)
        self.assertNotIn('--property=Type=exec', args)
        limiter = next(i for i, a in enumerate(args) if a.endswith('/timeout'))
        self.assertEqual(args[limiter + 1:limiter + 5], ['--signal=TERM', '--kill-after=120', '1800', '/bin/bash'])
        self.assertIn('__core-worker', args)
        self.assertTrue((self.cfg / 'last-core-job').exists())

    def test_modern_systemd_core_job_keeps_exec(self):
        self.submit(SIM_MODERN)
        args = self.dispatch()
        self.assertIn('--property=Type=exec', args)
        self.assertIn('--property=RuntimeMaxSec=1800', args)

    def test_rejected_core_launch_shows_raw_log(self):
        result = self.submit(r'''
systemd-run() {
    case ${1:-} in --version) printf 'systemd 219\n'; return 0;; --help) return 0;; esac
    printf 'Unknown assignment Fixture=rejected.\n' >&2; return 1
}
systemctl() { printf 'ActiveState=inactive\n'; }
export -f systemd-run systemctl
''', check=False)
        self.assertNotEqual(result.returncode, 0)
        output = result.stdout + result.stderr
        self.assertIn('Unknown assignment Fixture=rejected.', output)
        self.assertIn('launch.log', output)
        self.assertIn('后台内核任务启动失败', output)
        self.assertFalse((self.cfg / 'last-core-job').exists())


if __name__ == '__main__':
    unittest.main()
