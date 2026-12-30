# QuietDesk 账号内核第三方组件

- `golang.org/x/crypto` v0.55.0 用于固定密码的 Argon2id。账号模块还直接使用 `golang.org/x/sys` v0.47.0 实现各平台的网络唤醒和系统调用。两个模块均使用 Go Authors 的 BSD 3-Clause 许可。账号助手可能按自身 Go 模块解析到同接口的较新版本。 [Go 密码库许可](https://go.googlesource.com/crypto/+/refs/tags/v0.55.0/LICENSE) · [Go 系统库许可](https://go.googlesource.com/sys/+/refs/tags/v0.47.0/LICENSE)
