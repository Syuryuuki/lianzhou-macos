# 开发流程与规范

按这份指南准备连舟的开发环境、检查改动并提交 PR。

## 准备环境

1. 在 Apple 芯片或 Intel Mac 上安装支持 Swift 6 的 Xcode。运行 `xcodebuild -version` 确认命令行能使用 Xcode。
2. 打开 `macos/EZ4Connect.xcodeproj`，选择共享 scheme `EZ4Connect`。
3. App 的部署目标是 macOS 13。运行 XCTest 的开发机需要 macOS 14 或更新版本。

## 从开分支到提交 PR

下面的命令以 `origin` 指向主仓库为例。使用 Fork 时，把命令里的 `origin` 换为指向主仓库的远端名，再把开发分支推到自己的 Fork。

1. 在仓库根目录确认工作区状态，从最新的 `main` 开分支。分支名简短说明用途。

   ```bash
   git status --short --branch
   git fetch origin
   git switch --no-track -c fix/profile-schema origin/main
   ```

2. 改动后按下文完成适用的验证。暂存本次要提交的文件，检查空白格式和暂存内容。

   ```bash
   git diff --cached --check
   git diff --cached
   ```

3. 每个提交围绕一个修改目的，提交信息用一句简短中文说明改了什么。
4. 发 PR 前更新主分支引用，确认当前分支和准备合并的改动。

   ```bash
   git fetch origin
   git status --short --branch
   git diff origin/main...HEAD
   ```

5. 推送开发分支后，向主仓库的 `main` 提 PR。写明改动原因、用户能看到的变化、实际运行的检查和结果。界面改动附脱敏截图，手工验收写明操作和结果。
6. 合并前处理评审意见，确认适用的 CI 检查已通过。

## 代码放在哪里

- `macos/App` 管理应用生命周期、窗口、菜单栏和全局状态。
- `macos/Features/Main` 放主窗口、连接状态、登录界面和应用偏好。`macos/Features/Settings` 放连接配置编辑和旧配置导入界面。
- `macos/Connection` 放连接配置模型、会话、核心启动参数、输出解析和重连策略。
- `macos/Platform` 封装核心进程、日志、系统代理、网络监测、登录项和更新检查。
- `macos/Storage` 管理配置、钥匙串、旧配置解析和代理状态记录。
- `macos/Tests` 放 XCTest。`macos/Scripts` 放制包和审计等脚本，Python 测试放在 `macos/Scripts/tests`。

沿用相邻 Swift 文件的写法。用 4 个空格缩进，代码标识符用英文，界面文案用中文。注释解释实现原因和容易误解的边界。工程启用了 Swift 6 和严格并发检查。[构建配置](macos/Config/Base.xcconfig)

新增 Swift 文件时，在 Xcode 的 File Inspector 中检查 Target Membership。应用源码加入 `EZ4Connect`，测试源码加入 `EZ4ConnectTests`。引入 macOS 13 之后才提供的 API 时，检查系统版本并保留 macOS 13 上的可用行为。

## 配置兼容与敏感数据

- 调整配置字段时，为已保存的配置提供默认值或迁移路径，并用旧格式样例验证。变更配置目录、钥匙串标识或 bundle identifier 时，同时验证已有配置和已保存的凭据。
- 沿用 `ProfileStore` 的原子写入和 `KeychainStore` 的凭据存储。修改导入逻辑时，按受影响的行为验证旧配置、重复项或警告提示。
- 测试使用虚构域名、占位账号和临时目录。传入 `AppLogger` 的日志先脱敏。公开提交、日志和 PR 截图中的 VPN 地址、账号、密码、认证票据和设备授信数据都要移除。

## 按改动类型验证

### 文档

检查改动的链接能打开，链接到标题的还要确认能跳到对应章节。暂存后按上面的步骤检查差异。仅改根目录的 `README.md` 或 `CONTRIBUTING.md` 时，走这套本地检查。

### Swift 与 XCTest

修改应用代码或 Xcode 工程后，运行离线 XCTest 和 Release 构建。修复了可复现的问题时，用测试覆盖出错的行为。[构建与测试命令](macos/README.md#在仓库根目录构建和测试)

### 制包脚本

修改制包、审计或体积统计脚本及其测试后，从仓库根目录运行以下命令。

```bash
python3 -I -B -m unittest discover -s macos/Scripts/tests
```

### 真机验收

改到真实 VPN 登录、换网重连、系统代理、钥匙串或登录项时，在受影响架构的 Mac 上验证实际操作。改动系统代理时，检查断开或退出后能否恢复原设置。发布前在 macOS 13 上验证安装、启动和普通代理连接。改动应用内更新时，分别验证两个架构的安装包和升级。

### 持续集成

推送到 `main` 或向 `main` 提 PR 时，如果改动命中 `macos/**`、工作流文件、`LICENSE` 或 `UPSTREAM.md`，CI 会在 Apple 芯片和 Intel Mac 上分别运行脚本测试、工程与工作流审计、离线 XCTest 和 Release 构建，并核对产物架构。[Swift 工作流](.github/workflows/swift-macos.yml)

## 发行与上游

打包、版本号、标签和 GitHub 发行设置见现有说明。[制包与发行说明](macos/README.md#用固定核心制作安装包)

更新 VPN 核心时，核对两个架构的固定版本、校验值、对应源码和许可证。[Apple 芯片核心锁](macos/CoreBinary.lock.json) · [Intel 核心锁](macos/CoreBinary.x86_64.lock.json) · [项目来源与许可证](UPSTREAM.md)
