# 小左窗口（XiaozuoWindow）v0.1.0

iOS 原生壳子：窗口桌面 + muse.ai 网页登录 + 大圆动态头像。未签名 IPA，全能签安装。

## 功能（第一版）
- 窗口桌面：聊天 / 视频 / 浏览器三个窗口，可拖动（拖标题栏）、缩放（拖右下角）、全屏（绿色按钮）、最小化（橙色按钮）、关闭（红色按钮），底部任务栏点图标打开/置顶。
- 聊天窗口最小化后变成悬浮小圆头像，可拖动，点一下展开回聊天窗口。
- 聊天窗口内嵌 muse.ai 网页版，号1/号2/号3 三个独立登录容器（WKWebsiteDataStore 隔离），互不串号，登录态保留。只走网页登录，不逆向协议。
- 大圆动态头像（150pt，比 Muse 原生头像大）：待机/倾听/说话三段视频，点按钮切换状态，单解码器循环播放。
- 额度显示、检查更新为占位（额度 -- / 更新弹窗），后续版本接真数据。

## 流畅度设计（验收重点）
- 拖动/缩放：手势直接改 offset/transform，不走布局重排，不加动画，跟手走显示器刷新率；Info.plist 已开 CADisableMinimumFrameDurationOnPhone，允许 120Hz。
- 全屏/最小化/展开：弹簧曲线动画（response 0.42~0.45）。
- 视频：只有一个 AVQueuePlayer 解码器，状态切换只换播放项；头像视频上不叠 blur/滤镜（网页版卡顿的教训）；素材已压到 480×480/30fps，单段约 160KB。
- 未实测项：真机帧率需装上后用 Xcode Instruments 或肉眼拖动验证，本机无 Mac 未能跑真机/模拟器。

## 构建路线（为什么这样）
- 本机是 Linux、无 Mac/Xcode，老板是 Windows + 全能签，所以用 GitHub Actions 的 macOS runner 云端构建未签名 IPA，公开仓库免费。
- 工程用 XcodeGen（project.yml）生成，避免手写 project.pbxproj。
- 参考了叠号（ldjx7/multi-agent-account-manager，Apache-2.0，Tauri 2）和 muse-switcher（SwiftUI+WKWebView）的思路，但本应用为从零写的 SwiftUI 壳子，未复制其代码。

## 老板下一步（细到点哪里）
1. 注册/登录 GitHub（github.com），点右上角 + → New repository，名字填 xiaozuo-window-app，选 Public，点 Create repository。
2. 把本目录推上去（小左可代劳：老板把 GitHub 用户名发来，或在本机终端执行）：
   git remote add origin https://github.com/<你的用户名>/xiaozuo-window-app.git
   git push -u origin main
3. 打开仓库页 → 点 Actions 标签 → 左侧选 Build unsigned IPA → 点 Run workflow → 绿色按钮确认。等约 5~10 分钟变绿勾。
4. 点进这次运行 → 页面底部 Artifacts → 下载 XiaozuoWindow-unsigned-ipa，解压得到 XiaozuoWindow-unsigned.ipa。
5. 手机上打开全能签 → 导入这个 IPA → 签名安装（占一个自签名额；覆盖更新不占新名额）。
6. 打开「小左窗口」→ 聊天窗口里登录 muse.ai（号1/号2/号3 分别登三个号）→ 拖标题栏试窗口、拖右下角缩放、点橙色按钮看悬浮头像、点绿色按钮全屏。

## 已知限制
- muse.ai 网页版在 WKWebView 里登录可能被 Google 登录拦截；叠号的办法是导出 Cookie 导入，本版未做，先实测能不能直接登。
- 免费 Apple ID 签名 7 天过期、最多 3 个自签应用；企业证书则看证书有效期。
- 额度显示和检查更新是占位；群聊、克隆声音朗读未做，下一版再加。
