#!/bin/bash
#
# 基于 P3TERX/Actions-OpenWrt 模板改造
# File name: diy-part2.sh
# Description: RTL9617C OpenWrt DIY script part 2（在 .config 加载之后运行，cwd = openwrt 根目录）
#
#   1) 时区 Asia/Shanghai (CST-8)
#   2) 校验 files/www/iptv.m3u8 是否被带入（只校验，不生成）
#
# 本仓库原则：**除下面这两项，其余全部保持 ponwrt 上游默认**。
#   - 不改默认 LAN 地址（上游 192.168.1.1）
#   - 不改主机名（上游 OpenWrt）
#   - 不改主题（ponwrt 用 ImmortalWrt 的 luci feeds，默认已是 argon）
#   - 不加固件版本后缀（保持上游 DISTRIB_DESCRIPTION 原样）
#
# 想改其中任何一项时，在对应位置显式加回改写逻辑即可。

set -euo pipefail

echo "=========================================="
echo "默认值定制：时区 (diy-part2.sh)"
echo "=========================================="

# ---------------------------------------------------------
# 1. 修改 config_generate 的默认值（首次开机生成的 /etc/config/system）
#   只动时区，LAN / 主机名等保持上游。
# ---------------------------------------------------------
CFG="package/base-files/files/bin/config_generate"

if [ -f "$CFG" ]; then
  sed -i "s/option timezone.*/option timezone 'CST-8'/" "$CFG"
  sed -i "s/option zonename.*/option zonename 'Asia\/Shanghai'/" "$CFG"
  echo "✅ config_generate 默认时区 -> CST-8 / Asia/Shanghai"
else
  echo "::warning::未找到 $CFG，跳过默认值修改"
fi

# ---------------------------------------------------------
# 2. 校验 IPTV 列表已随 files/ 带入
#    workflow 在上一步已执行 `mv files openwrt/files`，OpenWrt 构建系统会把
#    files/ 的内容原样覆盖进 rootfs。这里只做存在性与内容校验，出问题早报错。
#    → 最终固件里的路径：/www/iptv.m3u8
#    → 访问地址：http://192.168.1.1/iptv.m3u8
# ---------------------------------------------------------
IPTV="files/www/iptv.m3u8"

if [ -f "$IPTV" ]; then
  if head -n 1 "$IPTV" | grep -q '^#EXTM3U'; then
    echo "✅ IPTV 列表已带入: /www/iptv.m3u8 ($(grep -c '^#EXTINF' "$IPTV") 个频道, $(wc -c < "$IPTV") 字节)"
  else
    echo "::error::$IPTV 首行不是 #EXTM3U，文件可能损坏"
    exit 1
  fi
else
  echo "::warning::files/www/iptv.m3u8 不存在，固件将不含 IPTV 列表"
fi

echo "=========================================="
echo "diy-part2.sh 完成"
echo "=========================================="


# ---------------------------------------------------------
# 3. 内核 BTF 兜底（honk / dae 的 eBPF CO-RE 需要 /sys/kernel/btf/vmlinux）
#    generic config 里 CONFIG_DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT=y 与 taurus
#    config 里的 CONFIG_DEBUG_INFO_DWARF4=y 同属一个 choice，二义会让
#    oldconfig 把整组 DEBUG_INFO 退回，所以先清掉 generic 的默认项。
#    taurus config 里再按“最后出现者生效”重写一遍这几项。
# ---------------------------------------------------------
GEN_CFG="target/linux/generic/config-6.18"
TAU_CFG="target/linux/taurus/config-6.18"

if [ -f "$GEN_CFG" ]; then
  sed -i '/^CONFIG_DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT=y/d' "$GEN_CFG" || true
  grep -q '^# CONFIG_DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT is not set' "$GEN_CFG" || \
    printf '# CONFIG_DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT is not set\n' >> "$GEN_CFG"
fi

