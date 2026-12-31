#!/usr/bin/env python3
"""Build the .c4z files from src/.

  python3 tools/build.py <version-folder>     e.g. 2026.12.30.2

Each driver folder is zipped with the shared files from src/common it uses,
so the shared code exists once in the source and once in every package.
"""
import os, sys, zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, 'src')
PACKAGES = {
    'echo_show_firetv.c4z':   ('driver', ['alexa_account.lua', 'alexa_link.lua', 'echo_volume.lua', 'echo_controls.lua',
                                          'hub_reporter.lua', 'theory_updater.lua']),
    'alexa_account_agent.c4z': ('agent',  ['alexa_account.lua', 'hub_reporter.lua', 'theory_updater.lua',
                                          'www/alexa/signin.html']),
    'echo_device.c4z':        ('device', ['alexa_link.lua', 'echo_volume.lua', 'echo_controls.lua', 'echo_playback.lua',
                                          'hub_reporter.lua', 'theory_updater.lua']),
}


def build(name, folder, shared, outdir):
    files = {}
    base = os.path.join(SRC, folder)
    for dirpath, _, names in os.walk(base):
        for n in names:
            if n.startswith('.') or n.endswith('~'):
                continue
            full = os.path.join(dirpath, n)
            files[os.path.relpath(full, base).replace(os.sep, '/')] = full
    for rel in shared:
        full = os.path.join(SRC, 'common', rel)
        if not os.path.exists(full):
            sys.exit(f'missing shared file {rel}')
        if rel in files:
            sys.exit(f'{folder}/{rel} would hide the shared copy')
        files[rel] = full
    first = ['driver.xml', 'driver.lua']
    order = first + sorted(k for k in files if k not in first)
    out = os.path.join(outdir, name)
    with zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED) as z:
        for rel in order:
            z.write(files[rel], rel)
    print(f'{out}: {len(order)} files')


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    import subprocess
    if subprocess.call([sys.executable, os.path.join(ROOT, 'tools', 'docgen.py'), '--check', ROOT]) != 0:
        sys.exit('documentation check failed: run tools/docgen.py and fix doc.yaml')
    outdir = os.path.join(ROOT, 'c4z', sys.argv[1])
    os.makedirs(outdir, exist_ok=True)
    for name, (folder, shared) in PACKAGES.items():
        build(name, folder, shared, outdir)


if __name__ == '__main__':
    main()
