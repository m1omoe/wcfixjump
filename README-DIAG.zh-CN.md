# WCPopDiag.dylib 使用说明（微信分享弹窗闪退诊断 · 只记录不修复）

用途：抓点分享闪退那一刻的现场——是谁弹的弹窗、弹窗的 popover
锚点是不是空的、未捕获异常的 name 和 reason 原文（系统 .ips
崩溃日志里没有这一项）。本库不改任何原行为。

## 注入步骤（LCSign）

1. 用你现在会闪退的那个微信包，把 `WCPopDiag.dylib` 注入到
   **ProtobufLite3**（没有则 ProtobufLite），或直接注入微信主
   程序也可以。其他插件保持你现在的样子，不要增减——诊断的
   就是你现在的组合。
2. 签名安装，打开微信，界面右下角会多一个红色小圆「诊」按钮
   （可以拖动），说明诊断库已加载。

## 复现和取日志

1. 照常点一次分享，让它闪退。
2. 重新打开微信，点一下「诊」按钮 → 系统分享 → 把
   `WCPopDiag.log` 发到 Muse 对话里。
   （分享的锚点就是按钮本身，不会走会崩的那条弹窗路径。）
3. 日志里重点看三行：`PRESENT ...`（谁弹的、锚点是否 nil）、
   `POPOVER-WILL-BEGIN ...`、`EXCEPTION name=... reason=...`。
   长按「诊」按钮清空旧日志。

## 参数

- 架构 arm64，最低 iOS 15.0，依赖 Foundation / UIKit，
  已 ad-hoc 签名，LCSign 注入后会用你的证书重签。
- 源码 `WCPopDiag.m` 同仓库。
