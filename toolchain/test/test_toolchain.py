"""Public command integration tests using local Git repositories only."""
import hashlib
import io
import json
import os
import shutil
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
import bootstrap  # noqa: E402
from common import DEFAULT_MANIFEST, patched_dependencies, read_json, verify_dependencies  # noqa: E402


def run(*args, cwd=None):
    return subprocess.run([str(x) for x in args], cwd=cwd, text=True,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE)


class ToolchainTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        self.upstream = self.base / 'upstream'
        self.upstream.mkdir()
        self.git('init', cwd=self.upstream)
        self.git('config', 'user.name', 'Fixture', cwd=self.upstream)
        self.git('config', 'user.email', 'fixture@example.invalid', cwd=self.upstream)
        self.git('config', 'core.autocrlf', 'false', cwd=self.upstream)
        (self.upstream / 'feature.txt').write_bytes(b'upstream\n')
        self.git('add', 'feature.txt', cwd=self.upstream)
        self.git('commit', '-m', 'fixture', cwd=self.upstream)
        self.rev = self.git('rev-parse', 'HEAD', cwd=self.upstream).stdout.strip()
        (self.upstream / 'feature.txt').write_bytes(b'ctr patch\n')
        patch = self.git('diff', '--binary', cwd=self.upstream).stdout
        self.patch = self.base / 'port.patch'
        self.patch.write_bytes(patch.encode())
        self.git('restore', 'feature.txt', cwd=self.upstream)
        self.manifest = self.base / 'versions.json'
        self.data = {'schema_version': 1,
            'dart': {'repository': str(self.upstream), 'revision': self.rev, 'version': 'fixture'},
            'patches': [{'path': self.patch.name, 'sha256': hashlib.sha256(self.patch.read_bytes()).hexdigest()}],
            'dependencies': {'depot_tools': {'repository': str(self.upstream), 'revision': self.rev},
                             'dart_deps': {'path': 'DEPS', 'sha256': 'fixture'}},
            'container': {'image': 'fixture@sha256:' + '0' * 64}}
        self.save_manifest()
        self.source = self.base / 'managed'

    def save_manifest(self):
        self.manifest.write_text(json.dumps(self.data))

    def git(self, *args, cwd):
        result = run('git', *args, cwd=cwd)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result

    def bootstrap(self):
        return run(sys.executable, ROOT / 'bootstrap.py', '--manifest', self.manifest,
                   '--source', self.source)

    def verify(self):
        return run(sys.executable, ROOT / 'bootstrap.py', 'verify', '--manifest', self.manifest,
                   '--source', self.source)

    def test_clean_materialization_reproduces_patch_and_is_idempotent(self):
        first = self.bootstrap()
        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertEqual((self.source / 'feature.txt').read_text(), 'ctr patch\n')
        head = self.git('rev-parse', 'HEAD', cwd=self.source).stdout
        self.assertEqual(self.git('status', '--porcelain', cwd=self.source).stdout, '')
        second = self.bootstrap()
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertEqual(self.git('rev-parse', 'HEAD', cwd=self.source).stdout, head)
        state = json.loads(first.stdout)
        self.assertEqual(state['upstream_revision'], self.rev)
        self.assertEqual(state['patches'][0]['sha256'], self.data['patches'][0]['sha256'])

    def test_verify_accepts_a_bootstrapped_checkout(self):
        self.assertEqual(self.bootstrap().returncode, 0)
        result = self.verify()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)['upstream_revision'], self.rev)

    def test_verify_names_a_patch_whose_hash_differs_from_its_pin(self):
        self.assertEqual(self.bootstrap().returncode, 0)
        self.patch.write_text('tampered')
        result = self.verify()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('patch hash mismatch', result.stderr)
        self.assertIn(self.patch.name, result.stderr)

    def test_verify_refuses_a_missing_checkout_without_creating_it(self):
        result = self.verify()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('unmanaged', result.stderr.lower())
        self.assertFalse(self.source.exists())

    def test_dirty_source_is_refused_and_edits_survive(self):
        self.assertEqual(self.bootstrap().returncode, 0)
        edit = self.source / 'feature.txt'
        edit.write_text('precious edit\n')
        result = self.bootstrap()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('dirty', result.stderr.lower())
        self.assertEqual(edit.read_text(), 'precious edit\n')

    def test_wrong_clean_source_is_refused_without_reset(self):
        self.assertEqual(self.bootstrap().returncode, 0)
        self.git('checkout', '--detach', self.rev, cwd=self.source)
        head = self.git('rev-parse', 'HEAD', cwd=self.source).stdout
        result = self.bootstrap()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('mismatch', result.stderr.lower())
        self.assertEqual(self.git('rev-parse', 'HEAD', cwd=self.source).stdout, head)

    def test_unmanaged_directory_is_preserved(self):
        self.source.mkdir()
        (self.source / 'keep').write_text('private')
        result = self.bootstrap()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('unmanaged', result.stderr.lower())
        self.assertEqual((self.source / 'keep').read_text(), 'private')

    def test_patch_hash_mismatch_refuses_before_materializing(self):
        self.patch.write_text('tampered')
        result = self.bootstrap()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('hash', result.stderr.lower())
        self.assertFalse(self.source.exists())

    def test_dependency_patches_are_replayed_and_preserve_local_changes(self):
        for name, rel in (('icu', Path('third_party/icu')), ('boringssl', Path('third_party/boringssl/src'))):
            with self.subTest(dependency=name):
                pin = {**self.data['dart'], 'patches': self.data['patches']}
                self.data['dependencies'][name] = pin
                self.save_manifest()
                dependency = self.source / rel
                dependency.parent.mkdir(parents=True, exist_ok=True)
                self.git('clone', str(self.upstream), str(dependency), cwd=self.base)
                self.git('config', 'core.autocrlf', 'false', cwd=dependency)
                bootstrap.patch_dependencies(self.source, self.data, self.manifest)
                self.assertEqual((dependency / 'feature.txt').read_text(), 'ctr patch\n')
                head = self.git('rev-parse', 'HEAD', cwd=dependency).stdout
                bootstrap.patch_dependencies(self.source, self.data, self.manifest)
                self.assertEqual(self.git('rev-parse', 'HEAD', cwd=dependency).stdout, head)
                verify_dependencies(self.source, self.data)
                # gclient can restore the pinned clean dependency on a later sync.
                self.git('checkout', '--detach', self.rev, cwd=dependency)
                bootstrap.patch_dependencies(self.source, self.data, self.manifest)
                self.assertEqual(self.git('rev-parse', 'HEAD', cwd=dependency).stdout, head)
                (dependency / 'feature.txt').write_text('unexpected committed change\n')
                self.git('add', 'feature.txt', cwd=dependency)
                self.git('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
                         'commit', '-m', 'unexpected dependency commit', cwd=dependency)
                with self.assertRaisesRegex(RuntimeError, 'mismatch'):
                    bootstrap.patch_dependencies(self.source, self.data, self.manifest)
                self.git('checkout', '--detach', head.strip(), cwd=dependency)
                (dependency / 'feature.txt').write_text('private edit\n')
                with self.assertRaisesRegex(RuntimeError, 'dirty'):
                    bootstrap.patch_dependencies(self.source, self.data, self.manifest)
                self.assertEqual((dependency / 'feature.txt').read_text(), 'private edit\n')
                with self.assertRaisesRegex(RuntimeError, 'dirty'):
                    verify_dependencies(self.source, self.data)
                self.git('checkout', '--', 'feature.txt', cwd=dependency)

    def test_dependency_patch_hash_is_checked_before_source_creation(self):
        self.data['dependencies']['boringssl'] = {
            **self.data['dart'], 'patches': self.data['patches']}
        self.data['patches'] = []
        self.save_manifest()
        self.patch.write_text('tampered dependency patch')
        result = self.bootstrap()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('hash', result.stderr.lower())
        self.assertFalse(self.source.exists())

    def test_pinned_patch_and_specs_bytes_survive_autocrlf_checkout(self):
        shutil.copyfile(ROOT.parent / '.gitattributes', self.upstream / '.gitattributes')
        manifest = json.loads((ROOT / 'versions.json').read_text())
        all_patches = list(manifest['patches'])
        for _, _, pin in patched_dependencies(manifest):
            all_patches.extend(pin['patches'])
        files = [ROOT / patch['path'] for patch in all_patches] + [ROOT / name for name in
            ('ctr.specs', 'versions.json', 'target-ctr.json')]
        for path in files:
            destination = self.upstream / 'toolchain' / path.relative_to(ROOT)
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(path, destination)
        self.git('-c', 'core.autocrlf=false', 'add', '.gitattributes', 'toolchain', cwd=self.upstream)
        self.git('commit', '-m', 'locked source inputs', cwd=self.upstream)
        checkout = self.base / 'crlf-checkout'
        self.git('-c', 'core.autocrlf=true', 'clone', '--quiet', self.upstream, checkout, cwd=self.base)
        for patch in all_patches:
            path = checkout / 'toolchain' / patch['path']
            self.assertEqual(hashlib.sha256(path.read_bytes()).hexdigest(), patch['sha256'])
        self.assertEqual((checkout / 'toolchain' / 'ctr.specs').read_bytes(), (ROOT / 'ctr.specs').read_bytes())


