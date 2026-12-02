<div align="center">

# Tieba Plus

**基于 [TiebaLite-IOS](https://github.com/toamdou/TiebaLite-IOS) 二次开发的第三方百度贴吧 iOS 客户端** ；最低 iOS 17

[![Build iOS Unsigned IPA](https://github.com/linzifeng07/tieba-plus/actions/workflows/build-ipa.yml/badge.svg)](https://github.com/linzifeng07/tieba-plus/actions/workflows/build-ipa.yml)
![Base Version](https://img.shields.io/badge/base-TiebaLite%202.2.0-208AEF)
![Platform](https://img.shields.io/badge/platform-iOS%2017%2B-208AEF)
![License](https://img.shields.io/badge/License-GPLv3-blue.svg)
![Stack](https://img.shields.io/badge/Swift%206%20%C2%B7%20UIKit-native-blue)

<img src="docs/screenshots/home.png" width="24%" alt="关注页" />
<img src="docs/screenshots/explore.png" width="24%" alt="动态页" />
<img src="docs/screenshots/profile.png" width="24%" alt="我的页" />
<img src="docs/screenshots/settings.jpg" width="24%" alt="设置页" />

</div>

---

> **二次修改声明（GPL-3.0）**
> 本项目 Fork 自 [`toamdou/TiebaLite-IOS`](https://github.com/toamdou/TiebaLite-IOS)（原版 v2.2.0），在保留原项目结构与 **GNU GPL-3.0** 开源协议的前提下，进行了功能扩展与缺陷修复（最近修改日期：2026-11-30）。本项目为独立维护的二创修改版本，如遇到二创相关问题请在本仓库提交 Issue，勿打扰上游原作者。

---

## 🚀 相比原版 TiebaLite-IOS 的新增与修复

- **发帖 / 回帖 / 楼中楼发言**：支持在吧内发新帖、帖子内回复、楼中楼回复，支持上传图片，完整接入官方 Protobuf 写接口（`cmd=309730` / `cmd=309731`）及安全验证码（九宫格点选 / 滑块 / AI 网页验证 / 图形验证码）闭环
- **原生私信（IM）**：接入贴吧私信 WebSocket 协议（RSA+AES 握手、增量同步、实时推送、已读回执），支持在「消息 → 私信」查看会话、从用户主页发起私信、发送文字/贴吧表情与图片私信
- **消息中心红点与双击快捷交互**：
  - 顶部四栏（「回复我的」「提到我的」「赞我的」「私信」）各自独立显示未读小红点
  - **双击底栏「消息」**：一键已读，立即清除全部四栏红点、列表红点、私信未读与角标
  - **双击顶部任意分类标签**：自动切换并循环滚动定位到带有红点的未读消息
- **帖子投票卡片**：支持查看并参与帖子内投票
- **彻底移除直播内容**：移除信息流及各入口中的直播卡片与直播相关展示
- **iPhone Duo 折叠屏原生适配**：解除竖屏锁死支持全方向开合与悬停姿态、以 `regular × regular` Size Class 替代设备类型硬编码实现折叠外屏底栏与展开内屏侧栏无缝切换、全应用列表与首页支持左右非对称安全区动态重排、清除 `UIScreen.main`，CI 升级至 `Xcode 27 / iOS 27.1+ SDK` 原生构建
- **关键 Bug 修复**：
  - 修复 **iPadOS 登录态获取异常**导致点赞与评论报「用户未登录或登录失败」的问题（强制登录/验证码 `WKWebView` 移动端模式、清理旧会话 Cookie、优先提取 `tieba.baidu.com` 专属 `STOKEN` 并支持手动导入 `BDUSS / Cookie`、修复全新安装 `_client_id` 空串缓存与游客 `tbs` 覆写、补齐点赞 `tbs` 自动续期重试与重登引导）
  - 修复**用户拉黑与解除黑名单**失效问题（切换至官方 Protobuf `setUserBlack` `cmd=309697`，并保留旧版签名接口兜底）
  - 修复**「赞我的」**列表不显示图标、用户名与正文的问题
  - 修复**帖子评论区**偶尔显示评论数但列表未刷新、需反复切换「仅看楼主」才加载的问题

---

## ✨ 完整功能一览

### ✅ 已实现

**浏览与互动**

- ✅ 关注页：关注吧列表、最近访问、关注吧动态
- ✅ 动态页：推荐 / 关注 / 热榜（已过滤广告与直播）
- ✅ 吧页：分类浏览、排序、吧资料、单吧签到、关注 / 取关、**发新帖（支持配图）**
- ✅ 帖子页：楼层列表、楼中楼、父回复引用、楼层排序、**回复 / 楼中楼发言（支持配图与验证码）**、**帖子投票**
- ✅ 搜索：吧 / 帖 / 人
- ✅ 消息中心：回复我的 / 提到我的 / 赞我的 / **原生私信（文字、表情、发图）**，分栏红点、双击定位未读、双击底栏一键已读
- ✅ 用户主页：资料与发帖浏览、关注 / 取关、**私信入口**、**拉黑 / 取消拉黑**
- ✅ 历史记录、收藏夹、屏蔽词 / 屏蔽用户 / 云端黑名单 / 屏蔽吧
- ✅ 登录：百度通行证 WebView 授权
- ✅ 点赞 / 取消点赞、收藏 / 取消收藏、一键签到 + 灵动岛 Live Activity

**体验**

- ✅ 深色模式（含 AMOLED 纯黑）
- ✅ 液态玻璃顶栏 / 底栏与原生转场（iOS 26+，兼容 iOS 17+）
- ✅ 触感反馈、图片查看器、视频播放、阅读字号、省流量模式、iPad 适配

### ❌ 仍未实现

- ❌ 远程推送通知（无付费开发者证书推送权限，采用前后台拉取同步）
- ❌ 直播观看（已刻意移除）

---

## 📁 项目结构

```
TiebaLite/                  App 目标：入口、Info.plist、资源、Icon Composer 图标
Extensions/TiebaLiveActivity/ 灵动岛小组件扩展（独立 target）
Sources/TiebaNative/        主模块（唯一 Swift module，按功能分区）
  App/                        引导、会话、路由与导航壳、深链、更新
  Core/                       存储（SQLite/KV/Keychain/Cookie）、偏好、后台任务、触觉、几何
    IM/                       原生贴吧私信 WebSocket 客户端、协议、加解密与本地库
    Networking/               所有 HTTP / Protobuf API 客户端
    Proto/                    protobuf 编解码、视图模型映射、生成代码
  UI/                         Chrome（顶栏/底栏）、通用控件、原生行列表、图片与查看器
  Features/                   按页面分：Home / Explore / Forum / Thread / Search
                              / Profile / Messages / Settings / Auth / Web
Vendor/                     源码内嵌的第三方库（Nuke、JXPhotoBrowser、SwiftProtobuf）
Signing/                    设备签名描述文件（内容不入库，CI 现场生成占位件）
```

本地构建：`bazel build //:AppStripped --config=ci --config=release`

## 📱 安装（SideStore / AltStore）

从本仓库 [Releases](https://github.com/linzifeng07/tieba-plus/releases) 或 GitHub Actions 下载**未签名 IPA**，通过 SideStore / AltStore 使用自己的 Apple ID 重签侧载安装。

---

## 🙏 致谢

本项目基于以下优秀开源项目，特此致谢：

- [toamdou/TiebaLite-IOS](https://github.com/toamdou/TiebaLite-IOS) — 纯原生 Swift/UIKit iOS 版上游原项目
- [HuanCheng65/TiebaLite](https://github.com/HuanCheng65/TiebaLite) — Kotlin 原版
- [zzc10086/TiebaLite](https://github.com/zzc10086/TiebaLite) — Kotlin 版 fork
- [Starry-OvO/aiotieba](https://github.com/Starry-OvO/aiotieba) — 贴吧协议与私信/拉黑接口参考
- [n0099/tbclient.protobuf](https://github.com/n0099/tbclient.protobuf) — 百度贴吧客户端 protobuf 定义合集

## 📄 许可证

本项目严格沿用上游项目的 [GNU General Public License v3.0 (GPL-3.0)](LICENSE) 协议开源。

## ⚠️ 免责声明

1. **第三方客户端与风控风险**：本软件及源码**仅供学习交流使用，严禁用于商业用途**。本项目与百度官方无关，发帖、回复（含楼中楼）及私信等功能均基于公开社区协议实现。使用第三方客户端进行高频发帖、回复、私信或在异常网络/账号环境下操作，可能触发百度贴吧官方安全风控，存在弹出验证码、吞贴、功能受限、禁言乃至账号封禁等风险。
2. **内容合规与自担责任**：请严格遵守国家法律法规及百度贴吧社区规范，使用本项目产生的一切内容合规责任、账号异常、数据丢失及直接或间接后果均由使用者本人独立承担；首次打开应用需完整阅读并手动输入 `我已阅读并同意该免责声明` 后方可继续使用。
3. **版权归属**：百度贴吧相关 API 与数据版权归百度所有。如对账号安全有顾虑，请直接使用百度贴吧官方客户端操作。
