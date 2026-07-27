# 🔧 USB 无线网卡断网自动恢复工具

> 零依赖 · 事件驱动 · 分级恢复 · 指数退避

USB 无线网卡因过热等原因自动断开后，自动检测并恢复网络连接。适用于远程访问的电脑，确保断网后能自动恢复，无需人工干预。

支持 **Windows** 和 **Linux** 双平台，各平台一个脚本文件，零外部依赖。

---

## ✨ 特性

- **零依赖** — Windows 版纯 PowerShell，Linux 版纯 Bash，无需安装任何第三方库
- **事件驱动** — 空闲时零 CPU 占用，由系统事件触发检测（Windows: WMI / Linux: nmcli monitor）
- **系统级连通性判断** — 直接使用操作系统的网络状态判断，不靠 ping
- **3 步严格升级恢复** — WiFi 重连 → 网卡 reset → USB 设备 reset，逐步升级
- **主动轮询等待** — 每步操作后每 2 秒检查恢复状态，成功即停，不浪费等待时间
- **指数退避** — 连续恢复失败时自动拉长间隔（10s → 30s → 60s → 120s），可被新事件中断
- **终端可见日志** — 所有操作实时打印到终端，同时写入日志文件并自动轮转

---

## 📁 项目结构

```
net_auto_recovery/
├── net_recovery.ps1          # Windows 版（PowerShell）
├── net_recovery.sh           # Linux 版（Bash）
└── logs/                     # 运行时日志（自动创建）
```

---

## 🚀 快速开始

### Windows

```powershell
# 以管理员身份打开 PowerShell，运行：
.\net_recovery.ps1
```

> ⚠️ **管理员权限**：Step 3（USB 设备重置）需要管理员权限。非管理员运行时 Step 1 + Step 2 仍可正常工作。

**首次运行可能需要允许脚本执行：**

```powershell
Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned
```

### Linux

```bash
# 需要 root 权限运行：
sudo bash net_recovery.sh
```

> **依赖**：`nmcli`（NetworkManager 自带）、`ip`（系统自带）、Bash 4+。无额外安装。

---

## ⚙️ 恢复流程

```
网络断开（系统事件触发）
  │
  ▼
Step 1：WiFi 重连
  │  遍历历史 WiFi 配置（排除当前 SSID），逐个尝试重连
  │  ✅ 成功 → 结束
  │  ❌ 全部失败 ↓
  │
  ▼
Step 2：网卡 reset
  │  禁用 → 等待 3s → 重新启用网卡
  │  NetworkManager 自动重连，或手动重连最近 WiFi
  │  ✅ 成功 → 结束
  │  ❌ 失败 ↓
  │
  ▼
Step 3：USB 设备 reset
  │  重置 USB 设备（写 authorized 0/1 或 pnputil /restart-device）
  │  等待设备重新枚举 + 自动重连
  │  ✅ 成功 → 结束
  │  ❌ 失败 ↓
  │
  ▼
指数退避等待（10s → 30s → 60s → 120s）
  │  等待期间收到新网络事件 → 立即中断，重新从 Step 1 开始
  │  等待结束 → 从 Step 1 重新开始
  └──→ 循环
```

**核心原则：** 每步只做自己的事 + 验证恢复，失败严格升级，不回退。

---

## 🔍 检测机制

| 机制 | Windows | Linux |
|------|---------|-------|
| **断网检测** | WMI 事件订阅（`Win32_NetworkAdapter` 状态变更） | `nmcli monitor` 事件流 |
| **连通性判断** | `Get-NetConnectionProfile`（IPv4Connectivity 字段） | `nmcli -t general status`（full/site/portal/none） |
| **空闲时 CPU** | 0%（`Wait-Event` 阻塞等待） | 0%（`read` 阻塞等待 FIFO） |

**为什么不 ping？** 操作系统自己知道有没有网（右下角网络图标就是系统判断的结果），直接使用系统的判断比自己 ping 更准确、更高效。

---

## ⚙️ 配置

脚本顶部的配置变量可根据需要修改：

### Windows（`net_recovery.ps1`）

```powershell
$script:WaitWifiConnectTimeout = 30    # Step1 等待 WiFi 连接超时（秒）
$script:WaitAdapterResetTimeout = 45   # Step2 等待网卡 reset 超时（秒）
$script:WaitUsbResetTimeout = 60       # Step3 等待 USB reset 超时（秒）
$script:CheckIntervalSeconds = 2       # 恢复后轮询检查间隔（秒）
$script:MaxLogSize = 1MB               # 单个日志文件最大大小
$script:MaxLogBackups = 3              # 日志轮转备份数
$script:BackoffSchedule = @(10,30,60,120)  # 退避时间表（秒）
```

