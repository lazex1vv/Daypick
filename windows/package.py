"""Build a portable, unsigned Windows x64 package from the native WPF project."""
import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import re
import plistlib
import shutil
import stat
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
import zipfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
sys.path.insert(0, str(ROOT / 'macos'))
import package_version as versions

PROJECT = HERE / 'Native/Desktop/Daypick.csproj'


def sha(file):
    h = hashlib.sha256()
    with file.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def replace_file(path, expected, contents):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as stream:
        temp = Path(stream.name)
        stream.write(contents)
    try:
        if path.is_symlink() or path.read_bytes() != expected:
            raise ValueError(f'{path} 已被其他操作修改，未覆盖。')
        temp.chmod(stat.S_IMODE(path.stat().st_mode))
        temp.replace(path)
    finally:
        temp.unlink(missing_ok=True)


def field(root, name):
    entries = [(group, entry) for group in root.findall('PropertyGroup')
               for entry in group.findall(name)]
    if len(entries) != 1 or any('Condition' in node.attrib for node in entries[0]):
        raise ValueError(f'Daypick.csproj 需要唯一且无条件的 <{name}>。')
    return (entries[0][1].text or '').strip()


def settings(raw):
    try:
        root = ET.fromstring(raw)
    except ET.ParseError as error:
        raise ValueError(f'Daypick.csproj 格式错误，{error}') from error
    version = field(root, 'Version')
    build = field(root, 'DaypickBuild')
    info = {'CFBundleVersion': build, 'CFBundleShortVersionString': version}
    if versions.configure(info, version, build) != version or not build:
        raise ValueError('请检查 Daypick.csproj 的版本号和构建号。')
    if any(int(n) > 65535 for n in info['CFBundleShortVersionString'].split('.')):
        raise ValueError('Windows 版本号每段不超过 65535。')
    return version, build, info


def project_version(raw):
    return settings(raw)[0]


def updated_project(raw, requested, build=None):
    current, number, info = settings(raw)
    version = versions.configure(info, requested, build)
    # Change only the two unconditional MSBuild literals, preserving comments and CRLF.
    for name, old, new in [('Version', current, version), ('DaypickBuild', number, info['CFBundleVersion'])]:
        if old == new:
            continue
        pattern = (rf'(<{name}>\s*)' + re.escape(old) + rf'(\s*</{name}>)').encode()
        raw, count = re.subn(pattern, lambda m: m[1] + new.encode('ascii') + m[2], raw)
        if count != 1:
            raise ValueError(f'无法安全更新 Daypick.csproj 的 <{name}>。')
    if settings(raw)[:2] != (version, info['CFBundleVersion']):
        raise ValueError('无法安全更新 Daypick.csproj。')
    return raw


@contextmanager
def package_version(requested, build=None):
    original = PROJECT.read_bytes()
    updated = updated_project(original, requested, build)
    version = project_version(updated)
    if updated == original:
        yield version
        return
    replace_file(PROJECT, original, updated)
    try:
        yield version
    except BaseException:
        try:
            replace_file(PROJECT, updated, original)
        except (OSError, ValueError) as error:
            print(f'请检查版本文件 {PROJECT}，{error}', file=sys.stderr)
        raise


def verify_native(runtime):
    required = ['Daypick.exe', 'Daypick.dll', 'Core.dll', 'PresentationFramework.dll',
                'coreclr.dll', 'Daypick.runtimeconfig.json', 'Daypick.deps.json']
    for name in required:
        if not (runtime / name).is_file():
            raise ValueError(f'缺少 Windows 运行文件 {name}')
    version = project_version(PROJECT.read_bytes())
    libraries = json.loads((runtime / 'Daypick.deps.json').read_bytes())['libraries']
    if f'Daypick/{version}' not in libraries:
        raise ValueError('Windows 编译产物版本与 Daypick.csproj 不一致。')
    for file in runtime.rglob('*'):
        if file.suffix.lower() in {'.js', '.cjs', '.mjs', '.asar', '.html', '.node'} or file.name.lower() in {
            'electron.exe', 'node.exe', 'webview2loader.dll', 'chrome_elf.dll'
        }:
            raise ValueError(f'原生包中包含不应发布的文件 {file.name}')
    with (runtime / 'Daypick.exe').open('rb') as stream:
        stream.seek(60)
        stream.seek(int.from_bytes(stream.read(4), 'little'))
        if stream.read(6) != b'PE\0\0\x64\x86':
            raise ValueError('Windows x64 executable expected')


def build_environment():
    # Make exports command-line arguments. MSBuild treats VERSION as the
    # Version property of every referenced project, including the raw "v" prefix.
    return {k: v for k, v in os.environ.items() if k.upper() not in ('VERSION', 'BUILD')}


