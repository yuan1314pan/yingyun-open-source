#!/usr/bin/env python3
"""Build fixed mpv using existing dependency slices, then stage a native XCFramework.
Requires meson, ninja, pkg-config. No dependency binaries are modified.
"""
from pathlib import Path
import argparse, importlib.util, json, os, plistlib, shlex, shutil, subprocess, sys, uuid, hashlib

def run(args, **kw):
    print('+', shlex.join([str(x) for x in args]), flush=True)
    subprocess.run([str(x) for x in args], check=True, **kw)

def capture(args): return subprocess.check_output([str(x) for x in args], text=True).strip()

def stage_dependencies(artifacts, destination, platform):
    includes = destination/'include'; includes.mkdir(parents=True, exist_ok=True)
    pcs = destination/'pkgconfig'; pcs.mkdir(exist_ok=True)
    selected = {}
    for framework in sorted(artifacts.glob('*/*.xcframework')):
        info = plistlib.loads((framework/'Info.plist').read_bytes())
        slices = [s for s in info['AvailableLibraries'] if s['SupportedPlatform']=='ios'
                  and 'arm64' in s['SupportedArchitectures']
                  and s.get('SupportedPlatformVariant') == ('simulator' if platform=='iphonesimulator' else None)]
        if not slices: continue
        item = slices[0]; directory = framework/item['LibraryIdentifier']; library = directory/item['LibraryPath']
        if library.suffix == '.framework':
            headers = library/'Headers'; binary = library/library.stem
        else:
            headers = directory/item.get('HeadersPath', 'Headers'); binary = library
        selected[framework.stem.lower()] = (headers, binary)
    deps = {
        'libavcodec': ('Libavcodec', 'libavcodec', '62.0.0'),
        'libavfilter': ('Libavfilter', 'libavfilter', '11.0.0'),
        'libavformat': ('Libavformat', 'libavformat', '62.0.0'),
        'libavutil': ('Libavutil', 'libavutil', '60.0.0'),
        'libswscale': ('Libswscale', 'libswscale', '9.0.0'),
        'libswresample': ('Libswresample', 'libswresample', '6.0.0'),
        'libass': ('Libass', 'ass', '0.17.1'),
        'libplacebo': ('Libplacebo', 'libplacebo', '7.387.0'),
        'uchardet': ('Libuchardet', 'uchardet', '0.0.8'),
        'libbluray': ('Libbluray', 'libbluray', '1.3.4'),
        'libavdevice': ('Libavdevice', 'libavdevice', '60.3.100'),
    }
    # Header paths in this historical distribution can be flat or nested.
    for name, (artifact, subdir, version) in deps.items():
        if artifact.lower() not in selected: raise SystemExit('Missing dependency slice: '+artifact+' '+platform)
        headers, binary = selected[artifact.lower()]
        target = includes/subdir
        actual = headers/subdir if (headers/subdir).is_dir() else headers
        if target.is_symlink(): target.unlink()
        elif target.exists(): raise SystemExit('Refusing to overwrite include directory: '+str(target))
        target.symlink_to(actual, target_is_directory=True)
        if name == 'libplacebo':
            import re
            api = re.search(r'#define\s+PL_API_VER\s+(\d+)', (actual/'config.h').read_text()).group(1)
            if '_pl_log_create_'+api not in capture(['xcrun', 'nm', '-gU', binary]):
                raise SystemExit('libplacebo header/binary API mismatch for '+platform)
        # mpv's static archive does not bundle these libs; the local Package retains
        # original transitive frameworks for the final app link.
        pc = 'Name: '+name+'\nDescription: Existing MPVKit dependency\nVersion: '+version+'\n'
        pc += 'Cflags: -I'+shlex.quote(str(includes)) + (' -I'+shlex.quote(str(includes/subdir)) if name == 'uchardet' else '')+'\nLibs: '+shlex.quote(str(binary))+'\n'
        (pcs/(name+'.pc')).write_text(pc)
    digest = hashlib.sha256()
    for name, (artifact, _, _) in sorted(deps.items()):
        headers, binary = selected[artifact.lower()]
        digest.update(str(headers).encode())
        for path in sorted(headers.rglob('*.h')):
            digest.update(str(path.relative_to(headers)).encode()); digest.update(path.read_bytes())
    for path in sorted(pcs.glob('*.pc')): digest.update(path.read_bytes())
    return includes, pcs, digest.hexdigest()

