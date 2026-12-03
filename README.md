# 身体检测 (BodyMonitor)

伊森的个人 iOS App：不经小米运动健康，直接通过 BLE 连接 **小米手环 10**（标准版）。
iOS 17+，SwiftUI，iOS 26 液态玻璃（低版本回退到 material），ProMotion 120Hz。

基于 [cobanov/freeband](https://github.com/cobanov/freeband)（MIT，见 `LICENSE`）改造：
中文界面、液态玻璃、Apple 健康写入、二维码识别手环、小米账号登录取密钥（非官方）。

## 构建

没有 Mac：GitHub Actions（`macos-26`，Xcode 26）→ `xcodegen generate` →
`xcodebuild CODE_SIGNING_ALLOWED=NO` → 打包 `Payload/ShenTiJianCe.app` 为未签名 IPA（artifact
`shentijiance-unsigned-ipa`），用全能签自签安装。

- Bundle ID：`com.ethan.shentijiance`
- Apple 健康需要签名证书/描述文件带 HealthKit 能力；否则开关会提示无法访问，其他功能不受影响。

## 致谢 / 协议参考

- Freeband (MIT) — BLE V2 认证（FE95 / 005E / 005F）、活动文件解析、睡眠/恢复/负荷评分。
- Gadgetbridge (AGPL) — 仅作协议事实参考，未复制代码。
- 小米云取密钥的流程参考了 Xiaomi-cloud-tokens-extractor (MIT)、ha_miband (Apache-2.0)、huami-token (MIT) 公开描述的接口，Swift 代码为重新实现。非官方，随时可能失效。

与小米公司无关。小米、小米手环、小米运动健康是小米公司的商标。
