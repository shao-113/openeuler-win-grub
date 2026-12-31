# openeuler-win-grub

openEuler + Windows 双系统下，GRUB 启用密码保护后 **Windows 启动项选中时要求输入用户名/密码** 的修复工具。

适用场景：openEuler 24.03 LTS（20.03/22.03 及其他使用 GRUB2 + `superusers` 的 RHEL 系发行版理论可用），UEFI 启动，Windows 与 openEuler 共用一个 ESP。

## 问题原因

GRUB 配置了 `set superusers=root` + `password_pbkdf2 root ...` 后，**只有带 `--unrestricted` 的菜单项允许免密启动**。
openEuler 内核项（`10_linux` 生成）都带这个参数，而 os-prober（`30_os-prober`）自动生成的 `Windows Boot Manager` 项没有，所以选中 Windows 会弹认证框。

## 仓库文件

| 文件 | 运行环境 | 作用 |
|---|---|---|
| `oe-grub-fix.sh` | openEuler 内（root） | 持久化修复：停用 os-prober 自动生成，改由 `/etc/grub.d/39_windows_unrestricted` 生成带 `--unrestricted` 的 Windows 项，重新生成 cfg |
| `Fix-OpenEulerGrub.ps1` | Windows（管理员） | 快速应急：临时挂载 ESP，直接改 `\EFI\openEuler\grub.cfg`，重启即生效（下次 grub2-mkconfig 会被覆盖） |

两个脚本都**不含任何本机固定值**，自动探测：ESP 挂载点、openEuler EFI 目录名（大小写不敏感）、ESP 的 FAT UUID、`bootmgfw.efi` 路径、`grub2-mkconfig`/`grub-mkconfig` 命令名、`/etc/grub.d/*os-prober*` 脚本名。

## 快速开始

### 1. openEuler 内（推荐，持久化）

```bash
scp oe-grub-fix.sh root@<openEuler主机>:/root/
ssh root@<openEuler主机>
chmod +x /root/oe-grub-fix.sh

./oe-grub-fix.sh status              # 查看状态：[U]免密 / [R]需密码
./oe-grub-fix.sh unrestrict-win      # 仅 Windows 项免密，保留按 e 编辑的密码保护（推荐）
./oe-grub-fix.sh remove-password     # 彻底移除 GRUB 密码（所有项 + 按 e 编辑都免密）
./oe-grub-fix.sh revert              # 还原最近一次备份
```

- 任意子命令加 `--dry-run` 只看将要做什么，不落盘；
- 脚本幂等，可重复执行；
- 修改前自动备份 `grub.cfg`、`/etc/grub.d`、`/etc/default/grub` 到 `/root/grub-fix-backup/<时间戳>/`；
- 生成失败或结果校验不通过时自动回滚；生成的 Windows 项数量不为 1 会告警。

### 2. Windows 下（应急，立即生效）

管理员 PowerShell：

```powershell
powershell -ExecutionPolicy Bypass -File .\Fix-OpenEulerGrub.ps1 -Mode Status
powershell -ExecutionPolicy Bypass -File .\Fix-OpenEulerGrub.ps1 -Mode UnrestrictWindows
powershell -ExecutionPolicy Bypass -File .\Fix-OpenEulerGrub.ps1 -Mode RemovePassword
# 加 -DryRun 只报告不写盘
```

脚本自动找含有 `\EFI\openEuler\grub.cfg` 的 ESP，临时挂盘符（S–Z 中空闲者），备份为 `grub.cfg.bak-<时间>`，写入后复核，结束自动卸载。

> 注意：Windows 侧改的是 ESP 上的成品 `grub.cfg`，在 openEuler 里执行 `grub2-mkconfig` 或升级内核后会被覆盖。
> 应急可以用，长期请跑一次 `oe-grub-fix.sh unrestrict-win`。

## 两种修复方式对比

| | `unrestrict-win` | `remove-password` |
|---|---|---|
| Windows 项免密 | 是 | 是 |
| openEuler 项免密 | 是（原本就带 `--unrestricted`） | 是 |
| 按 `e` 编辑启动参数 | 仍需 root 密码 | 不再需要（安全风险） |
| 改动位置 | 停用 `*os-prober*` 执行位，新增 `/etc/grub.d/39_windows_unrestricted` | 注释 `/etc/grub.d/*` 顶层 `set superusers=` / `password_pbkdf2` 行，删除 `user.cfg` |
| 重新生成 grub.cfg 后 | 保持 | 保持 |

## 原理

GRUB 判定规则：定义了 `superusers` 后，未标 `--unrestricted` 的 `menuentry` 为受限项，选中前需以 superuser 认证（按 `e` 编辑同样受限）。

`unrestrict-win` 生成的菜单项：

```
#!/bin/sh
exec tail -n +3 $0
menuentry 'Windows Boot Manager' --class windows --class os --unrestricted {
	insmod part_gpt
	insmod fat
	search --no-floppy --fs-uuid --set=root <ESP的FAT UUID>
	chainloader /EFI/Microsoft/Boot/bootmgfw.efi
}
```

## 备份与还原

- Linux 侧：`/root/grub-fix-backup/<YYYYmmdd-HHMMSS>/`（含 `etc/grub.d`、`etc/default/grub`、原 `grub.cfg` 与 `.created` 清单），`./oe-grub-fix.sh revert [目录]` 还原。
- Windows 侧：ESP 内 `\EFI\openEuler\grub.cfg.bak-<时间>`，改名覆盖即可还原。

## 已知限制

- 仅支持 UEFI 启动；Windows 若为 Legacy/BIOS 引导不适用。
- Windows 与 openEuler 需共用同一个 ESP；Windows 使用独立 ESP 时找不到 `bootmgfw.efi` 会明确报错退出。
- 仅识别 EFI 目录名为 `openEuler`（大小写不敏感）的安装。
- `unrestrict-win` 停用的是 `*os-prober*` 自动探测，之后新装的其他系统不会自动出现在 GRUB 菜单（可手动在 `/etc/grub.d/40_custom` 添加）。
- 升级 `grub2` 相关包后，若 `*os-prober*` 执行位被恢复，重跑一次 `oe-grub-fix.sh unrestrict-win` 即可（幂等）。
- 生成的条目用 ESP 的 FAT UUID 定位，ESP 重新格式化/UUID 变更后需重跑一次。
- `Fix-OpenEulerGrub.ps1` 输出为 ASCII 英文提示，避免 PowerShell 5.1 对无 BOM UTF-8 的中文乱码问题，Windows PowerShell 5.1 与 PowerShell 7 均可直接运行。

## 已验证环境

- openEuler 24.03 LTS-SP4 + Windows 11，单 NVMe GPT 盘，共用 ESP。
- `oe-grub-fix.sh`：`status` / `unrestrict-win` / `remove-password` / `revert` 在实机验证通过。
- `Fix-OpenEulerGrub.ps1`：`Status`、`UnrestrictWindows -DryRun`、`RemovePassword -DryRun` 实机验证通过。

## 免责声明

修改引导配置有风险，操作前请确认已备份、物理/带外可恢复，并先在测试机验证。
