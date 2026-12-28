"""Build both backends from a single pinned core tree. Never publish images."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile


def git(repo, *args):
    return subprocess.check_output(['git', '-C', repo, *args], text=True).strip()


def build(core, contracts, out):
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
        subprocess.run(['go', 'build', '-mod=readonly', '-trimpath', '-buildvcs=false',
                        '-o', out/'server', './cmd/server'], cwd=src/'backend-go', check=True,
                       env=dict(os.environ, GOOS='linux', GOARCH='amd64', CGO_ENABLED='0', GOWORK='off'))
        with tarfile.open(out/'gate.tar', 'w') as tar:
            tar.add(src/'candidate', arcname='candidate')
        (out/'build.tar').unlink()
    manifest = dict(core=refs[0], contracts=refs[1], platform='linux/amd64',
                    sha256={p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(out.iterdir())})
    (out/'manifest.json').write_text(json.dumps(manifest, indent=2)+'\n')
    print(json.dumps(manifest))


if __name__ == '__main__':
    build(Path(__file__).resolve().parents[1], *(Path(a).resolve() for a in sys.argv[1:]))
