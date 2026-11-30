# 影云第三方源码与许可证 / YingYun OSS materials

适用版本 / App builds: **0.1.0 (2026113001, 2026113002)**

此仓库提供影云发行版所用第三方库的源码、修改、构建脚本和许可证。影云 App 的业务代码单独保留，库代码按各自目录或源码归档内声明的许可证提供。

| 组件 | 对应源码与修改 |
| --- | --- |
| mpv 0.42.0 | 上游归档在 `内核/Upstream`，影云的 LGPL 视频输出驱动在 `内核/原生输出`，注册驱动及 iOS 构建的修改由 `内核/工具/准备原生内核.py` 生成。使用 `-Dgpl=false`。 |
| FFmpeg 8.1.3 | 在 `内核/Upstream` 提供上游归档和完整异步 VideoToolbox 补丁。构建使用补丁后的同一棵源码树，生成七个 FFmpeg 库。未开启 `--enable-gpl` 或 `--enable-nonfree`。 |
| libplacebo 7.387.0 | 源码、构建时用的 Vulkan-Headers 归档和无图形后端的构建脚本在 `内核`。 |
| 其他链接库 | `sources` 保存与 MPVBuild 固定提交对应的源归档，含 libbluray 随构建加入的 libudfread。上游构建脚本及补丁在 `upstream-build.tar.gz`。原发布资产的校验和与 iOS 切片比对结果见 `dependency-provenance.json`。 |

许可证和版权信息见 [licenses](licenses)。两版使用相同的 iOS 静态库。哈希见 [链接库SHA256.json](链接库SHA256.json)。下载源码后可用 `shasum -a 256 -c SHA256SUMS` 检查材料。

### 重建

1. 安装支持 iOS 的 Xcode、Python 3、Meson、Ninja 和 pkg-config。
2. 获取 [上游 v0.0.1-beta 发布资产](https://github.com/karelrooted/libmpv/releases/tag/v0.0.1-beta) 中元数据列出的 XCFramework，按 `Packages/MPVKit/Dependencies/<库>/<库>.xcframework` 解包。
3. 在空的工作目录运行 `WORK=/tmp/yingyun-ffmpeg bash 内核/工具/构建FFmpeg发行库.sh`，从上游归档应用异步 VideoToolbox 补丁并生成七个 FFmpeg XCFramework。将产物按同样布局放进构建依赖目录。
4. 解压 libplacebo 与 Vulkan-Headers 源码归档，安装 Jinja2，设置 `LIBPLACEBO_SRC` 和 `VULKAN_HEADERS`，运行 `bash 内核/工具/构建libplacebo.sh`。将产物放进构建依赖目录。
5. 运行 `python3 内核/工具/构建原生内核.py --work /tmp/yingyun-mpv --artifacts "$PWD/Packages/MPVKit/Dependencies"`。

### 获取重链接材料

使用本发行版的用户可通过本仓库的 Issues 请求对应构建的预编译目标文件和重新链接指令。请提供 App 版本和构建号即可，避免发送设备信息、媒体路径或账号凭据。发行者随本版本提供至少三年有效的书面承诺，为收到本版本的用户提供 LGPL 2.1 第 6(a) 节所述材料，收费至多为实际分发成本。

可按适用许可证为个人使用修改 LGPL 库、重新链接，并为调试这些修改进行逆向工程。iOS 真机运行重新链接的 App 使用适用于设备的签名。
