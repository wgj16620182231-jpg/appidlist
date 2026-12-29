# 包名与图标（AppIDList）

列出 iPhone 里已安装应用的**图标 + 名称 + Bundle ID**，点一行复制 Bundle ID，
可保存单个图标到相册/分享，也可一键批量导出全部图标 ZIP（`icons/<BundleID>.png`）
加 `apps.csv` 清单（名称,Bundle ID,图标文件名）。

- Bundle ID：`com.wgj.appidlist`
- 最低系统：iOS 17（主要目标 iOS 27）
- 界面：SwiftUI 中文

## 安装方式：普通签名版（非越狱）

这是普通未签名 `.ipa`，**不是越狱插件**，不用 TrollStore、不是 `.tipa`/deb、
不需要 root 权限。用自己的证书签名后，在非越狱 iOS 27 设备上安装使用。

签名注意事项：

- **签名时不要修改 Bundle ID**（保持 `com.wgj.appidlist`），或在签名工具里开启
  「匹配描述文件标识」类选项。枚举技术要求签名后的 `application-identifier`
  与实际安装的 Bundle ID 一致，改了可能导致枚举失效。
- entitlements 保持最小化，不需要 App Group 等特殊权限，普通证书即可签。

## 图标来源

1. 导入 IPA 提取的图标（签名安装/下架应用最可靠）
2. 本机系统图标（部分 iOS 版本会返回占位图，应用会自动识别并跳过）
3. Apple App Store lookup 按 Bundle ID 拉取的高清图标（需用户同意联网，
   只向 Apple 发送 Bundle ID 和商店地区，可在应用内关闭）
4. 占位图（首字母色块）

签名安装或已下架的应用在 App Store 查不到图标时，可在应用内导入该 App 的 IPA
提取松散图标 PNG 并绑定到对应 Bundle ID。若图标只存放在 `Assets.car` 中，
本工具无法提取，会明确提示。

## 隐私与最小权限

只读取应用清单元数据（名称、Bundle ID、类别），不读取其他应用的数据内容，
不做文件浏览/清缓存等无关功能。联网只向 Apple lookup 发送 Bundle ID 拉图标，
首次使用会明示并提供开关。

## 诊断

应用内「诊断」页显示每条枚举路线的成功/失败、识别数量和日志，可一键复制
诊断文本。枚举效果需在真机 iOS 27 上实测确认。

## 开源致谢与许可证

应用枚举技术参考以下开源项目，遵循 GPL-3.0 许可证（见仓库内 `LICENSE`）：

- [lostfnm/hotd0g](https://github.com/lostfnm/hotd0g)（GPL-3.0-or-later）
- [kolbicz/WQFiles](https://github.com/kolbicz/WQFiles)（GPL-3.0）

本项目代码以 GPL-3.0 发布。复用的上游代码保留其原始署名与许可证声明，
不声称为原创。
