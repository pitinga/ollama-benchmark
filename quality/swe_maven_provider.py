"""Trusted, case-scoped Surefire provider preparation; never fetch in evaluation."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import uuid

VERSION = '2.19.1'
PROVIDER = 'org/apache/maven/surefire/surefire-junit4/' + VERSION + '/surefire-junit4-' + VERSION
PROVIDER_JAR = PROVIDER + '.jar'
PROVIDER_POM = PROVIDER + '.pom'
MAX_FILES = 256
MAX_BYTES = 128 * 1024**2
M2 = Path('/opt/quality-m2')
INPUT = Path('/opt/quality-provider-input')
QUALITY = Path('/opt/quality')


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, ensure_ascii=True,
                                     separators=(',', ':'), allow_nan=False).encode()).hexdigest()


def file_digest(path):
    checksum = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            checksum.update(chunk)
    return checksum.hexdigest()


def artifact_path(name):
    parts = name.split('/')
    if (len(parts) < 4 or len(name) > 240 or
            any(not re.fullmatch(r'[A-Za-z0-9_][A-Za-z0-9_.+-]*', part) or part in ('.', '..')
                for part in parts)):
        return False
    artifact, version, filename = parts[-3:]
    return (not version.upper().endswith('-SNAPSHOT') and
            filename in (artifact + '-' + version + '.jar', artifact + '-' + version + '.pom'))


def cache_manifest(root):
    if root.is_symlink() or not root.is_dir():
        raise ValueError('Provider cache directory unavailable')
    files = {}
    size = 0
    for path in sorted(root.rglob('*')):
        if path.is_symlink():
            raise ValueError('Provider cache contains symlink')
        if path.is_dir():
            continue
        if not path.is_file():
            raise ValueError('Provider cache contains nonregular file')
        if path.suffix not in ('.jar', '.pom'):
            continue  # never import repository metadata or failed-download markers
        name = path.relative_to(root).as_posix()
        if not artifact_path(name):
            raise ValueError('Invalid provider artifact path')
        length = path.stat().st_size
        size += length
        if not length or size > MAX_BYTES or len(files) >= MAX_FILES:
            raise ValueError('Provider cache exceeds bounded artifact budget')
        files[name] = file_digest(path)
    if not {PROVIDER_JAR, PROVIDER_POM} <= files.keys():
        raise ValueError('Resolved provider jar or pom missing')
    return files


def merge_cache(source, target, manifest):
    """Only add missing exact artifacts; refuse any byte conflict before writing."""
    if cache_manifest(source) != manifest or target.is_symlink() or not target.is_dir():
        raise ValueError('Provider cache manifest or target mismatch')
    pending = []
    for name, checksum in sorted(manifest.items()):
        path = target / name
        for component in [path, *path.parents]:
            if component == target:
                break
            if component.is_symlink():
                raise ValueError('Provider target contains symlink')
            if component != path and component.exists() and not component.is_dir():
                raise ValueError('Invalid provider target directory')
        if path.exists():
            if not path.is_file() or path.stat().st_size > MAX_BYTES or file_digest(path) != checksum:
                raise ValueError('Existing Maven artifact conflicts with Central')
        else:
            pending.append(name)
    for name in pending:
        path = target / name
        path.parent.mkdir(parents=True, exist_ok=True)
        with (source / name).open('rb') as src, path.open('xb') as dst:
            shutil.copyfileobj(src, dst)
        path.chmod(0o644)
        # Existing directory permissions were already normalized by the base build.
    return {'manifest_sha256': digest(manifest), 'added': pending}


def pom(include_provider=False):
    dependency = ('<dependency><groupId>org.apache.maven.surefire</groupId>'
                  '<artifactId>surefire-junit4</artifactId><version>' + VERSION +
                  '</version></dependency>') if include_provider else ''
    return ('<project xmlns="http://maven.apache.org/POM/4.0.0">'
            '<modelVersion>4.0.0</modelVersion><groupId>benchmark.synthetic</groupId>'
            '<artifactId>provider-probe</artifactId><version>1</version><dependencies>'
            '<dependency><groupId>junit</groupId><artifactId>junit</artifactId>'
            '<version>4.11</version><scope>test</scope></dependency>' + dependency +
            '</dependencies></project>\n')


def prepare_cache(context, work):
    """Resolve only a fixed synthetic POM on the trusted hosted runner."""
    root = work / 'provider-resolution'
    root.mkdir()
    home = root / 'home'
    home.mkdir()
    (root / 'pom.xml').write_text(pom(True), encoding='utf-8')
    (root / 'global.xml').write_text('<settings/>\n', encoding='utf-8')
    (root / 'settings.xml').write_text(
        '<settings><mirrors><mirror><id>central</id><mirrorOf>*</mirrorOf>'
        '<url>https://repo.maven.apache.org/maven2</url></mirror></mirrors></settings>\n', encoding='utf-8')
    exported = root / 'export'
    env = {'PATH': os.environ['PATH'], 'HOME': str(home), 'LANG': 'C.UTF-8',
           'MAVEN_SKIP_RC': 'true', 'MAVEN_OPTS': '-Duser.home=' + str(home)}
    if os.environ.get('JAVA_HOME'):
        env['JAVA_HOME'] = os.environ['JAVA_HOME']
    subprocess.run(['mvn', '-B', '-C', '-ntp', '-s', str(root / 'settings.xml'),
                    '-gs', str(root / 'global.xml'), '-f', str(root / 'pom.xml'),
                    '-Dmaven.repo.local=' + str(root / 'repository'),
                    'org.apache.maven.plugins:maven-dependency-plugin:3.8.1:copy-dependencies',
                    '-DoutputDirectory=' + str(exported), '-DuseRepositoryLayout=true',
                    '-DcopyPom=true', '-DaddParentPoms=true'], cwd=root, env=env, timeout=300,
                   check=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                   stderr=subprocess.DEVNULL)
    manifest = cache_manifest(exported)
    destination = context / 'provider-repo'
    destination.mkdir()
    for name in manifest:
        path = destination / name
        path.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(exported / name, path)
    if cache_manifest(destination) != manifest:
        raise ValueError('Provider export changed while staging')
    (context / 'provider-manifest.json').write_text(json.dumps(manifest, sort_keys=True), encoding='utf-8')
    shutil.copyfile(Path(__file__), context / 'swe_maven_provider.py')
    with (context / 'Dockerfile').open('a', encoding='utf-8') as stream:
        stream.write('USER 0:0\n'
                     'COPY provider-repo /opt/quality-provider-input\n'
                     'COPY provider-manifest.json swe_maven_provider.py /opt/quality/\n'
                     'RUN python3 -I /opt/quality/swe_maven_provider.py merge '
                     '&& rm -rf /opt/quality-provider-input '
                     '&& chmod -R a+rX /opt/quality-m2 /opt/quality\n'
                     'USER 65534:65534\n')
    return manifest


def validate_probe(result, manifest):
    if not isinstance(result, dict) or set(result) != {'cache', 'status', 'code'}:
        raise ValueError('Invalid provider probe envelope')
    cache = result['cache']
    if (not isinstance(cache, dict) or set(cache) != {'manifest_sha256', 'added'}
            or cache['manifest_sha256'] != digest(manifest)
            or not isinstance(cache['added'], list)
            or not all(isinstance(name, str) and name in manifest for name in cache['added'])
            or cache['added'] != sorted(set(cache['added']))
            or result['status'] not in ('PASS', 'FAIL') or type(result['code']) is not int
            or not 0 <= result['code'] <= 127
            or (result['status'] == 'PASS') != (result['code'] == 0)):
        raise ValueError('Invalid provider probe evidence')
    return result


def offline_probe(image, manifest):
    """Use the exact SWE sandbox policy and ownership-aware cleanup."""
    import run
    import swe
    run.require_memory(swe.BUDGET_GIB)
    name = 'ollama-quality-' + uuid.uuid4().hex
    args = run.sandbox_args(image, {'suite': 'swe-polybench-java'}, name)
    args[-3:] = ['-I', '/opt/quality/swe_maven_provider.py', 'probe']
    container = None
    try:
        container = run.docker(*args)
        if not re.fullmatch(r'[a-f0-9]{64}', container):
            raise ValueError('Invalid provider probe container identity')
        result, failure = run.bounded_attach(container, b'', 180)
        if failure:
            raise RuntimeError('Offline provider probe did not finish')
        return validate_probe(result, manifest)
    finally:
        run.cleanup_evaluation(name, image, container if isinstance(container, str) and
                               re.fullmatch(r'[a-f0-9]{64}', container) else None)


def probe_inside():
    sys.path.insert(0, str(QUALITY))
    import swe_recipe_runner as runner
    import swe_results
    evidence = json.loads((QUALITY / 'provider-cache-receipt.json').read_text())
    status, code = 'FAIL', 78
    try:
        with tempfile.TemporaryDirectory(dir='/tmp') as temp:
            root = Path(temp)
            (root / 'pom.xml').write_text(pom(), encoding='utf-8')
            java = root / 'SmokeTest.java'
            java.write_text('package providerprobe; import org.junit.Test; import org.junit.Assert; '
                            'public class SmokeTest { @Test public void works() { Assert.assertEquals(2, 1+1); } }',
                            encoding='utf-8')
            classes = root / 'target/test-classes'
            classes.mkdir(parents=True)
            cp = os.pathsep.join(str(M2 / name) for name in (
                'junit/junit/4.11/junit-4.11.jar', 'org/hamcrest/hamcrest-core/1.3/hamcrest-core-1.3.jar'))
            subprocess.run(['javac', '-source', '8', '-target', '8', '-cp', cp,
                            '-d', str(classes), str(java)], cwd=root, check=True, timeout=45,
                           stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            ident = 'providerprobe.SmokeTest.works'
            recipe = {'schema': 1, 'argv': ['mvn', '-B', '-o', '-Dmaven.repo.local=' + str(M2),
                      '-Duser.home=/tmp', '-Dmaven.test.skip=false', '-DskipTests=false',
                      '-Dtest=providerprobe.SmokeTest', '-DfailIfNoTests=true',
                      '-Dsurefire.failIfNoSpecifiedTests=true',
                      'org.apache.maven.plugins:maven-surefire-plugin:' + VERSION + ':test'],
                      'report_format': 'junit', 'report_globs': ['target/surefire-reports/TEST-*.xml'],
                      'test_ids': {swe_results.raw_id('providerprobe.SmokeTest', 'works'): ident}}
            if runner.execute(recipe, root) == {'tests': {ident: 'PASS'}}:
                status, code = 'PASS', 0
    except runner.RecipeFailure as exc:
        code = exc.code
    except (OSError, ValueError, subprocess.SubprocessError):
        pass  # fixed synthetic compile/setup code; never expose command output
    print(json.dumps({'cache': evidence, 'status': status, 'code': code}), flush=True)


if __name__ == '__main__':
    if sys.argv[1:] == ['merge']:
        manifest = json.loads((QUALITY / 'provider-manifest.json').read_text())
        result = merge_cache(INPUT, M2, manifest)
        (QUALITY / 'provider-cache-receipt.json').write_text(json.dumps(result), encoding='utf-8')
    elif sys.argv[1:] == ['probe']:
        probe_inside()
    else:
        sys.exit(2)
