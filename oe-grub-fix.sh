#!/usr/bin/env bash
# =============================================================================
# oe-grub-fix.sh - openEuler + Windows 双系统 GRUB 启动项免密修复工具
#
# 适用: openEuler 20.03 / 22.03 / 24.03 (UEFI + GRUB2, Windows 与 openEuler 共用 ESP)
#       其他使用 grub2-mkconfig + /etc/grub.d + superusers 的 RHEL 系发行版理论可用
#
# 自动探测: ESP 挂载点、openEuler 的 EFI 目录名(大小写不敏感)、ESP 的 FAT UUID、
#           Windows 引导文件 bootmgfw.efi 路径、grub2-mkconfig / grub-mkconfig 命令名、
#           /etc/grub.d/*os-prober* 脚本名。脚本内不写死任何本机固定值, 换机器直接运行。
#
# 子命令:
#   status            查看当前状态（GRUB 密码、各启动项是否免密）
#   unrestrict-win    保留 GRUB 编辑密码, 只让 Windows 启动项免密（持久化, 推荐）
#   remove-password   彻底移除 GRUB 启动密码（所有项免密, 含按 e 编辑）
#   revert [备份目录]  还原备份（默认最近一次）
#
# 选项:
#   --dry-run         只打印将要做的修改, 不落盘
#
# 原理(unrestrict-win):
#   os-prober 自动生成的 Windows 菜单项不带 --unrestricted, 在 superusers 生效时
#   选中会要求输入用户名/密码。本脚本停用 os-prober 自动生成, 改为自建
#   /etc/grub.d/39_windows_unrestricted（带 --unrestricted, 用 ESP 的 FAT UUID
#   定位 bootmgfw.efi）, 再重新生成 grub.cfg。之后升级内核 / 再次 mkconfig 都
#   不会丢失, 可重复执行(幂等)。
# =============================================================================

set -euo pipefail

PROG=$(basename "$0")
DRY_RUN=0
BACKUP_BASE=/root/grub-fix-backup
CUSTOM_HOOK=/etc/grub.d/39_windows_unrestricted

# 运行时探测得到的全局变量
ESP=""              # ESP 挂载点, 如 /boot/efi
OE_EFI_DIR=""       # openEuler 的 EFI 目录, 如 /boot/efi/EFI/openEuler
ESP_DEV=""          # ESP 块设备, 如 /dev/nvme0n1p1
ESP_UUID=""         # ESP 的 FAT UUID, 如 A003-8DAB
GRUB_CFG=""         # 实际生效的 grub.cfg
WIN_LOADER=""       # Windows 引导文件相对 ESP 的路径
MKCONFIG=""         # grub2-mkconfig 或 grub-mkconfig
BACKUP_DIR=""

