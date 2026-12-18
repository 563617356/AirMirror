# AirMirror（探测版）

把 iPad 变成 AirPlay 接收端的第一步验证。**这个版本只做设备发现和握手，不解码、不显示画面。**

## 目标

确认两件事：

1. 这台 iPad 能出现在 iPhone 的「屏幕镜像」列表里；
2. iPhone 点选后，App 能收到并记录握手请求（`/info`、`/pair-setup`、`SETUP` 等）。

只有这两步验证通过，才值得继续做 VideoToolbox 解码和画面渲染。

## 原理

- 用系统 `NetService` 广播 `_airplay._tcp` 和 `_raop._tcp`，TXT 字段按 UxPlay 的实现填写（`model=AppleTV3,2`、`features=0x5A7FFEE6`、固定的 `pi`）。
- 用 BSD socket 在 7000 端口起一个最小 HTTP/RTSP 服务，对发现与协商请求返回格式正确的响应，让客户端保持连接。
- 所有收到的请求都显示在界面上，方便判断握手走到哪一步。

没有 FairPlay 解密、没有视频解码——这些是下一阶段的事。

## 使用

1. 安装未签名 IPA（需自签或全能签，Bundle ID `com.opminiscreen.airmirror`）。
2. 打开 App，点「启动」，保持 App 在前台。
3. iPhone 连同一个 Wi-Fi，打开「屏幕镜像」，找名为 `iPad AirMirror` 的设备。
4. 点选它，观察 App 里的握手日志。

把日志内容反馈回来，就能判断下一步该补哪一层。

## 已知限制

- App 退到后台后 iOS 会挂起广播和监听，所以测试时必须保持前台。
- 就算设备出现、握手开始，也不会有画面——这是预期。
- 受 DRM 保护的内容即使将来支持镜像也无法显示。

## 来源与许可

广播参数和握手字段参考 [UxPlay](https://github.com/FDH2/UxPlay)（GPL-3.0）。本项目仅摘取协议交互所需的常量与流程描述，未包含其 FairPlay 密钥表或解码代码。生成清单见后续提交。