class HostTest(unittest.TestCase):
    def test_supported_hosts_select_their_gclient_and_gn_executables(self):
        manifest = read_json(DEFAULT_MANIFEST)
        for system, machine, name, gclient, gn in [
                ('Linux', 'x86_64', 'linux-x64', 'gclient', 'gn'),
                ('Windows', 'AMD64', 'windows-x64', 'gclient.bat', 'gn.exe'),
                ('Darwin', 'x86_64', 'macos-x64', 'gclient', 'gn'),
                ('Darwin', 'arm64', 'macos-arm64', 'gclient', 'gn')]:
            with self.subTest(host=name):
                host = bootstrap.current_host(manifest, system, machine)
                self.assertEqual(host.name, name)
                self.assertEqual(host.gclient, gclient)
                self.assertEqual(host.gn, gn)
                self.assertRegex(bootstrap.gn_pin(manifest, host)['binary_sha256'], r'^[0-9a-f]{64}$')

    def test_unsupported_host_is_refused(self):
        manifest = read_json(DEFAULT_MANIFEST)
        for system, machine in [('Windows', 'arm64'), ('Linux', 'aarch64'), ('FreeBSD', 'amd64')]:
            with self.subTest(system=system, machine=machine):
                with self.assertRaisesRegex(RuntimeError, 'unsupported host'):
                    bootstrap.current_host(manifest, system, machine)

    def test_mismatched_gclient_is_preserved(self):
        manifest = read_json(DEFAULT_MANIFEST)
        with tempfile.TemporaryDirectory(prefix='bootstrap-test-') as temp:
            source = Path(temp) / 'sdk'
            config = Path(temp) / '.gclient'
            config.write_text('owner configuration\n')
            with self.assertRaisesRegex(RuntimeError, 'unmanaged or mismatched'):
                bootstrap.write_gclient_config(source, manifest)
            self.assertEqual(config.read_text(), 'owner configuration\n')
            config.unlink()
            bootstrap.write_gclient_config(source, manifest)
            bootstrap.write_gclient_config(source, manifest)
            self.assertEqual(config.read_text(), bootstrap.gclient_config(source, manifest))

    def test_gn_archive_and_binary_are_both_verified(self):
        data = b'unit-test bytes, not a compiler'
        buffer = io.BytesIO()
        with zipfile.ZipFile(buffer, 'w') as archive:
            archive.writestr('gn', data)
        archive = buffer.getvalue()
        pin = dict(archive_sha256=hashlib.sha256(archive).hexdigest(),
                   binary_sha256=hashlib.sha256(data).hexdigest())
        self.assertEqual(bootstrap.checked_gn_bytes(archive, pin, 'gn'), data)
        with self.assertRaisesRegex(RuntimeError, 'archive hash'):
            bootstrap.checked_gn_bytes(archive + b'changed', pin, 'gn')
        with self.assertRaisesRegex(RuntimeError, 'binary hash'):
            bootstrap.checked_gn_bytes(archive, {**pin, 'binary_sha256': '0' * 64}, 'gn')

    def test_depot_tools_environment_chains_git_config_count(self):
        depot = Path('/tmp/fake-depot')
        with mock.patch.dict(os.environ, {'PATH': '/usr/bin'}, clear=True):
            env = bootstrap.depot_tools_environment(depot)
            self.assertEqual(env['PATH'].split(os.pathsep)[0], str(depot))
            self.assertEqual(env['DEPOT_TOOLS_UPDATE'], '0')
            self.assertEqual(env['DEPOT_TOOLS_METRICS'], '0')
            self.assertEqual(env['DEPOT_TOOLS_WIN_TOOLCHAIN'], '0')
            self.assertEqual(env['GIT_CONFIG_COUNT'], '1')
            self.assertEqual(env['GIT_CONFIG_KEY_0'], 'core.autocrlf')
            self.assertEqual(env['GIT_CONFIG_VALUE_0'], 'false')

        existing = {
            'PATH': '/usr/bin',
            'GIT_CONFIG_COUNT': '2',
            'GIT_CONFIG_KEY_0': 'safe.directory',
            'GIT_CONFIG_VALUE_0': '/repo',
            'GIT_CONFIG_KEY_1': 'http.sslVerify',
            'GIT_CONFIG_VALUE_1': 'true',
        }
        with mock.patch.dict(os.environ, existing, clear=True):
            env = bootstrap.depot_tools_environment(depot)
            self.assertEqual(env['GIT_CONFIG_COUNT'], '3')
            self.assertEqual(env['GIT_CONFIG_KEY_0'], 'safe.directory')
            self.assertEqual(env['GIT_CONFIG_VALUE_0'], '/repo')
            self.assertEqual(env['GIT_CONFIG_KEY_1'], 'http.sslVerify')
            self.assertEqual(env['GIT_CONFIG_VALUE_1'], 'true')
            self.assertEqual(env['GIT_CONFIG_KEY_2'], 'core.autocrlf')
            self.assertEqual(env['GIT_CONFIG_VALUE_2'], 'false')

    def test_sync_dependencies_guards_deps_and_dirty_subrepos_before_gclient(self):
        with tempfile.TemporaryDirectory(prefix='sync-guard-') as temp:
            base = Path(temp)
            upstream = base / 'upstream'
            upstream.mkdir()
            for args in (
                ('init',),
                ('config', 'user.name', 'Fixture'),
                ('config', 'user.email', 'fixture@example.invalid'),
                ('config', 'core.autocrlf', 'false'),
            ):
                self.assertEqual(run('git', *args, cwd=upstream).returncode, 0)
            (upstream / 'file.txt').write_text('orig\n')
            self.assertEqual(run('git', 'add', 'file.txt', cwd=upstream).returncode, 0)
            self.assertEqual(run('git', 'commit', '-m', 'init', cwd=upstream).returncode, 0)
            rev = run('git', 'rev-parse', 'HEAD', cwd=upstream).stdout.strip()
            (upstream / 'file.txt').write_text('patched\n')
            patch_text = run('git', 'diff', '--binary', cwd=upstream).stdout
            patch_file = base / 'dep.patch'
            patch_file.write_text(patch_text)
            self.assertEqual(run('git', 'restore', 'file.txt', cwd=upstream).returncode, 0)

            source = base / 'sdk'
            source.mkdir()
            deps_file = source / 'DEPS'
            deps_file.write_text('deps content\n')
            deps_sha = hashlib.sha256(deps_file.read_bytes()).hexdigest()
            manifest_path = base / 'versions.json'
            dep_pin = {
                'repository': str(upstream),
                'revision': rev,
                'patches': [{'path': patch_file.name,
                             'sha256': hashlib.sha256(patch_file.read_bytes()).hexdigest()}],
            }
            manifest = {
                'dart': {'repository': str(upstream), 'revision': rev},
                'dependencies': {
                    'dart_deps': {'path': 'DEPS', 'sha256': deps_sha},
                    'depot_tools': {'repository': str(upstream), 'revision': rev},
                    'icu': dep_pin,
                    'boringssl': dep_pin,
                    'gclient_variables': {},
                },
            }
            host = bootstrap.Host('linux', 'x64')
            depot = base / 'depot_tools'

            # Mismatched DEPS hash refuses before invoking gclient.
            bad_manifest = json.loads(json.dumps(manifest))
            bad_manifest['dependencies']['dart_deps']['sha256'] = '0' * 64
            with mock.patch.object(bootstrap, 'command') as mock_cmd:
                with self.assertRaisesRegex(RuntimeError, 'DEPS hash mismatch'):
                    bootstrap.sync_dependencies(source, bad_manifest, depot, manifest_path, host)
                mock_cmd.assert_not_called()

            # Dirty third_party/icu and third_party/boringssl/src refuse before gclient.
            for name, rel in (('icu', Path('third_party/icu')),
                              ('boringssl', Path('third_party/boringssl/src'))):
                with self.subTest(dirty=name):
                    dep_dir = source / rel
                    dep_dir.parent.mkdir(parents=True, exist_ok=True)
                    self.assertEqual(run('git', 'clone', str(upstream), str(dep_dir)).returncode, 0)
                    dirty_file = dep_dir / 'file.txt'
                    dirty_file.write_text('precious local edit\n')
                    with mock.patch.object(bootstrap, 'command') as mock_cmd:
                        with self.assertRaisesRegex(RuntimeError, 'dirty'):
                            bootstrap.sync_dependencies(source, manifest, depot, manifest_path, host)
                        mock_cmd.assert_not_called()
                    self.assertEqual(dirty_file.read_text(), 'precious local edit\n')
                    shutil.rmtree(source / 'third_party')

    def test_fetch_gn_verifies_existing_local_binary_without_downloading(self):
        manifest = read_json(DEFAULT_MANIFEST)
        host = bootstrap.Host('linux', 'x64')
        pin = bootstrap.gn_pin(manifest, host)
        with tempfile.TemporaryDirectory(prefix='gn-local-') as temp:
            directory = Path(temp)
            destination = directory / host.gn
            destination.write_bytes(b'stale or tampered gn')
            with mock.patch.object(bootstrap.urllib.request, 'urlopen') as mock_open:
                with self.assertRaisesRegex(RuntimeError, 'existing GN hash mismatch'):
                    bootstrap.fetch_gn(directory, manifest, host)
                mock_open.assert_not_called()

            # Matching hash returns cleanly without hitting the network.
            data = b'good local gn'
            good_manifest = json.loads(json.dumps(manifest))
            good_manifest['dependencies']['gn']['hosts']['linux-x64']['binary_sha256'] = (
                hashlib.sha256(data).hexdigest()
            )
            destination.write_bytes(data)
            with mock.patch.object(bootstrap.urllib.request, 'urlopen') as mock_open:
                path, returned_pin = bootstrap.fetch_gn(directory, good_manifest, host)
                mock_open.assert_not_called()
            self.assertEqual(path, destination)
            self.assertEqual(returned_pin['revision'], pin['revision'])


