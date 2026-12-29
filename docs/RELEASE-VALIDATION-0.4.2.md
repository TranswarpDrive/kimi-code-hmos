# 0.4.2 本地修复验证

构建与安装：2026-11-17；本机键盘验收：2026-11-18。仅为本地修复版，尚未创建或更新 GitHub Release。

## 故障与修改

0.4.1 在 MOR-M1 / API 26 上已授予 READ_PASTEBOARD，但用户在本机复制 QQ 图片并按 Ctrl+V 后没有附件。通过 HoKit 投屏观察，系统记录仅出现 QQ 写入剪贴板（ApplicationDefinedType 与 text/uri）；Kimi 收到物理按键，但没有相应剪贴板读取记录。

0.4.0 引入的窗口根节点 onKeyEventDispatch 供更新对话框处理 Esc 使用。该接口会接管发给子组件的按键，返回 false 不等于继续分发给 ArkWeb。改用子组件处理后的 onKeyEvent 冒泡回调，保留 Esc 关闭更新对话框。

依据：[华为按键事件说明](https://developer.huawei.com/consumer/cn/doc/harmonyos-references/ts-universal-events-key/)。修改不新增权限，不替换随包 Kimi Code 2.2.0 或用户在应用内更新的运行时。

## 已通过

- 完整 scripts/build.sh release：源码与版本检查、45 项 Node/ArkTS 测试及 7 项 Python 测试全部通过，真实上游搜索无跳过。
- ArkTS/C++ 编译、219 项运行时文件及 9 个可执行文件的 HAP 校验、既有证书签名通过。
- MOR-M1 / API 26 覆盖安装并启动，设备报告 versionName=0.4.2、versionCode=1003002；登录与历史会话仍显示。

## 实际键盘验收

已通过：用户在鸿蒙 PC 本机重新复制 QQ 图片，点击 Kimi 输入框并按实体键盘 Ctrl+V，确认出现图片附件。HoKit 投屏也观察到会话中正常显示该图片附件。

系统 PasteboardService 记录：QQ 于 2026-11-18 00:01:50.909 写入剪贴板（2 条记录，ApplicationDefinedType 与 text/uri）；com.kimicodehmos.app 于 00:01:52.490 和 00:02:23.401 读取剪贴板。与 0.4.1 只有 QQ 写入、Kimi 没有读取的失败记录形成对照。

结论：该设备上实际 Ctrl+V → 系统剪贴板读取 → Kimi 图片附件的完整链路已恢复。此项由用户实体键盘操作、HoKit 画面和系统记录共同确认，没有用 CDP paste 命令替代。

HoKit 当前普通投屏模式会拦截 Ctrl+V，读取 Mac 剪贴板中的纯文字再通过输入法发送，因此不能用该操作替代鸿蒙 PC 实体键盘的图片粘贴验收。

## 未重复验证

- 截图工具、系统图片查看器、浏览器复制图片等来源未在 0.4.2 上逐一复测，本次通过的来源为 QQ。
- 更新对话框 Esc 关闭、其他物理快捷键及多设备未单独回归，不能由本次 QQ 粘贴结果推断全部通过。

## 包校验值

- 已签名 HAP：8328a27e8bfe4e82c16dddbf3841465cd06accdfb0ef96ac68183a701e18ef91
- 未签名 HAP：dfedc04b02b765d45d87589ec46b7e38600e69986b978fe9c17d88fdb3f48089
