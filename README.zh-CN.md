# WCFixJump.dylib 使用说明（微信自签分享跳转修复 · LCSign 注入 ProtobufLite）

只做一件事：修复微信用第三方/个人证书重签后，从相册、文件等
App 分享到微信跳不过去 / 跳过去没内容，以及无后台时消息详情
头像不显示。原理与注入位置和 WCRefine 设置页「修复自签分享跳转」
的说明一致：把本库注入 ProtobufLite3（没有则 ProtobufLite），
微信主程序和分享、通知等扩展都会加载它；它把微信写死的原应用组
（group.com.tencent.xin 等）的共享容器请求，重映射到你证书
描述文件里实际的应用组上。签名正常时原请求不失败，本库不介入。

## 注入步骤（LCSign）

1. 准备解密版微信 IPA（和你现在装 WCRefine 的那个包同一个即可）。
2. LCSign 里按它注入 framework 的方式，把 `WCFixJump.dylib`
   注入到 **ProtobufLite3**（包里没有 ProtobufLite3 就注入
   **ProtobufLite**），不要注入到微信主程序——主程序那份管不到扩展。
3. 应用组不用填、不用改 Info.plist：本库启动时自己读描述文件里
   的 application-groups。多开用户注意：每个分身用各自的描述
   文件读各自的组，天然不串号；若你同时用 WCRefine 且在它里面
   手选了应用组，想让两边完全一致，可在微信 Info.plist 加一条
   `WCFixJumpGroup`（字符串）填你选的那个组，本库会优先用它。
4. WCRefine 里「修复自签分享跳转」开关保持开着（主进程那半归它管），
   用你自己的证书签名安装。

## 验证

- 装好后从相册分享一张图到微信：能正常跳进微信并带图即生效。
- 日志：Console / 崩溃日志里搜 `WCFixJump`，能看到
  `actualGroups=...` 和 `container remap ... -> group....` 记录；
  若显示 `no application-groups found`，说明这份描述文件没带
  应用组权益，需要换带 App Group 的描述文件签。

## 参数

- 架构 arm64，最低 iOS 15.0，只依赖 Foundation，已 ad-hoc 签名，
  LCSign 注入后会用你的证书重签。
- 源码 `WCFixJump.m` 同仓库，日后微信改版要改直接重编。