def build(args):
    project = Path(__file__).resolve().parents[2]
    work = Path(args.work).absolute(); work.mkdir(parents=True, exist_ok=True)
    artifacts = Path(args.artifacts).absolute()
    spec = importlib.util.spec_from_file_location('prepare', Path(__file__).with_name('准备原生内核.py'))
    module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
    source = module.prepare(work)
    for tool in ['meson', 'ninja', 'pkg-config']:
        if not shutil.which(tool): raise SystemExit('Missing build tool: '+tool+' (install before unified build)')
    libraries = []
    for sdk in ['iphoneos', 'iphonesimulator']:
        root = work/sdk; root.mkdir(exist_ok=True)
        includes, pcs, signature = stage_dependencies(artifacts, root, sdk)
        sdkpath = capture(['xcrun', '--sdk', sdk, '--show-sdk-path'])
        clang = capture(['xcrun', '--sdk', sdk, '--find', 'clang'])
        ar = capture(['xcrun', '--sdk', sdk, '--find', 'ar'])
        triple = 'arm64-apple-ios17.0'+('-simulator' if sdk=='iphonesimulator' else '')
        flags = ['-target', triple, '-isysroot', sdkpath, '-I'+str(includes)]
        cross = root/'cross.ini'
        text = '[binaries]\nc = '+repr(clang)+'\nobjc = '+repr(clang)+'\nar = '+repr(ar)+'\npkg-config = '+repr(shutil.which('pkg-config'))+'\n'
        text += "[host_machine]\nsystem = 'darwin'\ncpu_family = 'aarch64'\ncpu = 'arm64'\nendian = 'little'\n"
        text += '[properties]\nneeds_exe_wrapper = true\n'
        text += '[built-in options]\nc_args = '+repr(flags)+'\nobjc_args = '+repr(flags)+'\nc_link_args = '+repr(flags)+'\nobjc_link_args = '+repr(flags)+'\n'
        cross.write_text(text)
        env = os.environ.copy(); env['PKG_CONFIG_LIBDIR'] = str(pcs); env['PKG_CONFIG_PATH'] = str(pcs)
        directory = root/'build'
        signature_file = root/'active-dependency-signature.txt'
        previous = signature_file.read_text() if signature_file.exists() else ''
        if directory.exists() and previous != signature:
            # Generated compiler cache only; source and dependency artifacts are untouched.
            shutil.rmtree(directory)
        signature_file.write_text(signature)
        options = ['-Dgpl=false', '-Dlibmpv=true', '-Dcplayer=false', '-Ddefault_library=static', '-Dbuildtype=release',
                   '-Dauto_features=disabled', '-Dgl=disabled', '-Dvulkan=disabled', '-Dswift-build=disabled',
                   '-Daudiounit=enabled', '-Dcoreaudio=disabled', '-Dlua=disabled', '-Dtests=false',
                   '-Duchardet=enabled', '-Dlibbluray=enabled', '-Dlibavdevice=enabled', '-Diconv=enabled', '-Dzlib=enabled']
        command = ['meson', 'setup', directory, source, '--cross-file', cross] + options
        if (directory/'meson-private/coredata.dat').exists(): command += ['--reconfigure', '--clearcache']
        run(command, env=env)
        run(['meson', 'compile', '-C', directory, '-j', str(args.jobs)], env=env)
        binary = directory/'libmpv.a'
        if not binary.exists(): raise SystemExit('Static libmpv.a was not produced')
        status = (directory/'config.h').read_text()
        if '#define HAVE_GPL 0' not in status.splitlines():
            raise SystemExit('Expected HAVE_GPL=0 in the mpv build configuration')
        # A strong native ABI definition is mandatory; stock archives cannot pass.
        symbols = capture(['xcrun', 'nm', '-gU', binary])
        for name in ['_mpv_yy_native_abi', '_mpv_yy_native_create', '_mpv_yy_native_close']:
            if name not in symbols: raise SystemExit('Missing native symbol: '+name)
        headers = root/'headers/mpv'; headers.mkdir(parents=True, exist_ok=True)
        public_headers = source/'include/mpv'
        if not public_headers.is_dir():
            public_headers = source/'libmpv'
        for name in ['client.h', 'render.h', 'render_gl.h', 'stream_cb.h']:
            shutil.copy2(public_headers/name, headers/name)
        (headers.parent/'module.modulemap').write_text('module Libmpv { umbrella "mpv" export * }\n')
        libraries += ['-library', binary, '-headers', headers.parent]
    output = work/'Libmpv.xcframework'
    if output.exists():
        # Only our explicitly named generated product is removed, never source or backups.
        shutil.rmtree(output)
    run(['xcodebuild', '-create-xcframework']+libraries+['-output', output])
    abi_header = (source/'video/out/yingyun_native_video.h').read_text().splitlines()
    abi = int(next(line.split()[-1] for line in abi_header if line.startswith('#define YY_NATIVE_VIDEO_ABI ')))
    (work/'原生内核构建信息.json').write_text(json.dumps({'mpv':'0.42.0','abi':abi,'platforms':['ios-arm64','ios-simulator-arm64']}, indent=2))
    if args.install:
        destination = project/'Packages/MPVKit/Binary/Libmpv.xcframework'
        destination.parent.mkdir(exist_ok=True)
        tag = uuid.uuid4().hex[:12]
        staged = destination.with_name('Libmpv.staged-'+tag+'.xcframework')
        previous = destination.with_name('Libmpv.previous-'+tag+'.xcframework')
        shutil.copytree(output, staged)
        if destination.exists(): destination.rename(previous)
        try: staged.rename(destination)
        except BaseException:
            if previous.exists() and not destination.exists(): previous.rename(destination)
            raise
        print('Installed native binary:', destination)
    else: print('Built but not installed:', output)

if __name__ == '__main__':
    p = argparse.ArgumentParser(); p.add_argument('--work', required=True); p.add_argument('--artifacts', required=True)
    p.add_argument('--jobs', type=int, default=4); p.add_argument('--install', action='store_true')
    build(p.parse_args())
