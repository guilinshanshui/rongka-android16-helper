# Android 16 融卡助手（稳定增强版）

用于通过 ADB 调用 Android 的 StorageManager，将 SD 卡分区为内部存储或混合存储，并提供**无损深度体检、开机挂载加固与急救、SD 卡常驻应用无损迁回机身、以及免 Root 手机桌面「安全关机 / 安全重启 / SD 卡 TRIM 保养」方案**。

## 为什么需要本次增强修复？

在 Android 16 真机实测中，融卡设备关机再开机时出现“**不识别存储卡、应用无法打开、随后自动重启且看似卡开机动画**”的核心原因有两个：

1. **原版脚本把 `force-adoptable` 还原成了 `default`**：导致重启后 `persist.sys.adoptable` 为空、`sm has-adoptable` 退回 `false`，磁盘失去 `ADOPTABLE` 标志；原版只读诊断还会临时切换开关，在已融卡设备上触发 `vold` 热重载导致 `DM_DEV_REMOVE: Device or resource busy` 变成 `unmountable`。
2. **`f2fs` 脏盘触发 4~5 分钟 `fsck.f2fs` 与 Android 67 秒看门狗冲突**：系统普通关机给 `vold` 卸载外置 SD 卡的超时极短，微信/抖音/分身等缓存未完全落盘就被断电，留下 `f2fs` 脏标记；下次开机 `vold` 强制运行 `fsck.f2fs` 扫描慢速 SD 卡长达 4~5 分钟，期间超过 67 秒会触发 `Watchdog` 软重启退回开机动画（此时底层 `fsck.f2fs` 其实仍在跑，若手动强关就会无限死循环！）。

**本仓库核心增强能力：**
- **永久保留 `persist.sys.adoptable=force_on`**：融卡成功后不再还原为 `default`。
- **100% 纯只读深度体检（`/check` / 菜单 6）**：不触发 `vold` 重载；自动检测 `fsck.f2fs` 实时修复状态、融卡开关、卷挂载、多用户/分身数量、容量、SD 卡高风险常驻应用及安全电源脚本部署状态。
- **一键无损加固与急救（`/repair` / 菜单 7）**：不删数据，支持 `sm mount` 在线挂载、补齐 `force_on`、**可选放宽 Android 16 系统看门狗超时至 7 分钟（`system_server_watchdog_timeout_ms = 420000`，免 Root 永久生效，作为意外断电触发 `fsck.f2fs` 时杜绝反复软重启的兜底保险，且支持一键恢复默认 60 秒）**，并在检测到 `fsck.f2fs` 运行时阻止误打断。
- **SD 卡应用无损迁回机身（菜单 8）**：自动标注开机自启/后台常驻/代理/网盘/智能家居/文件管理等高 I/O 应用，调用官方 `pm move-package ... internal` 一键无损迁回。
- **新增免 Root 手机桌面「安全关机 / 安全重启 / SD 卡保养」方案（`safepower/` + 菜单 9/10）**：
  - 关机/重启前 **0.1 秒动态扫描并停止所有运行中的第三方应用（含全部分身）** → **停止所有子用户/分身（`am stop-user -f`）** → `sync` 落盘 → **主动干净卸载 SD 卡私有卷（`sm unmount`，带自动重试）+ Linux 内核级三重真卸载校验（`sm` 状态 + `mount` 挂载表 + `[f2fs_ckpt-254:N]` 内核线程彻底退出，杜绝 `MNT_DETACH` 懒卸载）** → **冷关机额外 6 秒刷盘保护（`sync; sleep 4; sync; sleep 2`）** → 再执行系统关机/重启，真机实测热重启与冷关机均 **1 次直达桌面、0 ANR、0 Watchdog 软重启**；
  - 使用 `setsid` 脱离会话运行，彻底绕过 Shizuku Shortcuts 的 5 秒 `timeout` 限制；
  - 内置 **10 秒双击二次确认**防误触，且全程通过 Android 系统通知卡片实时刷新 `[1/4] → [4/4]` 执行进度；
  - 内置 **`sd_trim.sh`（`sm fstrim` + `sync`）**，方便每周一键做 SD 卡闪存垃圾回收保养。
- **防误格式化双保险**：检测到已有 `private:*` 融卡卷时强制二次确认（`REFORMAT`）；安装 APK 时默认加 `--user 0` 避免向应用分身重复安装。

## 支持情况

- Windows PowerShell 5.1 或更高版本
- Android 6.0 及以上（针对 Android 16 重点优化）
- 已在 Motorola XT2437-4（moto g75）、Android 16、安全补丁 2026-04-01 上完成全流程真机实测

## 使用方法

双击 `自动融卡_Android16修复版.cmd` 进入交互菜单。

命令行快捷入口：

```powershell
# 100% 只读深度体检（不修改存储、不重载 vold）
.\自动融卡_Android16修复版.cmd /check

# 一键无损加固与急救（补齐 force_on、尝试在线挂载，不删数据）
.\自动融卡_Android16修复版.cmd /repair
```

### 菜单功能一览

**融卡分区（会清空 SD 卡数据）：**
1. 内部存储 25%，SD 卡 75%
2. 内部存储 50%，SD 卡 50%
3. 内部存储 75%，SD 卡 25%
4. 整张 SD 卡全部作为内部存储（整卡私用）
5. 自定义混合模式比例（便携分区 10-90%）

