# yamabiko-harmony · HarmonyOS NEXT Tsubasa VPN 客户端

基于上游 [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa)（PolyForm Noncommercial 1.0.0）交叉编译为 HarmonyOS NEXT (`arm64-v8a`) 原生动态库，配合 C++ N-API 与鸿蒙原生 `VpnExtensionAbility` 封装的纯血鸿蒙 VPN 客户端。

## 功能特性（v0.4.0）
- **Tsubasa 核心协议**：支持 UDP + FEC 前向纠错 + HARQ + **QUIC 拟态** / OBFS 混淆，专为高延迟/高丢包跨国线路优化。
- **Streams 流加速模式（可开关）**：内置 `gVisor netstack` 接管 TCP 走 Tsubasa Streams 消除队头阻塞，UDP 走原生 FEC 包隧道；自动设 `48 MiB` 内存上限触发低内存窗口，防止鸿蒙 `:vpn` 扩展 OOM；服务端不支持时自动回落包模式。
- **分应用路由**：支持 **绕过国内常用 App**（内置 33 个国产常用鸿蒙 App，含微信/支付宝/淘宝/京东/银行/出行等，支持全选/默认/清空与自定义包名）、**仅代理指定 App**、**全局代理** 三种模式。
- **多节点管理**：支持剪贴板一键导入（鸿蒙免权限安全控件 `PasteButton`）、批量导入、切换与删除，兼容 `tsubasactl` / `yamabiko` 的 `tsubasa://` 链接。
- **实时遥测与探测**：0.5s 刷新上传/下载速率、累计流量、实时/最低延迟、外层丢包与 FEC 恢复计数、当前活跃 Streams 流数；支持一键重连与经由隧道实测 Google 204 连通性及真实出口 IP。

## 目录结构
- `core/tsubasa/`：上游 Tsubasa Go 内核 + 鸿蒙适配层（`tun/fromfd_linux.go`、`cmd/ohosbridge/`）
- `core/build-so.sh`：使用 Go (`GOOS=android GOARCH=arm64`) + OpenHarmony NDK `clang` 交叉编译无 `initial-exec TLS` 重定位的 `libtsubasa_core.so`
- `app/`：HarmonyOS NEXT Stage 模型工程（C++ N-API `libtsubasa_napi.so` + `TsubasaVpnAbility` + ArkTS UI）
- `app/build.sh`：调用 `ohpm` + `hvigorw` 一键编译未签名包 `app/dist/yamabiko-harmony-unsigned.hap`

## 编译环境与步骤
需预先安装 Go（1.25+ / 1.27）与 HarmonyOS Command Line Tools（含 OpenHarmony Native NDK、`ohpm`、`hvigorw`）：

```bash
# 1. 编译 Go 核心动态库（输出至 app/entry/libs/arm64-v8a/libtsubasa_core.so）
bash core/build-so.sh

# 2. 编译未签名 HAP（输出至 app/dist/yamabiko-harmony-unsigned.hap）
bash app/build.sh
```

## 真机签名与安装（HarmonyOS NEXT）
1. 使用 **DevEco Studio** 打开 `app/` 或使用 **HoKit** 对 `app/dist/yamabiko-harmony-unsigned.hap` 进行个人签名并安装（可按需在 `app/AppScope/app.json5` 修改 `bundleName`）。
2. 首次启动会弹出系统 VPN 授权提示，允许后即可工作。
3. 打开 App，在「节点」页粘贴 `tsubasa://...` 链接并保存，返回「连接」页点击 **启动 Tsubasa VPN**。

## 说明与许可
- 移动端非 root 沙箱无 `CAP_NET_RAW`，默认走 UDP 传输（不启用 raw socket Fake-TCP）。
- 自动将自身包名加入 `blockedApplications` 防止路由回环。
- 本项目内嵌/派生自 `AFK-in-RL/tsubasa`，遵循上游 **PolyForm Noncommercial License 1.0.0**，仅限个人非商业学习与自用。
