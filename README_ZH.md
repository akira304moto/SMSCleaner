# <img src="Resources/readme_icon.png" width="36" align="absmiddle" alt="SMSCleaner"> SMSCleaner（信息搜索删除工具）

[English](README.md) | 中文

一款面向 macOS 14+ 的原生 AppKit 桌面工具，用于快速检索本机「信息（Messages）」数据库（`~/Library/Messages/chat.db`），并将选中的垃圾短信或验证码批量移入系统的「最近删除」。仅需 Command Line Tools 即可编译，无第三方依赖。

## 工作原理

- macOS 14 及以上版本的「最近删除」由 `chat.db` 中的 `chat_recoverable_message_join` 表记录。
- 删除操作会将选中消息写入 `chat_recoverable_message_join`（标记 `ck_sync_state = 0` 待同步）并从 `chat_message_join` 摘除关联，与系统「信息」App 行为一致，而非直接物理抹除；在「最近删除」视图中可一键撤销删除。
- 「备份 chat.db 到下载」与「重启“信息”和 imagent」均为独立操作按钮，删除操作本身不会强行自动重启或覆盖备份，将控制权留给用户。

## 核心特性

- **多维即时搜索**：
  - 支持按 **全部字段 / 仅内容 / 仅会话 / 仅发送者** 4 种范围检索，留空即浏览全部记录；输入法组字期间自动防抖不触发搜索。
  - 支持 **繁简通配** 搜索（兼容繁简混排），并通过零拷贝解码器提取 `attributedBody` 正文，同时保留纯附件消息。
- **一键号段快捷过滤**：
  - 内置 **106**（行业/验证码/营销网关）、**95**（95xxx 银行/保险/客服）、**运营商**（10086/10010/10000/10001/10011）、**+86**、**国际**、**邮箱**、**非号码**（如企业名称或字母编号）7 类可多选快捷筛选按钮。
- **三视图工作流**：
  - **待处理**：常规搜索结果，可批量移入最近删除或加入保留列表。
  - **已保留**：受保护的消息列表（通过 `guid` 稳定追踪，持久化保存），已禁止在「已保留」标签页直接删除，需先取消保留以免误删。
  - **最近删除**：查看已在 `chat_recoverable_message_join` 中的记录，支持一键撤销删除。
- **高效交互与安全保障**：
  - **空格快速预览**：选中条目按空格键弹出无焦点毛玻璃浮动预览面板，支持方向键切换与 `Space`/`Esc` 关闭。
  - **多列点击排序**：「会话」「发送者」「内容」列支持升序 → 降序 → 默认（时间倒序）循环切换；「时间」列在升序与默认间切换，排序前后保持选中项。
  - **完整撤销 / 重做**：保留、取消保留、删除、撤销删除均支持 `⌘Z` / `⇧⌘Z`（最多 50 步），数据库写入在后台串行队列执行不卡界面。
  - **进度导出与载入**：可将保留列表导出为 `.plist` 至「下载」（`SMSCleaner-progress-YYYYMMDD-HHMMSS-SSS.plist`），并随时载入合并；`.app` 版与命令行版通过共享偏好域 `local.smscleaner.shared` 互通。
  - **在线一致性数据库备份**：通过 SQLite Online Backup API（`sqlite3_backup_init`）热备份完整 `chat.db` 至 `~/Downloads/chat.db-backup-<时间戳>`。
  - **自动感知外部变更**：切回应用窗口时自动检测 `chat.db` 与 `-wal` 变更并刷新列表。

## 系统要求与权限

- **操作系统**：macOS 14.0 或更高版本（依赖 `chat_recoverable_message_join` 表）
- **编译环境**：仅需 Xcode Command Line Tools（`xcode-select --install`）
- **完全磁盘访问权限（Full Disk Access）**：
  - 读写 `~/Library/Messages/chat.db` 需要此权限。
  - 首次启动或权限失效时，应用内置**完全磁盘访问权限引导页**，提供「打开系统设置」「在 Finder 中显示」「重新启动应用」一键按钮（应用菜单中也随时可打开权限设置），授权后会自动检测并直接进入主界面。
  - 手动路径：**系统设置 → 隐私与安全性 → 完全磁盘访问权限**，点击 `+` 添加或拖入 `build/SMSCleaner.app`（若直接运行命令行二进制，则需授权所用终端），返回窗口或重启应用即可生效。
  - 提示：`build.sh` 使用临时自签名（`codesign --sign -`），每次重新编译后签名哈希会变化，可能需要重新在完全磁盘访问权限中勾选或重新添加。

## 构建与运行

```bash
./build.sh
open build/SMSCleaner.app
```

也可直接编译为命令行可执行文件运行：

```bash
swiftc -O Sources/*.swift -o smsgui -framework Cocoa
./smsgui
```

## 常用快捷键

| 快捷键 | 功能 |
| :--- | :--- |
| `⌘ F` | 聚焦搜索框 |
| `Space` | 打开 / 关闭选中消息的全文预览 |
| `Esc` | 关闭预览 / 清空搜索框 |
| `⌫` 或 `⌘ ⌫` | 将选中「待处理」消息移入「最近删除」 |
| `⌘ E` | 保留选中 / 取消保留 / 撤销删除（随当前标签页切换） |
| `⌥ ⌘ A` | 全选当前列表结果 |
| `⌘ Z` / `⇧ ⌘ Z` | 撤销 / 重做操作 |

## 推荐清理流程

1. 授权完全磁盘访问权限后打开 `build/SMSCleaner.app`。
2. 建议先点击 **「备份 chat.db 到下载」** 留存原始数据库快照。
3. 使用关键词或号段按钮筛选目标短信，对需要留存的条目按 `⌘E` 标记为「保留」。
4. 选中待清理短信按 `⌫` 移入「最近删除」（建议每批约 90 条以内以避免触发 iCloud 同步限流；单次超过 100 条会弹窗提示）。
5. 清理完成后点击 **「重启“信息”和 imagent」**，让系统重新加载数据库并触发 iCloud 同步。

## 项目结构

```text
SMSCleaner/
├── Sources/
│   ├── L10n.swift              # 双语本地化辅助
│   ├── Models.swift            # 消息模型、号段分类器与共享偏好设置
│   ├── TypedStreamParser.swift # 零拷贝 attributedBody 解码器
│   ├── ChatDatabase.swift      # SQLite 读写引擎、事务与在线备份
│   ├── SystemActions.swift     # 信息 / imagent 进程控制及系统设置 / 重启辅助
│   ├── Views.swift             # 自定义 AppKit 视图组件
│   ├── PermissionGuideView.swift # 完全磁盘访问权限引导页视图
│   ├── PreviewController.swift # 浮动预览面板控制器
│   ├── AppDelegate.swift       # 主窗口控制器与撤销重做栈
│   └── main.swift              # 程序入口
├── Resources/
│   ├── AppIcon.icns            # macOS 应用图标
│   ├── AppIcon.png             # 高清图标预览
│   └── readme_icon.png         # README 标题图标
├── Tools/
│   └── icon.swift              # CoreGraphics 图标回退生成脚本
├── build.sh                    # 编译、打包与签名脚本
├── LICENSE                     # GNU GPL v3.0
├── README.md                   # English README
└── README_ZH.md            # 中文说明文档
```

## 开源协议

本项目采用 [GNU General Public License v3.0](LICENSE) 开源协议。

## 支持与赞助

如果这个项目对你有帮助，欢迎通过 [Buy Me a Coffee](https://buymeacoffee.com/akira304moto) 请作者喝杯咖啡。