class CtrCcWrapperTest(unittest.TestCase):
    def setUp(self):
        gcc = shutil.which('gcc')
        if not gcc:
            self.skipTest('host gcc unavailable')
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        wrapper_bin = self.base / 'ctr_cc_wrapper'
        res = run(gcc, '-std=c11', '-D_POSIX_C_SOURCE=200809L', '-Wall', '-Wextra', '-Werror',
                  ROOT / 'ctr_cc_wrapper.c', '-o', wrapper_bin)
        self.assertEqual(res.returncode, 0, res.stderr)
        echo_src = self.base / 'echo_argv.c'
        echo_src.write_text(
            '#include <stdio.h>\n'
            'int main(int argc, char** argv) {\n'
            '  for (int i = 0; i < argc; ++i) printf("%s\\n", argv[i]);\n'
            '  return 0;\n'
            '}\n'
        )
        self.echo = self.base / 'echo_argv'
        res = run(gcc, '-std=c11', '-Wall', '-Wextra', '-Werror', echo_src, '-o', self.echo)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.ctr_gcc = self.base / 'ctr-gcc'
        self.ctr_ld = self.base / 'ctr-ld'
        self.ctr_ar = self.base / 'ctr-gcc-ar'
        os.link(wrapper_bin, self.ctr_gcc)
        os.link(wrapper_bin, self.ctr_ld)
        os.link(wrapper_bin, self.ctr_ar)
        self.cfg = self.base / 'toolchain.cfg'
        self.cfg.write_text(
            f'gcc={self.echo}\n'
            f'ld={self.echo}\n'
            f'ar={self.echo}\n'
            'flag=-marm\n'
            'flag=-march=armv6k\n'
        )

    def _lines(self, tool, *args):
        res = run(tool, *args)
        self.assertEqual(res.returncode, 0, res.stderr)
        return res.stdout.splitlines()

    def test_gcc_injects_flags_and_drops_unsupported_args(self):
        lines = self._lines(
            self.ctr_gcc,
            '-Wl,-rpath=/tmp/lib',
            '--target=arm-linux-gnueabi',
            '-Wl,-z,max-page-size=0x4000',
            '-O2',
            'main.c',
        )
        self.assertEqual(lines, [str(self.echo), '-marm', '-march=armv6k', '-O2', 'main.c'])

    def test_version_flags_suppress_injection_and_preserve_args(self):
        for flag in ('--version', '-dumpversion', '-dumpfullversion'):
            with self.subTest(flag=flag):
                lines = self._lines(self.ctr_gcc, flag, '--target=keep-me')
                self.assertEqual(lines, [str(self.echo), flag, '--target=keep-me'])

    def test_shared_defaults_and_custom_shared_flags(self):
        lines = self._lines(self.ctr_gcc, '-shared', 'foo.c')
        self.assertEqual(lines, [
            str(self.echo),
            '-marm',
            '-march=armv6k',
            '-nostdlib',
            '-Wl,-Bsymbolic',
            '-Wl,--hash-style=sysv',
            '-Wl,-z,max-page-size=0x1000',
            '-shared',
            'foo.c',
        ])
        self.cfg.write_text(
            f'gcc={self.echo}\n'
            f'ld={self.echo}\n'
            f'ar={self.echo}\n'
            'flag=-marm\n'
            'shared_flag=-nostartfiles\n'
            'shared_flag=-Wl,--custom\n'
        )
        lines = self._lines(self.ctr_gcc, '--shared', 'bar.c')
        self.assertEqual(lines, [
            str(self.echo),
            '-marm',
            '-nostartfiles',
            '-Wl,--custom',
            '--shared',
            'bar.c',
        ])

    def test_ld_and_ar_dispatch(self):
        ld_lines = self._lines(self.ctr_ld, '-Wl,-rpath=/x', '-o', 'out', 'a.o')
        self.assertEqual(ld_lines, [str(self.echo), '-o', 'out', 'a.o'])
        ar_lines = self._lines(self.ctr_ar, 'rcs', '--target=kept', 'lib.a', 'a.o')
        self.assertEqual(ar_lines, [str(self.echo), 'rcs', '--target=kept', 'lib.a', 'a.o'])

    def test_missing_and_oversized_config_errors(self):
        self.cfg.unlink()
        res = run(self.ctr_gcc, '-c', 'x.c')
        self.assertNotEqual(res.returncode, 0)
        self.assertIn('cannot open', res.stderr)

        self.cfg.write_text(f'gcc={self.echo}\nflag=' + ('x' * 4100) + '\n')
        res = run(self.ctr_gcc, '-c', 'x.c')
        self.assertNotEqual(res.returncode, 0)
        self.assertIn('line too long', res.stderr)