### Linux（`net_recovery.sh`）

```bash
WAIT_WIFI_CONNECT_TIMEOUT=30           # Step1 等待 WiFi 连接超时（秒）
WAIT_ADAPTER_RESET_TIMEOUT=45          # Step2 等待网卡 reset 超时（秒）
WAIT_USB_RESET_TIMEOUT=60             # Step3 等待 USB reset 超时（秒）
CHECK_INTERVAL=2                       # 恢复后轮询检查间隔（秒）
MAX_LOG_SIZE=$((1024 * 1024))          # 单个日志文件最大大小（1MB）
MAX_LOG_BACKUPS=3                      # 日志轮转备份数
BACKOFF_SCHEDULE=(10 30 60 120)        # 退避时间表（秒）
```

---

## 📋 日志

日志同时输出到终端和日志文件：

| 平台 | 日志路径 |
|------|---------|
| Windows | `logs\net_recovery.log`（脚本所在目录下） |
| Linux | `/var/log/net_recovery/net_recovery.log` |

日志文件超过 1MB 自动轮转，最多保留 3 个备份。

**日志示例：**

```
[2026-07-24 14:30:15] [INFO] ========== 网络自动恢复脚本启动 ==========
[2026-07-24 14:30:15] [INFO] 监控无线网卡：Wi-Fi
[2026-07-24 14:30:22] [INFO] 收到网络事件：connectivity changed
[2026-07-24 14:30:22] [WARN] 检测到网络断开，触发恢复
[2026-07-24 14:30:22] [WARN] ###### 开始恢复流程 ######
[2026-07-24 14:30:22] [INFO] --- Step 1：WiFi 重连 ---
[2026-07-24 14:30:22] [INFO] 历史 WiFi 列表：MyHome, Office5G
[2026-07-24 14:30:22] [INFO] 尝试连接 WiFi：MyHome
[2026-07-24 14:30:26] [INFO] 连接 MyHome 后网络已恢复（等待 4s）
[2026-07-24 14:30:26] [INFO] Step 1 恢复成功
[2026-07-24 14:30:26] [INFO] ###### 恢复成功 ######
```

---

## 🖥️ 平台差异

| 能力 | Windows | Linux |
|------|---------|-------|
| WiFi 重连 | `netsh wlan connect` | `nmcli connection up` |
| 网卡 reset | `netsh interface set interface disable/enable` | `ip link set down/up` |
| USB reset | `pnputil /restart-device` | `/sys/bus/usb/.../authorized` + `usbreset` 兜底 |
| 网卡识别 | `Get-NetAdapter`（MediaType 过滤） | `/sys/class/net/*/wireless` 目录判断 |
| 历史配置 | XML 文件解析 | `nmcli connection show` |
| 事件容错 | WMI 服务异常时 catch 块重新注册 | monitor 进程存活检查 + 自动重启 + 轮询回退 |

---

## 🛑 停止运行

按 `Ctrl+C` 即可正常退出，脚本会自动清理：

- Windows：取消 WMI 事件订阅，移除待处理事件
- Linux：停止 nmcli monitor 后台进程，删除 FIFO 管道

---

## ❓ 常见问题

**Q：非管理员能运行吗？**

可以。Step 1（WiFi 重连）和 Step 2（网卡 reset）在非管理员下可正常工作，仅 Step 3（USB 设备重置）需要管理员权限。

**Q：会占用很多资源吗？**

不会。空闲时脚本完全阻塞等待系统事件，CPU 占用为 0。只在断网恢复时才会短暂消耗 CPU。内存无累积，用完即丢。

**Q：支持多个 WiFi 网络吗？**

支持。脚本自动获取系统保存的所有 WiFi 配置，按最近使用排序逐个尝试，排除当前已连接的 SSID。

**Q：Linux 上需要安装什么？**

只需 NetworkManager（大多数发行版默认安装）和 Bash 4+。`nmcli` 和 `ip` 都是系统自带命令。

**Q：如果恢复一直失败怎么办？**

连续失败时指数退避（10s → 30s → 60s → 120s 封顶），不会疯狂重试。每次退避等待期间如果收到新的网络事件会立即中断并重新尝试。

---

## 📄 License

MIT
