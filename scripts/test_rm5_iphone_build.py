"""Acceptance identity gates. Dummy bundle bytes are never installed or run."""
from argparse import Namespace
import json
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import uuid

import rm5_iphone_build as build
import rm5_iphone_core as core


class BuildGateTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.build = self.root / 'build'
        self.products = self.build / 'DerivedData/Build/Products'
        self.products.mkdir(parents=True)
        self.session = self.root / 'session'
        self.build_id = str(uuid.uuid4())
        self.app = self.products / 'HealthBridge.app'
        self.runner = self.products / 'UITests-Runner.app'
        self.test = self.runner / 'PlugIns/UITests.xctest'
        for path, identifier in ((self.app, build.BUNDLE), (self.runner, build.RUNNER), (self.test, build.UI_BUNDLE)):
            path.mkdir(parents=True)
            (path / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier': identifier,
                'CFBundleExecutable': 'executable', **({build.BUILD_KEY: self.build_id} if path == self.app else {})}))
            (path / 'executable').write_bytes(b'local dummy executable')
        self.dylib = self.app / 'executable.debug.dylib'
        self.dylib.write_bytes(b'RM5_QUEUE_OBSERVATION')
        self.run = self.products / 'source.xctestrun'
        self.config = {'HealthBridgeUITests': {'UITargetAppPath': '__TESTROOT__/HealthBridge.app',
            'TestHostPath': '__TESTROOT__/UITests-Runner.app', 'TestBundlePath': '__TESTHOST__/PlugIns/UITests.xctest'}}
        raw = plistlib.dumps(self.config)
        self.run.write_bytes(raw)
        self.manifest = {'format': 1, 'configuration': 'Debug', 'platform': 'simulator', 'build_id': self.build_id,
                         'source': {'sha': 'a' * 40, 'files': {'App.swift': 'b' * 64}}, 'tools': {'sdk': 'test'},
                         'xctestrun': self.run.relative_to(self.build).as_posix(), 'xctestrun_sha256': build.sha256(raw),
                         'products': build.product_records(self.products, self.config, self.build_id)}
        build.private_write(self.build / 'build-manifest.json', build.json_bytes(self.manifest))
        self.signature = patch.object(build, 'verify_product_signatures')
        self.signature.start()
        self.addCleanup(self.signature.stop)

    def configure(self):
        with patch.object(core, 'empty_scope'):
            core.configure(Namespace(build=self.build, reviewed_sha=self.manifest['source']['sha'],
                                     output=self.session, mode='prepare', device='simulator', offer=None))

    def test_launch_records_actual_exit_and_stays_bound_to_configuration(self):
        self.configure()
        context = core.load_session(self.session)
        self.assertEqual(context['provenance']['build_id'], self.build_id)
        args = Namespace(session=self.session)
        with patch.object(core, 'empty_scope'), patch.object(core.subprocess, 'run',
                return_value=subprocess.CompletedProcess([], 65)) as test, self.assertRaises(SystemExit) as exit_status:
            core.run(args)
        self.assertEqual(exit_status.exception.code, 65)
        self.assertEqual(json.loads(build.private_read(self.session / 'xcode-exit.json')), {'exit_code': 65})
        command = test.call_args.args[0]
        self.assertEqual(command[1:4], ['test-without-building', '-xctestrun', str(self.session / 'native.xctestrun')])
        self.assertIn('-only-testing:' + core.TEST + 'testRM5NativePreparation', command)
        core.verify_launch(self.session, context)
        context['device'] = 'another-simulator'
        (self.session / 'session.json').write_bytes(build.json_bytes(context))
        with self.assertRaisesRegex(ValueError, 'launch'):
            core.verify_launch(self.session, context)

    def test_changed_executable_dylib_runner_test_or_configuration_blocks_launch(self):
        self.configure()
        for path in (self.app / 'executable', self.dylib, self.runner / 'executable', self.test / 'executable',
                     self.run, self.session / 'native.xctestrun'):
            with self.subTest(path=path.name):
                original = path.read_bytes()
                path.write_bytes(original + b'changed')
                with patch.object(core, 'empty_scope') as scope, patch.object(core.subprocess, 'run') as test, \
                     self.assertRaises(ValueError):
                    core.run(Namespace(session=self.session))
                scope.assert_not_called()
                test.assert_not_called()
                path.write_bytes(original)

    def test_unrelated_bundle_cannot_be_substituted_into_configured_run(self):
        self.configure()
        context = core.load_session(self.session)
        path = self.session / 'native.xctestrun'
        config = plistlib.loads(path.read_bytes())
        config['HealthBridgeUITests']['UITargetAppPath'] = '/tmp/Other.app'
        raw = plistlib.dumps(config)
        path.write_bytes(raw)
        context['provenance']['configured_xctestrun_sha256'] = build.sha256(raw)
        with self.assertRaisesRegex(ValueError, 'XCTest identity'):
            core.verify_session_products(self.session, context)

    def test_old_app_build_or_unsafe_signing_config_is_rejected(self):
        info = self.app / 'Info.plist'
        plist = plistlib.loads(info.read_bytes())
        del plist[build.BUILD_KEY]
        info.write_bytes(plistlib.dumps(plist))
        with self.assertRaisesRegex(ValueError, 'build UUID'):
            build.verify_build(self.build, self.manifest['source']['sha'])
        config = self.root / 'signing.xcconfig'
        build.private_write(config, b'DEVELOPMENT_TEAM = SYNTHETIC\n#include "other.xcconfig"\n')
        with self.assertRaisesRegex(ValueError, 'literal signing settings'):
            build.signing_config(config)
        config.write_bytes(b'DEVELOPMENT_TEAM = SYNTHETIC\nCODE_SIGN_STYLE = Manual\n')
        self.assertEqual(build.signing_config(config), config.read_bytes())
        config.chmod(0o644)
        with self.assertRaisesRegex(ValueError, 'private local'):
            build.signing_config(config)

    def test_public_summary_has_no_local_paths_or_signing_profile_contents(self):
        self.configure()
        summary = core.load_session(self.session)['provenance']
        self.assertNotIn(str(self.root), repr(summary))
        self.assertEqual(summary['source_sha'], self.manifest['source']['sha'])
        self.assertEqual(set(summary['product_sha256']), {'UITargetAppPath', 'TestHostPath', 'TestBundlePath'})
        self.assertNotIn('source', summary)

    def test_different_or_abbreviated_reviewed_sha_stops_before_build_or_device(self):
        for sha in ('a' * 7, 'b' * 40):
            with self.subTest(sha=sha):
                with patch.object(build, 'source_inputs', return_value=self.manifest['source']), \
                     patch.object(build.subprocess, 'run') as xcode, self.assertRaisesRegex(ValueError, 'reviewed'):
                    build.build(Namespace(reviewed_sha=sha, simulator=str(uuid.uuid4()), signing_xcconfig=None,
                                          output=self.root / 'not-built'))
                xcode.assert_not_called()
                self.assertFalse((self.root / 'not-built').exists())
                with patch.object(core, 'empty_scope') as scope, self.assertRaisesRegex(ValueError, 'reviewed'):
                    core.configure(Namespace(build=self.build, reviewed_sha=sha, output=self.session,
                                             mode='prepare', device='simulator', offer=None))
                scope.assert_not_called()
                self.assertFalse(self.session.exists())


if __name__ == '__main__':
    unittest.main()
