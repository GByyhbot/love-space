"""Render a new, inactive guard file. Refuse overwrites or invalid substitutions."""
from ipaddress import ip_address
import os
from pathlib import Path
import re
import sys


def render(template, env):
    tokens = set()

    def value(match):
        key = match.group(1)
        raw = env[key]
        if key.endswith('_PEER'):
            peer = ip_address(raw)
            if peer.version != 4 or peer.is_multicast or peer.is_unspecified:
                raise ValueError(key)
            return str(peer)
        if not re.fullmatch('[A-Za-z0-9_-]{43,128}', raw) or raw in tokens:
            raise ValueError(key)
        tokens.add(raw)
        return raw

    body = re.sub(r'\$\{(GUARD_[A-Z_]+)\}', value, template)
    if len(tokens) != 4 or '${' in body:
        raise ValueError('incomplete guard template')
    return ('worker_processes auto; pid /tmp/nginx.pid; error_log stderr warn;\n'
            'events { worker_connections 1024; }\n'
            'http { map_hash_bucket_size 128;\n' + body + '\n}\n')


if __name__ == '__main__':
    content = render(Path(__file__).with_name('guard.conf.template').read_text(), os.environ)
    os.umask(0o077)
    with open(sys.argv[1], 'x') as output:
        output.write(content)