def package(version, release=False):
    snapshot = PROJECT.read_bytes()
    current, build, _ = settings(snapshot)
    if current != version:
        raise ValueError('Windows 工程版本已改变，请重新打包。')
    key = Path.home() / '.config/daypick-release/ed25519.key'
    if release and not key.is_file():
        raise ValueError('未找到发布签名密钥。仅打本地包请运行 make package-windows。')
    dotnet = shutil.which('dotnet')
    if not dotnet and os.environ.get('DOTNET_ROOT'):
        dotnet = shutil.which('dotnet', path=os.environ['DOTNET_ROOT'])
    if not dotnet:
        raise ValueError('请安装 .NET 10 SDK，并将 dotnet 加入 PATH。')
    folder = ROOT / 'dist/windows' / ('releases' if release else 'local') / ('v' + version)
    folder.mkdir(exist_ok=True, parents=True)
    base = f'Daypick-{version}-build{build}-Windows-x64'
    with tempfile.TemporaryDirectory(dir=folder) as tmp:
        work = Path(tmp)
        runtime = work / 'Daypick'
        print(f'正在编译 Daypick Windows 原生版 {version}…', flush=True)
        subprocess.run([dotnet, 'publish', str(PROJECT),
                        '-c', 'Release', '-r', 'win-x64', '--self-contained', 'true',
                        '-p:DebugType=None', '-p:DebugSymbols=false',
                        '--artifacts-path', str(work / 'artifacts'), '-o', str(runtime)],
                       env=build_environment(), check=True)
        if PROJECT.read_bytes() != snapshot:
            raise ValueError('编译期间 Windows 工程版本已改变，请重新打包。')
        verify_native(runtime)
        (runtime / 'Daypick.version').write_text(version, encoding='ascii')
        readme = (HERE / 'README.md').read_bytes()
        (runtime / '使用说明.txt').write_bytes(readme)
        output = work / (base + '.zip')
        with zipfile.ZipFile(output, 'w', zipfile.ZIP_DEFLATED, compresslevel=6) as archive:
            for file in sorted(runtime.rglob('*')):
                if file.is_file():
                    archive.write(file, file.relative_to(work))
        with zipfile.ZipFile(output) as archive:
            if archive.testzip() is not None:
                raise ValueError('Invalid package')
        files = [output]
        if release:
            update = work / 'Daypick-Windows-x64.zip'
            shutil.copyfile(output, update)
            public = plistlib.loads((ROOT / 'macos/Info.plist').read_bytes())['DaypickUpdatePublicKey']
            if sys.platform == 'darwin':
                cmd = ['xcrun', 'swift', str(ROOT / 'macos/SignUpdate.swift'), str(update), public]
            else:
                cmd = [dotnet, 'run', '--project', str(HERE / 'Native/Sign'), '--', str(update), public]
            subprocess.run(cmd, env=build_environment(), check=True)
            signature = update.with_suffix('.zip.sig')
            if signature.stat().st_size != 64 or sha(output) != sha(update):
                raise ValueError('Windows 更新包签名验证失败。')
            files.extend([update, signature])
        checksum = work / (base + '.sha256')
        checksum.write_text(''.join(f'{sha(f)}  {f.name}\n' for f in files), encoding='ascii')
        dest = folder / ('build' + build)
        final, repeat = dest, 1
        while final.exists() or final.is_symlink():
            repeat += 1
            final = folder / f'{dest.name}-{repeat}'
        assets = work / 'verified'
        assets.mkdir()
        for file in files + [checksum]:
            file.rename(assets / file.name)
        if PROJECT.read_bytes() != snapshot:
            raise ValueError('打包期间工程已改变，请重新打包。')
        assets.rename(final)
        if release:
            if '-beta-' in version:
                print('请将 GitHub Release 标记为 Pre-release。')
            print(f'Windows 发布包已签名并验证。请上传以下目录中的文件到 GitHub Release v{version}。')
        else:
            print('Windows 本地包已验证，未签名。')
        print(final)
        if sys.platform == 'darwin' and os.environ.get('DAYPICK_REVEAL_PACKAGE') == '1':
            subprocess.run(['/usr/bin/open', final], check=False)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--version', help='Set the Windows release version, e.g. v1.0.1')
    parser.add_argument('--build', help='Manual build number, also used as the Beta number')
    parser.add_argument('--release', action='store_true', help='Sign the Windows update archive')
    try:
        args = parser.parse_args()
        with package_version(args.version, args.build) as version:
            package(version, args.release)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError, zipfile.BadZipFile) as error:
        raise SystemExit(f'Windows 打包失败，{error}') from None
