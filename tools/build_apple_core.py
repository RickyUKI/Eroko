"""在 Xcode 主机上构建 iOS 设备、模拟器和 macOS 的匹配绑定及静态库。"""
import argparse
import os
import json
from pathlib import Path
import platform
import plistlib
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
APPLE = ROOT / 'clients/apple'
SLICES = {
    'iphoneos': ('aarch64-apple-ios',),
    'iphonesimulator': ('aarch64-apple-ios-sim', 'x86_64-apple-ios'),
    'macosx': ('aarch64-apple-darwin', 'x86_64-apple-darwin'),
}


def run(*args, env=None, cwd=ROOT):
    subprocess.run(args, cwd=cwd, env=env, check=True)


def apple_identity():
    version = re.search(r'^version:\s*(\d+\.\d+\.\d+)\+(\d+)\s*$', (ROOT / 'pubspec.yaml').read_text(encoding='utf8'), re.M)
    if not version:
        raise ValueError('缺少应用版本和构建号')
    return f'MARKETING_VERSION = {version[1]}\nCURRENT_PROJECT_VERSION = {version[2]}\n'


def plugin_host_swift():
    spec = (ROOT / 'pubspec.yaml').read_text(encoding='utf8')
    version = re.search(r'^plugin_host_version:[ \t]*(\d+\.\d+\.\d+)[ \t]*$', spec, re.M)
    if not version:
        raise ValueError('缺少插件宿主兼容版本')
    return ('// Generated from plugin_host_version in pubspec.yaml by tools/build_apple_core.py.\n'
            f'extension SourceLibrary {{\n  static let pluginHostVersion = "{version[1]}"\n}}\n')


def source_resources(destination, *, existing_polyfills=False):
    directory = ROOT / 'assets/sources'
    destination.mkdir(parents=True)
    index = directory / 'index.json'
    names = [row['file'] for row in json.loads(index.read_bytes())['sources']]
    if len(set(names)) != len(names) or not all(re.fullmatch(r'[\w-]+\.js', name, re.ASCII) for name in names):
        raise ValueError('内置站点清单含无效文件名')
    for name in [index.name, *names]:
        shutil.copyfile(directory / name, destination / name)
    for pack in sorted((ROOT / 'assets/tag_translations').glob('*/*.json')):
        target = destination / 'tag_translations' / pack.parent.name / pack.name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(pack, target)
    terms = destination / 'worldbook_terms'
    terms.mkdir()
    for locale in ('ar','en','es','ja','ko','ru','zh-Hans','zh-Hant'):
        shutil.copyfile(ROOT / 'assets/worldbook_terms' / (locale + '.json'), terms / (locale + '.json'))
    if existing_polyfills:
        shutil.copyfile(APPLE / 'Generated/ParkSources/park_polyfills.js', destination / 'park_polyfills.js')
    else:
        run('node', 'tools/apple-polyfills/build.mjs', destination / 'park_polyfills.js')


def verify_resources(resources, bundled):
    files = {path.relative_to(resources) for path in resources.rglob('*') if path.is_file()}
    if not bundled.is_dir() or files != {path.relative_to(bundled) for path in bundled.rglob('*') if path.is_file()}:
        raise ValueError('应用产物内置资源清单与原件不一致')
    for name in files:
        if (bundled / name).read_bytes() != (resources / name).read_bytes():
            raise ValueError(f'应用产物内置资源内容不一致：{name}')


