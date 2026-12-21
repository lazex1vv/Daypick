import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from windows import package


class NativeVersionTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.project = Path(temp.name) / 'Daypick.csproj'
        self.original = (b'<Project>\r\n  <!-- other settings -->\r\n'
                         b'  <PropertyGroup><Version> 2.4.6 </Version><DaypickBuild>7</DaypickBuild></PropertyGroup>\r\n'
                         b'  <ItemGroup><PackageReference Include="Example" Version="2.4.6"/></ItemGroup>\r\n'
                         b'</Project>\r\n')
        self.project.write_bytes(self.original)
        project = patch.object(package, 'PROJECT', self.project)
        project.start()
        self.addCleanup(project.stop)

    def test_default_and_same_version_do_not_write(self):
        with patch.object(package, 'replace_file') as write:
            for requested in (None, '', 'v2.4.6'):
                with package.package_version(requested) as version:
                    self.assertEqual(version, '2.4.6')
            write.assert_not_called()

    def test_only_project_version_changes(self):
        with package.package_version('v3.1.0') as version:
            self.assertEqual(version, '3.1.0')
            self.assertEqual(package.project_version(self.project.read_bytes()), version)
        self.assertEqual(self.project.read_bytes(), self.original.replace(b'2.4.6', b'3.1.0', 1))

    def test_failed_build_restores_original_bytes(self):
        with self.assertRaises(RuntimeError), package.package_version('3.1.0'):
            raise RuntimeError('build failed')
        self.assertEqual(self.project.read_bytes(), self.original)

    def test_beta_build_reuse_and_stable_promotion(self):
        for requested, build, result, number in [
            ('v3.1.0-beta', None, '3.1.0-beta-7', '7'),
            (None, '10', '3.1.0-beta-10', '10'),
            ('3.1.0-beta-11', None, '3.1.0-beta-11', '11'),
            ('', '', '3.1.0-beta-11', '11'),
            ('3.1.0', None, '3.1.0', '11')
        ]:
            with package.package_version(requested, build) as version:
                self.assertEqual(version, result)
                self.assertEqual(package.settings(self.project.read_bytes())[:2], (result, number))

    def test_make_arguments_do_not_override_msbuild_properties(self):
        with patch.dict(os.environ, VERSION='v3.1.0-beta', BUILD='7', DOTNET_ROOT='sdk'):
            with package.package_version(os.environ['VERSION'], os.environ['BUILD']) as version:
                self.assertEqual(version, '3.1.0-beta-7')
                env = package.build_environment()
                self.assertNotIn('VERSION', env)
                self.assertNotIn('BUILD', env)
                self.assertEqual(env['DOTNET_ROOT'], 'sdk')

    def test_invalid_beta_does_not_write(self):
        for version, build in [('1.2.3-beta-3', '4'), ('1.2.3-beta-00', None),
                               ('1.2.3-beta', '0'), ('1.2.3-rc', None)]:
            with self.assertRaises(ValueError), package.package_version(version, build):
                self.fail('invalid Beta accepted')
            self.assertEqual(self.project.read_bytes(), self.original)

    def test_rollback_preserves_concurrent_edits(self):
        edited = self.original.replace(b'other settings', b'edited')
        with patch('sys.stderr'), self.assertRaises(KeyboardInterrupt), package.package_version('3.1.0'):
            self.project.write_bytes(edited)
            raise KeyboardInterrupt
        self.assertEqual(self.project.read_bytes(), edited)

    def test_ambiguous_or_invalid_versions_stop_before_build(self):
        for prop in ('', '<Version>1.2.3</Version>' * 2,
                     '<Version Condition="x">1.2.3</Version>', '<Version>1.2.65536</Version>',
                     '<Version>$(Other)</Version>', '<Version>'):
            raw = f'<Project><PropertyGroup>{prop}<DaypickBuild>7</DaypickBuild></PropertyGroup></Project>'.encode()
            self.project.write_bytes(raw)
            with self.assertRaises(ValueError), package.package_version('1.2.3'):
                self.fail('invalid project accepted')
            self.assertEqual(self.project.read_bytes(), raw)
