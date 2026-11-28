"""Xray connection idle timeout: new cores and the migration of existing installs (private fixtures only)."""
import json
import unittest

import test_manager

FULL = {'handshake': 4, 'connIdle': 300, 'uplinkOnly': 2, 'downlinkOnly': 4, 'bufferSize': 64}


class XrayIdleTests(unittest.TestCase):
    setUp = test_manager.ManagerTests.setUp
    run_shell = test_manager.ManagerTests.run_shell
    mock_core = test_manager.ManagerTests.mock_core

    def write_config(self, cores):
        self.original = {
            'Log': {'Level': 'error', 'Output': ''},
            'Cores': cores,
            'Nodes': [{'Core': 'xray', 'ApiHost': 'https://panel.invalid', 'NodeID': 1, 'NodeType': 'vless'}],
        }
        path = self.cfg / 'config.json'
        path.write_text(json.dumps(self.original, indent=2))
        path.chmod(0o600)
        return path

    def mocks(self, health=0):
        return self.mock_core() + '''
systemctl() {
    printf '%s\\n' "$1" >> "$M_CONFIG/calls"
    [[ $1 != is-active ]] || [[ ! -f $M_CONFIG/inactive ]]
}
m_health() { return ''' + str(health) + '''; }
m_diagnose() { echo diagnosed; }
'''

    def calls(self):
        path = self.cfg / 'calls'
        return [c for c in path.read_text().split() if c != 'is-active'] if path.exists() else []

    def test_new_xray_core_template_names_300_second_idle(self):
        result = self.run_shell(r'jq -n --arg root /etc/V2bX "$(m_core_filter) \"xray\"|core_config(\$root)"')
        self.assertEqual(json.loads(result.stdout)['XrayConnectionConfig'], FULL)
        result = self.run_shell(r'jq -n --arg root /etc/V2bX "$(m_core_filter) \"sing\"|core_config(\$root)"')
        self.assertNotIn('XrayConnectionConfig', json.loads(result.stdout))

    def test_generated_config_includes_connection_policy(self):
        self.run_shell('mkdir "$M_CONFIG/candidate"; m_build_config "$M_CONFIG/candidate"',
                       'https://panel.invalid\nfixture-key\ny\n1\n11,12\n1\nn\nn\n')
        main = json.loads((self.cfg / 'candidate/config.json').read_text())
        self.assertEqual(main['Cores'][0]['XrayConnectionConfig'], FULL)

    def test_migration_fills_only_missing_idle_and_restarts_once(self):
        path = self.write_config([
            {'Type': 'xray', 'Log': {'Level': 'error'}},
            {'Type': 'sing', 'Log': {'Level': 'error'}},
            {'Type': 'xray', 'Name': 'custom', 'XrayConnectionConfig': {'connIdle': 120}},
            {'Type': 'xray', 'Name': 'partial', 'XrayConnectionConfig': {'handshake': 8}},
            {'Type': 'xray', 'Name': 'null', 'XrayConnectionConfig': None},
        ])
        result = self.run_shell(self.mocks() + 'm_xray_idle_migrate', 'y\n')
        self.assertIn('3 个 Xray 内核', result.stdout)
        after = json.loads(path.read_text())
        self.assertEqual(after['Cores'][0]['XrayConnectionConfig'], FULL)
        self.assertNotIn('XrayConnectionConfig', after['Cores'][1])
        self.assertEqual(after['Cores'][2]['XrayConnectionConfig'], {'connIdle': 120})
        self.assertEqual(after['Cores'][3]['XrayConnectionConfig'], dict(FULL, handshake=8))
        self.assertEqual(after['Cores'][4]['XrayConnectionConfig'], FULL)
        for core in after['Cores']:
            core.pop('XrayConnectionConfig', None)
        expected = json.loads(json.dumps(self.original))
        for core in expected['Cores']:
            core.pop('XrayConnectionConfig', None)
        self.assertEqual(after, expected)
        self.assertEqual(self.calls(), ['stop', 'start'])
        backup = next((self.cfg / 'manager-backups').glob('xray-idle-*'))
        self.assertEqual(json.loads((backup / 'config.json').read_text()), self.original)
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        # Nothing left to do afterwards: no prompt, no restart.
        (self.cfg / 'calls').unlink()
        again = self.run_shell(self.mocks() + 'm_xray_idle_migrate')
        self.assertIn('无需修改', again.stdout)
        self.assertEqual(self.calls(), [])

    def test_inactive_service_is_updated_without_starting(self):
        path = self.write_config([{'Type': 'xray'}])
        (self.cfg / 'inactive').write_text('')
        self.run_shell(self.mocks() + 'm_xray_idle_migrate', 'y\n')
        self.assertEqual(json.loads(path.read_text())['Cores'][0]['XrayConnectionConfig'], FULL)
        self.assertEqual(self.calls(), ['stop'])

    def test_declining_keeps_config_and_stops_menu_reminders(self):
        path = self.write_config([{'Type': 'xray'}])
        before = path.read_bytes()
        result = self.run_shell(self.mocks() + 'm_xray_idle_migrate', 'n\n')
        self.assertIn('v2bx xray-idle', result.stdout)
        self.assertEqual(path.read_bytes(), before)
        self.assertEqual(self.calls(), [])
        self.assertTrue((self.cfg / '.xray-idle-skipped').exists())
        quiet = self.run_shell(self.mocks() + 'm_offer_xray_idle')
        self.assertNotIn('空闲超时', quiet.stdout + quiet.stderr)

    def test_health_failure_restores_original_config(self):
        path = self.write_config([{'Type': 'xray'}])
        before = path.read_bytes()
        result = self.run_shell(self.mocks(health=1) + 'm_xray_idle_migrate', 'y\n', check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('已恢复原配置', result.stdout)
        self.assertEqual(path.read_bytes(), before)
        self.assertEqual(self.calls(), ['stop', 'start', 'stop', 'start'])

    def test_failed_offline_preflight_never_stops_service(self):
        path = self.write_config([{'Type': 'xray'}])
        before = path.read_bytes()
        body = self.mocks()
        (self.binary / 'core-manifest.json').write_text('{}')
        (self.binary / 'V2bX').write_text('#!/bin/sh\n[ "$1" = check-config ] && { echo rejected >&2; exit 1; }\necho old\n')
        result = self.run_shell(body + 'm_xray_idle_migrate', 'y\n', check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('预检查失败', result.stderr)
        self.assertEqual(path.read_bytes(), before)
        self.assertEqual(self.calls(), [])

    def test_passing_offline_preflight_checks_staged_config(self):
        self.write_config([{'Type': 'xray'}])
        body = self.mocks()
        (self.binary / 'core-manifest.json').write_text('{}')
        (self.binary / 'V2bX').write_text(
            '#!/bin/sh\n[ "$1" = check-config ] && { jq -e ".Cores[0].XrayConnectionConfig.connIdle==300" "$3" >/dev/null; exit $?; }\necho old\n')
        self.run_shell(body + 'm_xray_idle_migrate', 'y\n')
        self.assertEqual(self.calls(), ['stop', 'start'])

    def test_menu_offers_migration_once_on_open(self):
        self.write_config([{'Type': 'xray'}])
        result = self.run_shell(self.mocks() + '''
m_banner() { :; }; m_show_status() { :; }
m_menu''', 'n\n19\n')
        self.assertEqual(result.stdout.count('仍使用 V2bX 默认的 30 秒空闲超时'), 1)
        self.assertEqual(self.calls(), [])

    def test_menu_without_pending_cores_does_not_prompt(self):
        self.write_config([{'Type': 'xray', 'XrayConnectionConfig': FULL}, {'Type': 'sing'}])
        result = self.run_shell(self.mocks() + '''
m_banner() { :; }; m_show_status() { :; }
m_menu''', '19\n')
        self.assertNotIn('空闲超时', result.stdout + result.stderr)


if __name__ == '__main__':
    unittest.main()