class SoftMathBridgeTest(unittest.TestCase):
    BANNED_MNEMONICS = {
        'sdiv', 'udiv', 'movw', 'movt', 'dmb', 'dsb', 'isb',
        'ubfx', 'sbfx', 'bfi', 'bfc', 'rbit',
    }
    VFP_ARITH_PREFIXES = (
        'vadd', 'vsub', 'vmul', 'vdiv', 'vmla', 'vmls',
        'vnmla', 'vnmls', 'vnmul', 'vsqrt', 'vabs', 'vneg', 'vcmp', 'vcvt',
    )
    EXPECTED_DEFINED = {
        'CtrLibmPow', 'CtrLibmAtan2', 'CtrLibmSin', 'CtrLibmCos',
        'CtrLibmTan', 'CtrLibmAsin', 'CtrLibmAcos', 'CtrLibmAtan',
        'CtrLibmExp', 'CtrLibmLog', 'CtrLibmFloor', 'CtrLibmCeil',
        'CtrLibmTrunc', 'CtrLibmRound',
    }
    EXPECTED_UNDEFINED = {
        'ctr_soft___ieee754_pow', 'ctr_soft___ieee754_atan2',
        'ctr_soft_sin', 'ctr_soft_cos', 'ctr_soft_tan',
        'ctr_soft___ieee754_asin', 'ctr_soft___ieee754_acos', 'ctr_soft_atan',
        'ctr_soft___ieee754_exp', 'ctr_soft___ieee754_log',
        'ctr_soft_floor', 'ctr_soft_ceil', 'ctr_soft_trunc', 'ctr_soft_round',
    }

    def _find_compiler(self):
        candidates = [Path('/opt/devkitpro/devkitARM/bin/arm-none-eabi-g++')]
        devkitarm = os.environ.get('DEVKITARM')
        if devkitarm:
            candidates.insert(0, Path(devkitarm) / 'bin/arm-none-eabi-g++')
        for path in candidates:
            if path.is_file() and os.access(path, os.X_OK):
                return path
        which = shutil.which('arm-none-eabi-g++')
        return Path(which) if which else None

    def test_symbols_and_armv6k_disassembly_audit(self):
        compiler = self._find_compiler()
        if compiler is None:
            self.skipTest('arm-none-eabi-g++ unavailable')
        bin_dir = compiler.parent
        nm = bin_dir / 'arm-none-eabi-nm'
        objdump = bin_dir / 'arm-none-eabi-objdump'
        with tempfile.TemporaryDirectory() as temp:
            obj = Path(temp) / 'soft_math_bridge.o'
            res = run(
                compiler, '-marm', '-march=armv6k', '-mtune=mpcore',
                '-mfpu=vfp', '-mfloat-abi=hard', '-O2',
                '-fno-exceptions', '-fno-rtti',
                '-Wall', '-Wextra', '-Werror', '-c',
                ROOT / 'soft_math_bridge.cc', '-o', obj,
            )
            self.assertEqual(res.returncode, 0, res.stderr)

            nm_res = run(nm, obj)
            self.assertEqual(nm_res.returncode, 0, nm_res.stderr)
            defined = set()
            undefined = set()
            for line in nm_res.stdout.splitlines():
                parts = line.split()
                if len(parts) == 3 and parts[1] == 'T':
                    defined.add(parts[2])
                elif len(parts) == 2 and parts[0] == 'U':
                    undefined.add(parts[1])
            self.assertEqual(defined, self.EXPECTED_DEFINED)
            self.assertEqual(undefined, self.EXPECTED_UNDEFINED)

            dis_res = run(objdump, '-d', obj)
            self.assertEqual(dis_res.returncode, 0, dis_res.stderr)
            for line in dis_res.stdout.splitlines():
                cols = line.split('\t')
                if len(cols) < 3:
                    continue
                mnemonic = cols[2].strip().split()[0].lower()
                base_mnemonic = mnemonic.split('.')[0]
                self.assertNotIn(base_mnemonic, self.BANNED_MNEMONICS, line)
                self.assertFalse(
                    any(base_mnemonic.startswith(p) for p in self.VFP_ARITH_PREFIXES),
                    line,
                )


