local _ = require("gettext")
return {
    fullname = _("剪贴板同步(增强版)"),
    description = _([[通过 ntfy.sh 在本设备与手机之间同步剪贴板文本。

增强版 —— 支持全自动同步:
• 选中文本自动推送到手机
• 定时自动拉取手机剪贴板
• 智能去重,避免循环同步
• 所有自动化功能可独立开关

无需伴侣服务——两台设备都作为免费 ntfy.sh 中继服务的客户端,
可在任何网络下使用。

双向同步:
- 将选中文本或剪贴板推送到手机
- 从手机拉取剪贴板到 KOReader

基于 ntfy.sh 开发——感谢 Philipp C. Heckel 提供了
这款优秀的免费开源 pub/sub 服务。
https://github.com/binwiederhier/ntfy

采用 GPL-3.0 许可证。]]),
}
