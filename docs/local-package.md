# 本地打包

仓库根目录提供本机入口，日常打包无需 GitHub CLI。脚本读取当前干净提交，保留版本文件的开发基值。中间文件在 `work/local-package/`，结果在 `outputs/local/preview-版本-构建号-提交前12位/平台/`。已有输出不会被覆盖。包目录内的 `package.json` 记录来源和摘要，供维护者复核，不作下载附件。

## 按平台构建

在已安装相应工具链的机器上执行所需命令。可以一次指定多个目标。依赖首次下载或工具链准备仍可能需要网络，构建不会启动 Actions 或上传附件。

```sh
python3 scripts/local_package.py macos
python3 scripts/local_package.py windows
python3 scripts/local_package.py ios android
python3 scripts/local_package.py linux-amd64
python3 scripts/local_package.py linux-arm64
python3 scripts/local_package.py relay
python3 scripts/local_package.py relay-images
```

| 目标 | 环境和产物 |
|---|---|
| macos | Mac 和 Xcode。构建 Universal 应用，校验三个可执行文件及签名，导出 DMG、应用 ZIP、公开源码和校验表。预览使用独立标识和 ad hoc 签名。 |
| windows | Mac、Rust 和锁定的 llvm-mingw。通过 `ISCC_PATH` 指定接受 Inno Setup 6 命令行的本机编译器或兼容适配器。生成 x64、ARM64 便携包和安装包。默认未签名。 |
| ios | Xcode，生成需自行签名的 IPA。 |
| android | Android SDK、NDK、JDK 21。预览使用独立应用 ID 和测试密钥，导出两个 APK。 |
| linux-amd64、linux-arm64 | 在对应架构的 Debian 系统或隔离环境分别构建桌面 deb。 |
| relay | Go 工具链。构建六个二进制文件、两份 Linux 归档及 Docker 源码和部署包。 |
| relay-images | 支持两个架构的 Docker Buildx 和运行环境。分别导出镜像归档，检查平台和版本。仅移除本次创建的临时镜像标签。 |

各平台工具链和测试见[开发与构建](development.md)。预览文件只供本地验证。不要覆盖已安装的版本。临时签名无法保证 macOS 对升级包的信任或系统权限延续。