@unittest.skipUnless(os.environ.get('CTR_SDK_INTEGRATION') == '1',
                     'set CTR_SDK_INTEGRATION=1 after materializing the pinned SDK')
class SdkPatchReproductionTest(unittest.TestCase):
    def test_actual_sdk_patch_queue_reproduces_the_managed_tree(self):
        actual = Path(os.environ.get('CTR_SDK_SOURCE',
                                     ROOT.parent / 'third_party' / 'dart-sdk'))
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            manifest = json.loads((ROOT / 'versions.json').read_text())
            manifest['dart']['repository'] = str(actual)
            for patch in manifest['patches']:
                patch['path'] = str((ROOT / patch['path']).resolve())
            for _, _, pin in patched_dependencies(manifest):
                for patch in pin['patches']:
                    patch['path'] = str((ROOT / patch['path']).resolve())
            fixture = base / 'versions.json'
            fixture.write_text(json.dumps(manifest))
            reproduced = base / 'dart-sdk'
            result = run(sys.executable, ROOT / 'bootstrap.py', '--manifest', fixture,
                         '--source', reproduced)
            self.assertEqual(result.returncode, 0, result.stderr)
            expected = run('git', '-C', actual, 'rev-parse', 'HEAD^{tree}')
            observed = run('git', '-C', reproduced, 'rev-parse', 'HEAD^{tree}')
            self.assertEqual(expected.returncode, 0, expected.stderr)
            self.assertEqual(observed.returncode, 0, observed.stderr)
            self.assertEqual(observed.stdout, expected.stdout)
            status = run('git', '-C', reproduced, 'status', '--porcelain')
            self.assertEqual(status.returncode, 0, status.stderr)
            self.assertEqual(status.stdout, '')