**无损维护与急救（不清空数据）：**
6. 只读深度体检（开关、挂载、`fsck` 状态、容量、SD 卡应用风险）
7. 一键无损加固 / 急救（永久开启 `force_on`、尝试在线挂载）
8. 将 SD 卡上的应用无损迁回手机内部存储
9. 一键部署手机端「安全关机 / 安全重启 / SD 卡保养」脚本（含 Shizuku Shortcuts 一键导入文件）
10. 电脑端一键安全关机 / 安全重启 / SD 卡 TRIM 保养
11. 打开手机应用管理
12. 将 APK 安装至 SD 卡（仅主用户 `--user 0`）

## 手机桌面「安全关机 / 安全重启 / SD 卡保养」部署指南（免 Root 全自动闭环）

1. **安装到主用户机身内部存储**（避免装到 SD 卡或在应用分身里重复安装多个图标）：
   - 推荐安装开源社区增强版 **[thedjchi/Shizuku](https://github.com/thedjchi/Shizuku/releases)**（支持免 Root 重启连 Wi-Fi 自动唤醒，实测兼容 Android 16）以及 **[Shizuku Shortcuts](https://github.com/yshalsager/ShizukuShortcuts/releases)**；
   - 建议通过 ADB 仅安装到主用户内部存储：
     ```powershell
     .\adb\adb.exe install --user 0 -f shizuku-xxx.apk
     .\adb\adb.exe install --user 0 -f ShizukuShortcuts-xxx.apk
     ```
2. **一键部署脚本与自动授权**：
   - 连接电脑运行本工具菜单 **`9`**，自动完成：
     - 将 `safepower/*.sh` 推送至手机内部存储 `/data/local/tmp/safepower/` 并校验语法；
     - 将 `shizuku-safepower-backup.json` 推送至 `/sdcard/Download/`；
     - 自动为 Shizuku 授予 `POST_NOTIFICATIONS`、`WRITE_SECURE_SETTINGS` 权限、加入电池优化白名单并启动服务（同时检测系统安全管家是否拦截了开机广播）。
3. **开启免 Root 开机自动唤醒（仅需配置一次）**：
   - 在手机自带 **「安全中心 / 手机管家 → 自启动管理」** 中允许 **Shizuku** 自启动（解除厂商 `deviceguard` 对 `BootCompleteReceiver` 的拦截）；
   - 打开 **Shizuku → 设置**，开启 **「开机时启动（无线调试）/ Start on boot」**，并完成一次「通过无线调试启动 → 配对」（需点开开发者选项里的“使用配对码配对设备”弹窗后下拉通知栏输入 6 位码）。
   - 配置完成后，以后每次重启只要连上 Wi-Fi，Shizuku 会在后台自动唤醒运行，完全无需手点！
4. **一键导入并固定 3 个桌面图标**：
   - 打开 **Shizuku Shortcuts** → 授权 Shizuku → 点击 **「恢复」** → 选择 `Download/shizuku-safepower-backup.json`，即可一键导入 **`安全关机`**、**`安全重启`**、**`SD卡保养`**，分别点击 **固定到主屏幕**。
   - 建议在通知栏长按一次 `Shell` 进度通知，开启横幅弹窗（Pop on screen），执行时 10 秒二次确认与 `[1/4] → [4/4]` 进度卡片都会直接浮在屏幕顶部。

## 日常稳定使用与故障急救建议

1. **防脏盘日常规范**：
   - 平时关机/重启请使用桌面 **「安全关机 / 安全重启」** 图标；**绝对不要把电量用到 0% 自动断电**。
   - 开机亮屏进入锁屏界面后**静等 15~20 秒再解锁**，让 `vold` 安稳完成加密卷与多用户挂载。
   - 每 1~2 周清理一次微信/抖音/B 站/小红书等应用缓存（减少零碎小文件数量），并点一次 **「SD 卡保养」**（`sm fstrim`）。
   - 如果机身空间允许，最稳的形态是**保留融卡装低频大 App，但把主存储（`/sdcard`）通过“设置 → 存储 → 内部共享存储空间 → 迁移数据”留在机身**。
2. **万一遇到“开机加载不出应用 → 自动重启卡开机动画”**：
   - **千万不要长按电源键强关，也不要拔卡，更不要点“格式化 / 忘记”！**
   - 插上充电器静置 **5~6 分钟**（或连电脑跑 `/check` 查看 `fsck.f2fs` 实时进程），等底层 `fsck.f2fs` 修完脏标记后，手机会自动挂载并恢复正常！
   - 若 `/check` 提示连物理磁盘都扫不到，再彻底关机取出卡托用橡皮擦轻擦金手指插紧。

## 目录结构

```text
自动融卡_Android16修复版.cmd          Windows 启动器（支持 /check 与 /repair）
Android16Merge.ps1                    主程序（PowerShell 5.1+）
safepower/                            手机端防脏盘安全电源与 TRIM 保养脚本
  ├── common.sh                       动态停第三方应用 + 双次 sync + 10秒二次确认 + 实时通知
  ├── safe_shutdown.sh                安全关机入口
  ├── safe_reboot.sh                  安全重启入口
  ├── sd_trim.sh                      SD 卡 TRIM 闪存保养入口
  └── shizuku-safepower-backup.json   Shizuku Shortcuts 一键导入配置
adb/                                  Windows ADB 工具
```