info() { printf '[i] %s\n' "$*"; }
ok()   { printf '[+] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }
die()  { printf '[x] %s\n' "$*" >&2; exit 1; }

require_root() { [[ $EUID -eq 0 ]] || die "请用 root 运行 (sudo $0 ...)"; }

# 返回当前仍可执行的 *os-prober* 模板脚本路径, 没有则返回 1
find_osprober_exec() {
  local f
  for f in /etc/grub.d/*os-prober*; do
    if [[ -f "$f" && -x "$f" ]]; then printf '%s\n' "$f"; return 0; fi
  done
  return 1
}

init_env() {
  local c d src w

  if command -v grub2-mkconfig >/dev/null 2>&1; then
    MKCONFIG=grub2-mkconfig
  elif command -v grub-mkconfig >/dev/null 2>&1; then
    MKCONFIG=grub-mkconfig
  else
    die "找不到 grub2-mkconfig / grub-mkconfig, 无法重新生成 GRUB 配置"
  fi

  ESP=""; OE_EFI_DIR=""; ESP_DEV=""
  for c in /boot/efi /boot/EFI /efi /boot; do
    [[ -d "$c/EFI" ]] || continue
    d=$(find "$c/EFI" -maxdepth 1 -mindepth 1 -type d -iname 'openeuler' 2>/dev/null | head -n1 || true)
    [[ -n "$d" ]] || continue
    src=$(findmnt -no SOURCE --target "$c" 2>/dev/null || true)
    [[ -n "$src" ]] || continue
    ESP=$c; OE_EFI_DIR=$d; ESP_DEV=$src
    break
  done
  [[ -n "$ESP" ]] || die "未找到 openEuler 的 EFI 分区 (ESP 未挂载, 或 EFI 目录下没有 openEuler 目录)"

  GRUB_CFG="$OE_EFI_DIR/grub.cfg"
  [[ -f "$GRUB_CFG" ]] || die "找不到 $GRUB_CFG"

  ESP_UUID=$(blkid -s UUID -o value "$ESP_DEV" 2>/dev/null || true)
  [[ -n "$ESP_UUID" ]] || die "无法读取 $ESP_DEV 的 FAT UUID"

  WIN_LOADER=""
  w=$(find "$ESP" -type f -iname 'bootmgfw.efi' 2>/dev/null | head -n1 || true)
  if [[ -n "$w" ]]; then WIN_LOADER=${w#"$ESP"/}; fi
}

backup_dir() {
  BACKUP_DIR="$BACKUP_BASE/$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$BACKUP_DIR/etc" "$BACKUP_DIR$(dirname "$GRUB_CFG")"
  cp -a /etc/grub.d "$BACKUP_DIR/etc/grub.d"
  if [[ -f /etc/default/grub ]]; then
    cp -a /etc/default/grub "$BACKUP_DIR/etc/default/grub"
  fi
  cp -a "$GRUB_CFG" "$BACKUP_DIR$GRUB_CFG"
  : > "$BACKUP_DIR/.created"
  if [[ ! -e "$CUSTOM_HOOK" ]]; then printf '%s\n' "$CUSTOM_HOOK" >> "$BACKUP_DIR/.created"; fi
  ok "已备份到 $BACKUP_DIR"
}

rollback() {
  local dir=$1 rel
  [[ -d "$dir" ]] || die "备份目录不存在: $dir"
  if [[ -d "$dir/etc/grub.d" ]]; then
    cp -a "$dir/etc/grub.d/." /etc/grub.d/
  fi
  if [[ -f "$dir/etc/default/grub" ]]; then
    cp -a "$dir/etc/default/grub" /etc/default/grub
  fi
  if [[ -f "$dir$GRUB_CFG" ]]; then
    cp -a "$dir$GRUB_CFG" "$GRUB_CFG"
  fi
  while IFS= read -r rel; do
    [[ -n "$rel" ]] || continue
    rm -f "$rel"
  done < "$dir/.created"
  ok "已从 $dir 还原"
}

regen_grub() {
  local log=/tmp/oe-grub-fix-mkconfig.log
  if ! "$MKCONFIG" -o "$GRUB_CFG" >"$log" 2>&1; then
    warn "$MKCONFIG 失败, 输出如下:"
    sed 's/^/    /' "$log" >&2
    return 1
  fi
  ok "已重新生成 $GRUB_CFG"
}

user_cfg_files() {
  local f
  for f in /boot/grub2/user.cfg /boot/grub/user.cfg "$OE_EFI_DIR/user.cfg"; do
    if [[ -e "$f" ]]; then printf '%s\n' "$f"; fi
  done
  return 0
}

cmd_status() {
  local osprob
  osprob=$(find_osprober_exec || true)

  echo "GRUB 工具  : $MKCONFIG"
  echo "ESP 挂载点 : $ESP"
  echo "ESP 设备   : $ESP_DEV  (FAT UUID: $ESP_UUID)"
  echo "oe EFI 目录: $OE_EFI_DIR"
  echo "grub.cfg   : $GRUB_CFG"
  if grep -qE '^set[[:space:]]+superusers=' "$GRUB_CFG"; then
    echo "GRUB 密码  : 已启用 (顶层 superusers=$(grep -E '^set[[:space:]]+superusers=' "$GRUB_CFG" | head -n1 | sed -E 's/^set[[:space:]]*superusers=//'))"
  else
    echo "GRUB 密码  : 未启用 (顶层无 superusers 行)"
  fi
  echo "Windows 引导文件 : ${WIN_LOADER:-未找到}"
  if [[ -n "$osprob" ]]; then
    echo "os-prober 模板  : 启用 ($osprob, 自动生成的 Windows 项不带 --unrestricted)"
  else
    echo "os-prober 模板  : 已停用"
  fi
  if [[ -f "$CUSTOM_HOOK" ]]; then
    echo "39_windows       : 已部署"
  else
    echo "39_windows       : 未部署"
  fi
  echo "user.cfg         : $(user_cfg_files | tr '\n' ' ')"
  echo
  echo "菜单项一览 ([U]=免密, [R]=需要密码):"
  awk '/^[[:space:]]*menuentry / { u=($0 ~ /--unrestricted/) ? "U" : "R"; sub(/[[:space:]]*\{.*/,"",$0); printf "  [%s] %s\n", u, $0 }' "$GRUB_CFG"
}

