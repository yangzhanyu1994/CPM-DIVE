# 参与贡献 / Contributing

欢迎为 **CPM DIVE** 提交问题反馈、改进建议与 Pull Request。

## 开发与验证

需要 macOS 14+ 与 Swift 6.4+（完整 Xcode）：

```sh
git clone https://github.com/yangzhanyu1994/CPM-DIVE.git
cd CPM-DIVE
scripts/check-portable.sh
scripts/test.sh
scripts/package-app.sh --install
open "$HOME/Applications/CPM DIVE.app"
```

## 提交准则

- **零第三方依赖**：保持纯 SwiftPM 与系统框架实现。
- **严格并发与零警告**：提交前通过 `swift build -Xswiftc -warnings-as-errors` 与 `scripts/check-portable.sh`。
- **模块边界**：`CPMDiveCore`、`CPMDivePlatform`、`CPMDiveProviders`、`CPMDiveRuntime` 保持跨平台可编译，不直接 `import` Apple 私有框架。
- **安全红线不可放宽**：不得绕过 `Sources/CPMDiveCore/Safety` 对密码框、密码管理器与网页指令注入的拦截。
- **隐私脱敏**：测试与日志中严禁包含真实密钥、个人信息或屏幕敏感文本。

## 问题反馈

可通过菜单栏 **报告问题…** 复制脱敏诊断信息并前往 X 联系 [@Yangzhanyucfoz](https://x.com/Yangzhanyucfoz)，或在仓库内提交 Issue。

所有贡献均默认遵循本项目 [LICENSE](LICENSE)（Apache License 2.0）。
