import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import swe_maven_provider as provider


class MavenProviderTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.source = self.root / 'source'
        self.source.mkdir()
        self.target = self.root / 'target'
        self.target.mkdir()

    def put(self, root, name, content):
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)
        return path

    def fixture(self):
        self.put(self.source, provider.PROVIDER_JAR, b'provider jar')
        self.put(self.source, provider.PROVIDER_POM, b'provider pom')
        return provider.cache_manifest(self.source)

    def test_merge_adds_only_missing_and_binds_bytes(self):
        manifest = self.fixture()
        existing = self.put(self.target, provider.PROVIDER_POM, b'provider pom')
        metadata = self.put(self.target, str(Path(provider.PROVIDER_POM).parent / '_remote.repositories'), b'original')
        evidence = provider.merge_cache(self.source, self.target, manifest)
        self.assertEqual(evidence['added'], [provider.PROVIDER_JAR])
        self.assertEqual(evidence['manifest_sha256'], provider.digest(manifest))
        self.assertEqual(existing.read_bytes(), b'provider pom')
        self.assertEqual(metadata.read_bytes(), b'original')
        self.assertEqual((self.target / provider.PROVIDER_JAR).read_bytes(), b'provider jar')
        self.assertEqual(provider.merge_cache(self.source, self.target, manifest)['added'], [])

    def test_conflict_and_changed_source_fail_without_overwrite(self):
        manifest = self.fixture()
        existing = self.put(self.target, provider.PROVIDER_POM, b'conflict')
        with self.assertRaises(ValueError):
            provider.merge_cache(self.source, self.target, manifest)
        self.assertEqual(existing.read_bytes(), b'conflict')
        self.assertFalse((self.target / provider.PROVIDER_JAR).exists())
        existing.unlink()
        (self.source / provider.PROVIDER_POM).write_bytes(b'changed')
        with self.assertRaises(ValueError):
            provider.merge_cache(self.source, self.target, manifest)

    def test_manifest_requires_provider_and_rejects_unsafe_layout(self):
        with self.assertRaises(ValueError):
            provider.cache_manifest(self.source)
        self.fixture()
        self.put(self.source, 'arbitrary.jar', b'bad')
        with self.assertRaises(ValueError):
            provider.cache_manifest(self.source)
        (self.source / 'arbitrary.jar').unlink()
        self.put(self.source, 'org/example/lib/1/lib-1.jar', b'lib')
        self.put(self.source, 'org/example/lib/1/_remote.repositories', b'metadata')
        manifest = provider.cache_manifest(self.source)
        self.assertNotIn('org/example/lib/1/_remote.repositories', manifest)
        self.assertEqual(manifest['org/example/lib/1/lib-1.jar'], hashlib.sha256(b'lib').hexdigest())
        with self.assertRaises(ValueError):
            provider.merge_cache(self.source, self.target, dict(manifest, **{'../escape.jar': '0'*64}))

    @unittest.skipIf(sys.platform == 'win32', 'symlink fixture requires POSIX')
    def test_symlink_source_and_target_fail_closed(self):
        manifest = self.fixture()
        alias = self.source / 'alias'
        alias.symlink_to(self.target, target_is_directory=True)
        with self.assertRaises(ValueError):
            provider.cache_manifest(self.source)
        alias.unlink()
        (self.target / 'org').symlink_to(self.source / 'org', target_is_directory=True)
        with self.assertRaises(ValueError):
            provider.merge_cache(self.source, self.target, manifest)

    def test_resolution_is_fixed_and_adds_offline_build_stage(self):
        context = self.root / 'context'
        context.mkdir()
        (context / 'Dockerfile').write_text('FROM reviewed\nUSER 65534:65534\n')
        work = self.root / 'work'
        work.mkdir()
        def fake(argv, **kwargs):
            self.assertIn('-C', argv)
            self.assertIn('org.apache.maven.plugins:maven-dependency-plugin:3.8.1:copy-dependencies', argv)
            self.assertIn('-DaddParentPoms=true', argv)
            self.assertIn('-DcopyPom=true', argv)
            self.assertIn('-DuseRepositoryLayout=true', argv)
            self.assertNotIn('test', argv)
            self.assertNotIn('GITHUB_TOKEN', kwargs['env'])
            path = Path(next(x.split('=', 1)[1] for x in argv if x.startswith('-DoutputDirectory=')))
            self.put(path, provider.PROVIDER_JAR, b'provider jar')
            self.put(path, provider.PROVIDER_POM, b'provider pom')
        with patch.object(provider.subprocess, 'run', side_effect=fake):
            manifest = provider.prepare_cache(context, work)
        self.assertIn(provider.PROVIDER_JAR, manifest)
        self.assertEqual(json.loads((context / 'provider-manifest.json').read_text()), manifest)
        self.assertIn('https://repo.maven.apache.org/maven2', (work / 'provider-resolution/settings.xml').read_text())
        dockerfile = (context / 'Dockerfile').read_text()
        self.assertIn('COPY provider-repo /opt/quality-provider-input', dockerfile)
        self.assertIn('swe_maven_provider.py merge', dockerfile)
        self.assertTrue(dockerfile.endswith('USER 65534:65534\n'))

    def test_probe_evidence_is_bound_and_fail_closed(self):
        manifest = self.fixture()
        evidence = {'manifest_sha256': provider.digest(manifest), 'added': [provider.PROVIDER_JAR]}
        good = {'cache': evidence, 'status': 'PASS', 'code': 0}
        self.assertEqual(provider.validate_probe(good, manifest), good)
        for bad in (dict(good, cache=dict(evidence, added=['other.jar'])),
                    dict(good, cache=dict(evidence, manifest_sha256='0'*64)),
                    dict(good, cache=dict(evidence, added=[provider.PROVIDER_JAR]*2)),
                    dict(good, code=74), dict(good, status='unknown'),
                    dict(good, raw='not allowed')):
            with self.assertRaises(ValueError):
                provider.validate_probe(bad, manifest)
        fail = dict(good, status='FAIL', code=74)
        self.assertEqual(provider.validate_probe(fail, manifest), fail)

    def test_probe_uses_actual_sandbox_policy_and_cleans_owned_container(self):
        manifest = self.fixture()
        image = 'sha256:'+'a'*64
        evidence = {'cache': {'manifest_sha256': provider.digest(manifest), 'added': []},
                    'status': 'PASS', 'code': 0}
        import run
        with patch.object(run, 'docker', return_value='b'*64) as docker, \
                patch.object(run, 'bounded_attach', return_value=(evidence, None)) as attach, \
                patch.object(run, 'cleanup_evaluation') as cleanup, \
                patch.object(run, 'require_memory'):
            self.assertEqual(provider.offline_probe(image, manifest), evidence)
        args = docker.call_args.args
        for flag in ('--network=none','--read-only','--user=65534:65534','--cap-drop=ALL','--pull=never'):
            self.assertIn(flag, args)
        self.assertEqual(args[-3:], ('-I','/opt/quality/swe_maven_provider.py','probe'))
        attach.assert_called_once_with('b'*64, b'', 180)
        cleanup.assert_called_once()
        self.assertEqual(cleanup.call_args.args[1:], (image, 'b'*64))


if __name__ == '__main__':
    unittest.main()