if [ -f "$TAU_CFG" ]; then
  sed -i -E '/^#? ?CONFIG_DEBUG_(KERNEL|INFO|INFO_DWARF4|INFO_BTF|INFO_NONE)[= ]/d' "$TAU_CFG" || true
  cat >> "$TAU_CFG" <<'BTFCFG'
# —— 内核 BTF（honk / dae 需要 CO-RE），由 diy-part2.sh 写入 ——
CONFIG_DEBUG_KERNEL=y
CONFIG_DEBUG_INFO=y
# CONFIG_DEBUG_INFO_NONE is not set
# CONFIG_DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT is not set
CONFIG_DEBUG_INFO_DWARF4=y
CONFIG_DEBUG_INFO_BTF=y
BTFCFG
fi

echo "=== 内核 BTF 预检 ==="
echo "pahole: $(command -v pahole || echo 未找到) $(pahole --version 2>/dev/null || true)"
grep -nE '^CONFIG_DEBUG_(KERNEL|INFO|INFO_DWARF4|INFO_BTF)=|CONFIG_DEBUG_INFO_(NONE|DWARF_TOOLCHAIN_DEFAULT)' "$TAU_CFG" || true
grep -n 'DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT' "$GEN_CFG" || true
# ---------------------------------------------------------
# 3.1 关键修正：DEBUG_INFO_REDUCED=y 会让 CONFIG_DEBUG_INFO_BTF 整条被丢弃
#     （lib/Kconfig.debug: DEBUG_INFO_BTF depends on !DEBUG_INFO_SPLIT && !DEBUG_INFO_REDUCED）
#     Run 8 实测内核 .config：DEBUG_KERNEL/DEBUG_INFO/DWARF4 都进了，但 REDUCED=y 挡住 BTF。
# ---------------------------------------------------------
for f in "$GEN_CFG" "$TAU_CFG"; do
  [ -f "$f" ] || continue
  sed -i -E '/^CONFIG_DEBUG_INFO_(REDUCED|SPLIT)=y/d; /^# CONFIG_DEBUG_INFO_(REDUCED|SPLIT) is not set/d' "$f" || true
  printf '# CONFIG_DEBUG_INFO_REDUCED is not set\n# CONFIG_DEBUG_INFO_SPLIT is not set\n' >> "$f"
done
echo "=== 内核 BTF 预检 v2（REDUCED/SPLIT 已关） ==="
grep -nE 'CONFIG_DEBUG_INFO_(REDUCED|SPLIT|BTF)' "$TAU_CFG" || true
# ---------------------------------------------------------
# 4. BTF 的真正开关在 buildroot 的 .config（CONFIG_KERNEL_*）
#    include/kernel-defaults.mk 第 119 行会把 .config 里所有 CONFIG_KERNEL_*
#    改名成 CONFIG_* 后追加到内核 .config 末尾，优先级高于 target config，
#    所以只在 target/linux/*/config-6.18 里改是没用的（Run 9 已实测）。
#    Config-kernel.in：KERNEL_DEBUG_INFO_REDUCED 对 taurus 默认 y，
#    KERNEL_DEBUG_INFO_BTF 只在白名单 target + BUILDBOT 时默认 y。
# ---------------------------------------------------------
if [ -f .config ]; then
  sed -i -E '/CONFIG_KERNEL_DEBUG_INFO(_NONE|_BTF|_REDUCED)?(=| is not set)/d' .config
  {
    echo 'CONFIG_KERNEL_DEBUG_INFO=y'
    echo '# CONFIG_KERNEL_DEBUG_INFO_NONE is not set'
    echo '# CONFIG_KERNEL_DEBUG_INFO_REDUCED is not set'
    echo 'CONFIG_KERNEL_DEBUG_INFO_BTF=y'
  } >> .config
  echo "=== buildroot KERNEL_DEBUG_INFO 开关 ==="
  grep -nE 'CONFIG_KERNEL_DEBUG_INFO' .config || true
else
  echo "::warning::.config 不存在，BTF 开关未写入"
fi
