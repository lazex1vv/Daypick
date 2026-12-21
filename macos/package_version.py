"""Resolve the macOS version for the app bundle and installer filenames."""
from pathlib import Path
import plistlib
import re
import sys


VERSION = re.compile(r'v?((?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2})(-beta(?:-([1-9][0-9]*))?)?')
CHANNEL = 'DaypickUpdateChannel'


def configure(info, version='', build=''):
    """Mutate only version fields. Beta numbers always come from CFBundleVersion."""
    channel = info.get(CHANNEL, 'stable')
    if channel not in ('stable', 'beta'):
        raise ValueError('Info.plist 更新通道无效。')
    base = info['CFBundleShortVersionString']
    if not version:
        version = base + ('-beta' if channel == 'beta' else '')
    match = VERSION.fullmatch(version)
    if not match or any(int(n) > sys.maxsize for n in match[1].split('.')):
        raise ValueError('请输入版本号，例如 1.1.0、1.1.0-beta 或 1.1.0-beta-1。')
    base, beta, suffix = match.groups()
    if build and suffix and suffix != build:
        raise ValueError('Beta 序号与构建号必须一致。')
    number = build or suffix or info['CFBundleVersion']
    if not isinstance(number, str) or not re.fullmatch(r'[0-9]+(?:\.[0-9]+){0,2}', number):
        raise ValueError('Info.plist 构建号无效。')
    if beta or build:
        if not re.fullmatch(r'[1-9][0-9]*', number) or int(number) > sys.maxsize:
            raise ValueError('请使用不含前导零的正整数构建号。')
    info['CFBundleShortVersionString'] = base
    info['CFBundleVersion'] = number
    if beta:
        info[CHANNEL] = 'beta'
        return f'{base}-beta-{number}'
    info.pop(CHANNEL, None)
    return base


def main(path, version='', build=''):
    plist = Path(path)
    original = plistlib.loads(plist.read_bytes())
    info = original.copy()
    display = configure(info, version, build)
    if info != original:
        if not version and not build:
            raise ValueError('Info.plist 版本配置无效。')
        plist.write_bytes(plistlib.dumps(info, sort_keys=False))
    print(display)


if __name__ == '__main__':
    try:
        main(*sys.argv[1:])
    except (ValueError, KeyError, OSError) as error:
        sys.exit(str(error))
