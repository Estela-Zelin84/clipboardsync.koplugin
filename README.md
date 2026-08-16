# KOReader 跨设备剪贴板同步 (ntfy 版)

通过 [ntfy.sh](https://ntfy.sh) 免费公共服务实现 KOReader 与手机之间的双向剪贴板同步。**不需要在手机上跑任何程序或服务**，手机和 Kindle 都只是 ntfy 的客户端。

## 工作原理

```
手机复制 → ntfy.sh 中转 → KOReader 拉取 → 写入剪贴板
KOReader 选中文本 → 推送到 ntfy.sh → 手机收到通知 → 复制
```

用两个频道避免自己收到自己发的内容：
- `<topic>-p2k`：手机 → Kindle
- `<topic>-k2p`：Kindle → 手机

## 文件说明

| 文件 | 说明 |
|------|------|
| `clipboardsync.koplugin/` | KOReader 插件，复制到设备插件目录 |

## 安装步骤

### 第一步：安装 KOReader 插件

将 `clipboardsync.koplugin` 文件夹复制到 KOReader 的插件目录：

- **Kindle**: `koreader/plugins/`（Kindle 存储根目录下）
- **Android**: `Android/data/org.koreader.koreader/files/koreader/plugins/`

重启 KOReader。

### 第二步：设置主题名

1. 在 KOReader 中打开菜单 → **Clipboard sync → Settings → Topic**
2. 输入一个不易猜到的名称，例如 `my-clip-a7x9k2`
3. 插件会自动创建两个频道：
   - `my-clip-a7x9k2-k2p`（Kindle → 手机）
   - `my-clip-a7x9k2-p2k`（手机 → Kindle）

### 第三步：手机端配置

#### iPhone / iPad

**接收 Kindle 推送的文本：**

1. 从 App Store 安装 [ntfy](https://apps.apple.com/us/app/ntfy/id1625396347)（免费）
2. 打开 ntfy → 点 **+** → 输入 `my-clip-a7x9k2-k2p`（你的主题名加 `-k2p`）
3. Kindle 推送文本后，手机会收到通知，点开即可看到全文，长按复制

**发送手机剪贴板到 Kindle：**

用 iOS「快捷指令」App 创建一个一键发送快捷方式：

1. 打开「快捷指令」App → 新建快捷指令
2. 添加操作 ①：**获取剪贴板**
3. 添加操作 ②：**获取 URL 内容**
   - URL：`https://ntfy.sh/my-clip-a7x9k2-p2k`（你的主题名加 `-p2k`）
   - 方法：**POST**
   - 请求体：选择「文本」，填入「剪贴板」变量
4. 点击右上角 → **添加到主屏幕**
5. 使用时：复制文字 → 点主屏幕上的快捷方式 → Kindle 上点 Pull from device

> **提示**：也可以用 ntfy App 自带的「发布」功能手动发送，但快捷指令更方便，一键完成。

#### Android

**接收 Kindle 推送的文本：**

1. 从 Google Play 或 F-Droid 安装 [ntfy](https://ntfy.sh)（免费）
2. 打开 ntfy → 点 **+** → 输入 `my-clip-a7x9k2-k2p`
3. Kindle 推送文本后，手机收到通知，点开查看，长按复制

**发送手机剪贴板到 Kindle：**

方式一 — ntfy App 内发布：

1. 打开 ntfy App → 点底部的发布图标（纸飞机）
2. Topic 填 `my-clip-a7x9k2-p2k`
3. Message 粘贴要发送的文本 → 点发布

方式二 — 用 Tasker / 快捷方式自动化（可选）：

创建一个 Tasker 任务：复制剪贴板 → HTTP POST 到 `https://ntfy.sh/my-clip-a7x9k2-p2k`，绑定到通知栏或桌面快捷方式。

## 使用方法

### 手机 → Kindle（手机复制，Kindle 粘贴）

1. 在手机上复制文本（或运行快捷指令发送）
2. 在 KOReader 中打开菜单 → **Clipboard sync → Pull from device**
3. 文本写入 KOReader 剪贴板，可在搜索框、笔记、字典输入框中粘贴

### Kindle → 手机（Kindle 复制，手机粘贴）

**方式一：选中文本直接推送**

1. 在 KOReader 中长按选中文字
2. 在弹出的选择菜单中点 **Push to device**
3. 手机收到 ntfy 通知，点开查看，长按复制

**方式二：推送已有剪贴板内容**

1. 在 KOReader 中复制文本到剪贴板（选中文本后点 Copy）
2. 打开菜单 → **Clipboard sync → Push clipboard to device**
3. 手机收到通知

## 优势对比

| 对比项 | 旧版（本地 Python 服务） | 新版（ntfy.sh） |
|--------|------------------------|-----------------|
| 手机端需要 | 运行 Python 脚本 | 只装 App + 快捷指令 |
| 网络要求 | 同一局域网 | 任何网络（含 4G/5G） |
| 后台运行 | 需要保持服务运行 | 不需要，按需收发 |
| 跨网络 | 不行 | 可以 |
| 延迟 | 即时 | 几秒（推送通知） |

## 安全说明

- ntfy.sh 免费版是公开的，知道频道名的人可以读取/发送消息
- **请使用不易猜到的频道名**（如 `my-clip-a7x9k2` 而不是 `test`）
- 如需加密传输，可以自建 ntfy 服务器并开启访问控制，在 KOReader 的 Settings → Server 中填入自建地址
- 不会传输任何账号密码，只有你主动复制/选中的文本

## 限制说明

- Kindle 上的剪贴板是 KOReader 内部剪贴板，拉取的文本只能在 KOReader 内部粘贴（搜索框、笔记、字典等）
- Kindle → 手机方向依赖 ntfy 推送通知，手机需要开启通知权限
- ntfy.sh 免费版消息缓存约 12 小时，Kindle 拉取时只能拿到最近的消息