class Milestone2PatchPinsTest(unittest.TestCase):
    def test_frontend_server_and_dart_io_restart_patches_are_pinned_with_matching_hashes(self):
        manifest = read_json(DEFAULT_MANIFEST)
        patches = {entry['path']: entry['sha256'] for entry in manifest['patches']}
        expected = {
            'patches/dart/0067-ctr-frontend-server.patch': 'pkg/frontend_server/lib/frontend_server.dart',
            'patches/dart/0068-ctr-dart-io-restart.patch': 'runtime/include/bin/dart_io_api.h',
            'patches/dart/0069-ctr-large-page-slabs.patch': 'runtime/vm/virtual_memory_ctr.cc',
            'patches/dart/0070-ctr-package-uri.patch': 'sdk/lib/_internal/ctr/hooks.dart',
            'patches/dart/0071-ctr-vmservice-tls.patch': 'sdk/lib/_internal/vm/bin/vmservice_server.dart',
            'patches/dart/0072-ctr-nonblocking-connect.patch': 'runtime/bin/socket_ctr.cc',
            'patches/dart/0073-ctr-so-error-convert.patch': 'runtime/bin/socket_base_ctr.cc',
            'patches/dart/0074-ctr-single-kernel-bootstrap-root.patch': 'runtime/vm/dart_api_impl.cc',
        }
        for rel_path, target_marker in expected.items():
            self.assertIn(rel_path, patches, f'{rel_path} missing from versions.json')
            patch_bytes = (ROOT / rel_path).read_bytes()
            self.assertNotIn(b'\r', patch_bytes, f'{rel_path} must use LF line endings')
            self.assertEqual(
                hashlib.sha256(patch_bytes).hexdigest(),
                patches[rel_path],
                f'SHA-256 mismatch for {rel_path}',
            )
            self.assertIn(target_marker, patch_bytes.decode('utf-8'))


if __name__ == '__main__':
    unittest.main()
