#!/usr/bin/env python3
"""Only stages and patches source. Does not compile or run the player."""
from pathlib import Path
import argparse, hashlib, os, shutil, tarfile

MPV_VERSION = '0.42.0'
ARCHIVE_SHA = 'bcfebbfa2b65a6d88dc97ea18117831072373e38b5785a2afb874ed4df5070dd'

def 版本文件(tree):
    for name in ('MPV_VERSION', 'VERSION'):
        path = tree / name
        if path.is_file():
            return path.read_text().strip()
    return ''

def prepare(work):
    project = Path(__file__).resolve().parents[2]
    work = Path(work).resolve(); work.mkdir(parents=True, exist_ok=True)
    archive = work / f'mpv-v{MPV_VERSION}.tar.gz'
    if not archive.exists():
        # 优先使用调用方指定的源码归档，其次使用工程内离线归档。
        env_archive = os.environ.get('YY_MPV_SOURCE_ARCHIVE')
        if env_archive and Path(env_archive).is_file():
            shutil.copy2(env_archive, archive)
        else:
            bundled = project / f'Upstream/mpv-v{MPV_VERSION}.tar.gz'
            if not bundled.is_file():
                raise SystemExit('Offline mpv source archive is missing')
            shutil.copy2(bundled, archive)
    if hashlib.sha256(archive.read_bytes()).hexdigest() != ARCHIVE_SHA:
        raise SystemExit('mpv source checksum mismatch; refusing to use it')
    pristine = work / f'mpv-{MPV_VERSION}'
    if not pristine.exists():
        with tarfile.open(archive) as tar:
            for m in tar.getmembers():
                target = (work / m.name).resolve()
                if work not in target.parents: raise SystemExit('Unsafe archive path')
                if m.issym() or m.islnk():
                    link = (target.parent / m.linkname).resolve() if m.issym() else (work / m.linkname).resolve()
                    if work not in link.parents: raise SystemExit('Unsafe archive link')
            tar.extractall(work)
    source = work / f'patched-mpv-{MPV_VERSION}'
    if not source.exists(): shutil.copytree(pristine, source)
    if 版本文件(source) != MPV_VERSION: raise SystemExit('Unexpected mpv version')
    # Always regenerate patched upstream files from pristine, making updates idempotent.
    vo = (pristine / 'video/out/vo.c').read_text()
    anchor = 'extern const struct vo_driver video_out_libmpv;'
    if vo.count(anchor) != 1: raise SystemExit('VO declaration anchor changed')
    vo = vo.replace(anchor, anchor + '\nextern const struct vo_driver video_out_yingyun_native;')
    anchor = 'static const struct vo_driver *const video_out_drivers[] =\n{'
    if vo.count(anchor) != 1: raise SystemExit('VO registry anchor changed')
    vo = vo.replace(anchor, anchor + '\n    &video_out_yingyun_native,')
    (source / 'video/out/vo.c').write_text(vo)
    decoder_path = 'video/decode/vd_lavc.c'
    decoder = (pristine / decoder_path).read_text()
    decoder_changes = [
        ('    char **avopts;\n', '    int yy_dovi_mode;\n    char **avopts;\n'),
        ('        {"vd-lavc-o", OPT_KEYVALUELIST(avopts)},\n',
         '        {"vd-lavc-yy-dovi-mode", OPT_INT(yy_dovi_mode), M_RANGE(0, 2)},\n'
         '        {"vd-lavc-o", OPT_KEYVALUELIST(avopts)},\n'),
        ('    .defaults = &(const struct vd_lavc_params){\n',
         '    .defaults = &(const struct vd_lavc_params){\n        .yy_dovi_mode = 2,\n'),
        ('    mp_set_avopts(vd->log, avctx, lavc_param->avopts);\n',
         '    mp_set_avopts(vd->log, avctx, lavc_param->avopts);\n'
         '    if (avctx->codec_id == AV_CODEC_ID_HEVC && lavc_param->yy_dovi_mode != 2 &&\n'
         '        av_opt_set_int(avctx, "yy_dovi_mode", lavc_param->yy_dovi_mode, AV_OPT_SEARCH_CHILDREN) < 0)\n'
         '        MP_WARN(vd, "YingYun Dolby Vision option unavailable; retaining Metal compatibility.\\n");\n'),
    ]
    for original, replacement in decoder_changes:
        if decoder.count(original) != 1:
            raise SystemExit('Dolby Vision decoder option anchor changed')
        decoder = decoder.replace(original, replacement)
    (source / decoder_path).write_text(decoder)
    profile_fields = {
        'demux/stheader.h': ('    uint8_t dv_level;\n',
                             '    uint8_t dv_compatibility_id;\n'),
        'demux/demux_lavf.c': ('            sh->codec->dv_profile = cfg->dv_profile;\n',
                                '            sh->codec->dv_compatibility_id = cfg->dv_bl_signal_compatibility_id;\n'),
        'demux/demux_mkv.c': ('        sh_v->dv_profile = track->dovi_config->dv_profile;\n',
                               '        sh_v->dv_compatibility_id = track->dovi_config->dv_bl_signal_compatibility_id;\n'),
        'player/command.c': ('        {"dolby-vision-level", SUB_PROP_INT(p.dv_level),\n'
                             '                        .unavailable = !p.dovi},\n',
                             '        {"dolby-vision-compatibility-id", SUB_PROP_INT(p.dv_compatibility_id),\n'
                             '                        .unavailable = !p.dovi},\n'),
    }
    for relative, (original, added) in profile_fields.items():
        contents = (pristine / relative).read_text()
        if contents.count(original) != 1:
            raise SystemExit('Dolby Vision metadata anchor changed: '+relative)
        (source / relative).write_text(contents.replace(original, original + added))
    meson = (pristine / 'meson.build').read_text()
    a = meson.index('# macOS features\n'); b = meson.index("xcrun = find_program", a)
    meson = meson[:a] + '''# YingYun iOS: cross SDK comes from the toolchain, never inject macOS SDK.
macos_sdk_version_py = ''
macos_sdk_path = ''
macos_sdk_version = '0.0'
add_languages('objc', native: false)
add_project_arguments('-fobjc-arc', language: 'objc')
swift = get_option('swift-build').require(false, error_message: 'YingYun iOS build disables swift-build')
''' + meson[b:]
    anchor = "libmpv = library('mpv', sources,"
    if meson.count(anchor) != 1: raise SystemExit('Library anchor changed')
    meson = meson.replace(anchor, '''sources += files('video/out/vo_yingyun.m')
dependencies += dependency('appleframeworks', modules: ['Foundation', 'CoreVideo', 'CoreImage', 'CoreGraphics', 'VideoToolbox', 'AVFoundation'])
''' + anchor)
    (source / 'meson.build').write_text(meson)
    shutil.copy2(project / '内核/原生输出/vo_yingyun.m', source / 'video/out/vo_yingyun.m')
    shutil.copy2(project / 'Packages/MPVKit/Sources/NativeVideoBridge/include/yingyun_native_video.h',
                 source / 'video/out/yingyun_native_video.h')
    print(source)
    return source

if __name__ == '__main__':
    parser = argparse.ArgumentParser(); parser.add_argument('--work', required=True)
    prepare(parser.parse_args().work)