def build(stage, *, arm64=False, existing_polyfills=False):
    if __package__:
        from .release_caches import apple_cache
    else:
        from release_caches import apple_cache
    cargo = apple_cache("cargo", arm64=arm64)
    common = dict(os.environ, CARGO_TARGET_DIR=str(cargo), IPHONEOS_DEPLOYMENT_TARGET='17.0',
                  MACOSX_DEPLOYMENT_TARGET='14.0')
    bindings = stage / 'bindings'
    headers = stage / 'headers'
    headers.mkdir()
    framework_inputs = []
    for sdk, targets in SLICES.items():
        sysroot = subprocess.check_output(['xcrun', '--sdk', sdk, '--show-sdk-path'], text=True).strip()
        libraries = []
        for target in (targets[:1] if arm64 else targets):
            env = dict(common, SDKROOT=sysroot)
            run('cargo', 'build', '--locked', '--release', '-p', 'park-ffi', '--target', target, env=env)
            output = cargo / target / 'release'
            libraries.append(output / 'libpark_ffi.a')
            generated = stage / target
            run('cargo', 'run', '--locked', '-p', 'park-bindgen', '--', 'generate',
                output / 'libpark_ffi.dylib', '--language', 'swift', '--out-dir', generated,
                '--no-format', env=common)
            if not bindings.exists():
                shutil.copytree(generated, bindings)
                shutil.copyfile(bindings / 'park_ffiFFI.h', headers / 'park_ffiFFI.h')
                shutil.copyfile(bindings / 'park_ffiFFI.modulemap', headers / 'module.modulemap')
            else:
                for path in bindings.iterdir():
                    if path.read_bytes() != (generated / path.name).read_bytes():
                        raise RuntimeError('不同目标的绑定元数据不一致')
        fat = stage / sdk / 'libpark_ffi.a'
        fat.parent.mkdir()
        if len(libraries) == 1:
            shutil.copyfile(libraries[0], fat)
        else:
            run('xcrun', 'lipo', '-create', *libraries, '-output', fat)
        framework_inputs += ['-library', fat, '-headers', headers]
    package = stage / 'ParkCore'
    package.mkdir()
    shutil.copyfile(APPLE / 'Package.swift', package / 'Package.swift')
    shutil.copytree(APPLE / 'Sources', package / 'Sources', ignore=shutil.ignore_patterns('park_ffi.swift'))
    swift = package / 'Sources/ParkCore/park_ffi.swift'
    shutil.copyfile(bindings / 'park_ffi.swift', swift)
    host_version = swift.with_name('PluginHostVersion.swift')
    host_version.write_text(plugin_host_swift(), encoding='utf8', newline='\n')
    (package / 'Generated').mkdir()
    resources = package / 'Generated/ParkSources'
    source_resources(resources, existing_polyfills=existing_polyfills)
    version_file = package / 'Generated/BuildVersion.xcconfig'
    version_file.write_text(apple_identity(), encoding='utf8', newline='\n')
    shutil.copytree(APPLE / 'App', package / 'App')
    shutil.copytree(APPLE / 'Eroko.xcodeproj', package / 'Eroko.xcodeproj', ignore=shutil.ignore_patterns('xcuserdata'))
    # The validation project sits outside the source tree.
    config = (APPLE / 'Eroko.xcconfig').read_text(encoding='utf8')
    (package / 'Eroko.xcconfig').write_text(config.replace(
        '$(SRCROOT)/../../native/park-engine/include', '$(SRCROOT)/EngineABI'), encoding='utf8')
    shutil.copytree(ROOT / 'native/park-engine/include', package / 'EngineABI')
    output = package / 'Generated/park_ffiFFI.xcframework'
    run('xcodebuild', '-create-xcframework', *framework_inputs, '-output', output)
    # 最终应用目标实际链接相同的 Swift 包；任一平台失败时保留原产物。
    identity = dict(line.split(' = ', 1) for line in apple_identity().splitlines())
    for platform, sdk, product_directory in (('macOS', 'macosx', 'Debug'), ('iOS', 'iphoneos', 'Debug-iphoneos'),
                                             ('iOS Simulator', 'iphonesimulator', 'Debug-iphonesimulator')):
        derived = stage / ('derived-' + platform.replace(' ', '-'))
        run('xcodebuild', '-project', package / 'Eroko.xcodeproj', '-scheme', 'Eroko',
            '-destination', 'generic/platform=' + platform,
            '-configuration', 'Debug', '-derivedDataPath', derived,
            *(['ARCHS=arm64', 'ONLY_ACTIVE_ARCH=YES'] if arm64 else []),
            'CODE_SIGNING_ALLOWED=NO', 'CODE_SIGN_ENTITLEMENTS=', 'build', cwd=package)
        app = derived / 'Build/Products' / product_directory / 'Eroko.app'
        contents = app / 'Contents' if platform == 'macOS' else app
        bundled = (contents / 'Resources' if platform == 'macOS' else contents) / 'ParkSources'
        verify_resources(resources, bundled)
        with (contents / 'Info.plist').open('rb') as info:
            metadata = plistlib.load(info)
        if (metadata['DTPlatformName'] != sdk or metadata['CFBundleIdentifier'] != 'app.eroko.reader'
                or metadata['CFBundleShortVersionString'] != identity['MARKETING_VERSION']
                or metadata['CFBundleVersion'] != identity['CURRENT_PROJECT_VERSION']):
            raise ValueError('应用目标平台、安装身份或版本与构建配置不一致')
        executable = (contents / 'MacOS' if platform == 'macOS' else contents) / metadata['CFBundleExecutable']
        run('xcrun', 'vtool', '-show-build', executable)
    (APPLE / 'Generated').mkdir(exist_ok=True)
    previous = []
    installed = []
    try:
        for candidate in (output, swift, host_version, version_file, resources):
            destination = APPLE / candidate.relative_to(package)
            if destination.exists():
                backup = stage / ('previous-' + candidate.name)
                destination.rename(backup)
                previous.append((backup, destination))
            candidate.rename(destination)
            installed.append((destination, candidate))
    except OSError:
        for destination, candidate in reversed(installed):
            destination.rename(candidate)
        for backup, destination in reversed(previous):
            backup.rename(destination)
        raise


if __name__ == '__main__':
    if platform.system() != 'Darwin':
        raise SystemExit('Apple 目标需要安装 Xcode 的 macOS 主机')
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--arm64', action='store_true', help='仅构建 Apple Silicon、arm64 设备及 arm64 模拟器')
    parser.add_argument('--reuse-polyfills', action='store_true',
                        help='沿用当前工程已生成的 park_polyfills.js，仅用于未改动站点运行时依赖的本地构建')
    args = parser.parse_args()
    (ROOT / 'build').mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=ROOT / 'build') as temp:
        build(Path(temp), arm64=args.arm64, existing_polyfills=args.reuse_polyfills)
