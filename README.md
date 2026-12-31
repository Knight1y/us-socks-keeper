# Clash 出口锁死 · 前置守护（us-socks-keeper）

面向 **Clash Verge Rev / Mihomo** 的 Windows 轻量桌面悬浮球插件：**不改 `Script.js`、不动分流规则**，提供任意出口节点锁定、前置跳板自动故障切换，以及一键添加 / 删除自定义 `SOCKS5` / `HTTP` 落地节点。

## 核心特性

- **侧边磁吸悬浮球**：贴边自动半隐，点击展开抽屉卡片；右上角仅保留 `−` 收起按钮，鼠标离开 **5 秒**无操作自动回收（未展开下拉框/弹窗时）。右键右下角系统托盘图标可「彻底退出」。
- **出口锁死 + 前置自动替补**：每 30 秒健康检查，连续失败 2 次自动测速切换当前地区最快可用前置节点，出口始终锁定在你选定的节点上，保留实时 `TUN` 开关与协议栈。
- **一键添加节点（`＋ 添加`）**：
  - 支持快捷粘贴：`socks5://user:pass@ip:port`、`http://user:pass@ip:port`、`ip:port:user:pass`、`ip:port`（含 IPv6 和特殊字符密码）。
  - 双写 Clash Verge 当前订阅「编辑代理」文件的 `prepend:`（更新订阅不丢失）并热重载 `clash-verge.yaml`；热重载失败自动回滚。
  - 账号密码仅通过内存 `stdin` 管道传递，不进命令行参数，不写日志。
- **一键删除节点（`删除`）**：同步清理 `prepend:` 与运行配置（含各策略组引用）；删空 `prepend:` 自动还原 `prepend: []`；删到当前出口自动切至下一可用节点；拦截非自定义机场节点及分组最后节点防误删。
- **零个人硬编码**：自动查找 `node.exe`、自动探测 Clash Verge 配置目录与 Mihomo 命名管道（失败回退 `external-controller` HTTP 接口）、自动识别主 `Selector` 策略组、通用地区正则（`JP` / `SG` / `US` / `HK` / `TW` / `ALL`）并过滤流量/到期/官网等假节点。

## 环境要求

- Windows 10 / 11
- **Clash Verge Rev**（已启动且正常运行）
- **Node.js**（推荐 LTS 版本，<https://nodejs.org/>）

## 快速使用

1. 先正常启动 Clash Verge Rev（规则模式 / 系统代理或虚拟网卡均可）。
2. 双击 **`US-SOCKS-Keeper.vbs`** 启动桌面悬浮球（无黑框）。
3. 点击屏幕右侧悬浮球展开面板 → 点 **`▶ 启动守护`** 即可开始自动盯防；需要增删节点直接点 **`＋ 添加`** / **`删除`**。

## 目录结构

| 文件 | 说明 | 是否外发分享 |
| --- | --- | --- |
| `US-SOCKS-Keeper.vbs` | 双击启动入口（无黑框拉起 `.ps1`） | ✅ |
| `US-SOCKS-Keeper.ps1` | WinForms 悬浮球、抽屉卡片与节点增删弹窗（UTF-8 BOM） | ✅ |
| `keeper.mjs` | 零依赖 Node 守护与 Clash 热重载引擎 | ✅ |
| `config.example.json` | 空白配置模板（对方双击启动自动适配） | ✅ |
| `README.md` | 本使用说明 | ✅ |
| `.gitignore` | 运行态文件忽略清单 | 可选 |
| `WORKSPACE.md` | 项目档案与变更账本 | 可选 |
| `config.json` / `ui-state.json` / `keeper.pid` / `keeper.log` | 本机运行态数据 | ❌ 勿外发 |

## 打包分享给别人

只需打包上面标注 ✅ 的 **5 个文件**即可：

```powershell
Compress-Archive -Path `
  'US-SOCKS-Keeper.vbs', 'US-SOCKS-Keeper.ps1', 'keeper.mjs', 'config.example.json', 'README.md' `
  -DestinationPath 'us-socks-keeper-share.zip' -Force
```

## 常用命令行（调试 / 验活）

```powershell
node --check keeper.mjs
node keeper.mjs --list-nodes
node keeper.mjs --status
node keeper.mjs --dry-run --once
node keeper.mjs --force-fastest
```