cmd_unrestrict_win() {
  [[ -n "$WIN_LOADER" ]] || die "ESP 里找不到 bootmgfw.efi (这台机器没有 Windows UEFI 引导, 或 Windows 使用了独立 ESP)"

  local osprob need=0
  osprob=$(find_osprober_exec || true)
  if [[ -n "$osprob" ]]; then need=1; fi
  if [[ ! -f "$CUSTOM_HOOK" ]]; then need=1; fi
  if (( need == 0 )); then
    ok "已是目标状态: os-prober 自动生成已停用且自定义 Windows 项已部署, 无需修改"
    return 0
  fi

  if (( DRY_RUN )); then
    echo "[dry-run] 将执行:"
    if [[ -n "$osprob" ]]; then
      echo "  - chmod -x $osprob"
    fi
    if [[ ! -f "$CUSTOM_HOOK" ]]; then
      echo "  - 写入 $CUSTOM_HOOK (menuentry 'Windows Boot Manager' --unrestricted, UUID=$ESP_UUID, loader=/$WIN_LOADER)"
    fi
    echo "  - $MKCONFIG -o $GRUB_CFG"
    return 0
  fi

  backup_dir

  local f
  for f in /etc/grub.d/*os-prober*; do
    if [[ -f "$f" && -x "$f" ]]; then
      chmod -x "$f"
      info "已停用 $f (取消执行权限)"
    fi
  done

  if [[ ! -f "$CUSTOM_HOOK" ]]; then
    cat > "$CUSTOM_HOOK" <<EOF
#!/bin/sh
exec tail -n +3 \$0
# >>> oe-grub-fix: windows-unrestricted >>> (由 oe-grub-fix.sh 管理, 可重复生成)
menuentry 'Windows Boot Manager' --class windows --class os --unrestricted {
	insmod part_gpt
	insmod fat
	search --no-floppy --fs-uuid --set=root $ESP_UUID
	chainloader /$WIN_LOADER
}
# <<< oe-grub-fix: windows-unrestricted <<<
EOF
    chmod 755 "$CUSTOM_HOOK"
    info "已写入 $CUSTOM_HOOK"
  fi

  if ! regen_grub; then
    warn "生成失败, 回滚本次修改..."
    rollback "$BACKUP_DIR"
    exit 1
  fi

  if ! grep -qE '^[[:space:]]*menuentry .*--class windows.*--unrestricted' "$GRUB_CFG"; then
    warn "校验失败: 生成的 grub.cfg 中未找到带 --unrestricted 的 Windows 菜单项, 回滚..."
    rollback "$BACKUP_DIR"
    exit 1
  fi
  local cnt
  cnt=$(grep -cE '^[[:space:]]*menuentry .*--class windows' "$GRUB_CFG" || true)
  if [[ "$cnt" != "1" ]]; then
    warn "检测到 $cnt 个 Windows 菜单项, 请人工确认是否重复"
  fi

  ok "完成: Windows 菜单项已免密, 其余菜单项与按 e 编辑仍受 GRUB 密码保护"
  echo "    重新生成 grub.cfg 不会丢失; 还原: $PROG revert $BACKUP_DIR"
}

cmd_remove_password() {
  if (( DRY_RUN )); then
    echo "[dry-run] 将执行:"
    echo "  - 注释 /etc/grub.d/ 下明文 superusers/password_pbkdf2 行 (跳过 01_users 的条件块)"
    echo "  - 删除 user.cfg (若存在)"
    echo "  - $MKCONFIG -o $GRUB_CFG"
    return 0
  fi

  backup_dir

  local f base hit=0
  for f in /etc/grub.d/*; do
    [[ -f "$f" ]] || continue
    base=$(basename "$f")
    if [[ "$base" == "01_users" ]]; then continue; fi
    if grep -qE '^[[:space:]]*(set[[:space:]]+superusers=|password_pbkdf2[[:space:]]+)' "$f"; then
      sed -i -E 's/^([[:space:]]*)(set[[:space:]]+superusers=|password_pbkdf2[[:space:]]+)/# [oe-grub-fix] \1\2/' "$f"
      info "已注释 $f 中的密码相关行"
      hit=1
    fi
  done
  if (( hit == 0 )); then
    info "模板中未发现明文 superusers/password_pbkdf2 (可能已处理过)"
  fi

  local uc
  while IFS= read -r uc; do
    [[ -n "$uc" ]] || continue
    rm -f "$uc"
    info "已删除 $uc"
  done < <(user_cfg_files)

  if ! regen_grub; then
    warn "生成失败, 回滚本次修改..."
    rollback "$BACKUP_DIR"
    exit 1
  fi

  if grep -qE '^(set[[:space:]]+superusers=|password_pbkdf2[[:space:]]+)' "$GRUB_CFG"; then
    warn "校验失败: grub.cfg 顶层仍有 superusers/password 行, 回滚..."
    rollback "$BACKUP_DIR"
    exit 1
  fi

  ok "完成: GRUB 启动密码已移除, 所有菜单项可直接启动, 按 e 也可编辑"
  echo "    重新生成 grub.cfg 仍保持无密码; 还原: $PROG revert $BACKUP_DIR"
  warn "安全提示: 任何能接触键盘的人都可以改启动参数取得 root shell, 请确认物理环境可控"
}

cmd_revert() {
  local dir=${1:-}
  if [[ -z "$dir" ]]; then
    dir=$(ls -1d "$BACKUP_BASE"/*/ 2>/dev/null | sort | tail -n1 || true)
    dir=${dir%/}
  fi
  [[ -n "$dir" && -d "$dir" ]] || die "找不到可还原的备份目录 (在 $BACKUP_BASE 下)"
  local n
  n=$(find "$dir" -type f ! -name '.created' | wc -l)
  info "从 $dir 还原 ($n 个文件)"
  if (( DRY_RUN )); then
    echo "[dry-run] 未实际写入"
    return 0
  fi
  rollback "$dir"
}

usage() {
  cat <<EOF
用法: sudo $PROG <子命令> [--dry-run]
  status             查看当前状态 (GRUB 密码、各菜单项是否免密)
  unrestrict-win     保留 GRUB 编辑密码, 仅 Windows 项免密 (推荐, 持久化)
  remove-password    彻底移除 GRUB 启动密码 (所有项免密)
  revert [备份目录]  还原备份 (默认最近一次)
  -h, --help         显示本帮助
EOF
}

main() {
  local cmd="" arg2="" a
  for a in "$@"; do
    case "$a" in
      --dry-run) DRY_RUN=1 ;;
      -h|--help) usage; exit 0 ;;
      *) if [[ -z "$cmd" ]]; then cmd=$a; elif [[ -z "$arg2" ]]; then arg2=$a; fi ;;
    esac
  done
  cmd=${cmd:-status}

  case "$cmd" in
    status|-s)
      require_root; init_env; cmd_status ;;
    unrestrict-win|win)
      require_root; init_env; cmd_unrestrict_win ;;
    remove-password|nopw)
      require_root; init_env; cmd_remove_password ;;
    revert|restore)
      require_root; init_env; cmd_revert "$arg2" ;;
    *)
      usage; exit 2 ;;
  esac
}

main "$@"
