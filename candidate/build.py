"""Build both backends from a single pinned core tree. Never publish images."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile


def git(repo, *args):
    return subprocess.check_output(['git', '-C', repo, *args], text=True).strip()


def build(core, contracts, out, profile=None):
    flags = []
    if profile is not None:
        from release import linker_args, overlay
        flags = linker_args(profile)
        versions = overlay(profile)
    refs = [git(r, 'rev-parse', 'HEAD') for r in (core, contracts)]
    for path in ['app', 'requirements.txt', 'static', 'Dockerfile']:
        if git(core, 'rev-parse', refs[0]+':'+path) != git(contracts, 'rev-parse', refs[1]+':'+path):
            raise SystemExit('backend inputs differ: '+path)
    out.mkdir()
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp)
        for name, paths in [('python', ['app', 'static', 'requirements.txt', 'Dockerfile']),
                            ('build', ['backend-go', 'candidate'])]:
            archive = out/(name+'.tar')
            subprocess.run(['git', '-C', core, 'archive', '--format=tar', '-o', archive,
                            refs[0], *paths], check=True)
            with tarfile.open(archive) as tar:
                tar.extractall(src, filter='data')
        subprocess.run(['go', 'build', '-mod=readonly', '-trimpath', '-buildvcs=false', *flags,
                        '-o', out/'server', './cmd/server'], cwd=src/'backend-go', check=True,
                       env=dict(os.environ, GOOS='linux', GOARCH='amd64', CGO_ENABLED='0', GOWORK='off'))
        with tarfile.open(out/'gate.tar', 'w') as tar:
            tar.add(src/'candidate', arcname='candidate')
        (out/'build.tar').unlink()
    if profile is not None:
        (out/'versions.compose.json').write_text(json.dumps(versions, indent=2)+'\n')
    manifest = dict(core=refs[0], contracts=refs[1], platform='linux/amd64',
                    sha256={p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(out.iterdir())})
    if profile is not None:
        manifest['versions'] = versions['services']['go']['environment']
        manifest['apk_digest'] = profile['download']['digest']
    (out/'manifest.json').write_text(json.dumps(manifest, indent=2)+'\n')
    print(json.dumps(manifest))


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('contracts', type=Path)
    parser.add_argument('out', type=Path)
    parser.add_argument('--release', type=Path, help='validated version and APK evidence JSON')
    args = parser.parse_args()
    profile = json.loads(args.release.read_text(encoding='utf-8')) if args.release else None
    build(Path(__file__).resolve().parents[1], args.contracts.resolve(), args.out.resolve(), profile)
