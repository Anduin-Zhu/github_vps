#!/bin/bash
# 修复版 start_new.sh —— 适用于 GitHub Codespaces 中的 Docker Windows 11 / Ubuntu Desktop
# 相对原版的主要改动：
#   1. docker compose up -d 脱离终端，避免终端断开触发 SIGTERM
#   2. Windows compose 补 restart: unless-stopped，启动后校验容器真实运行状态
#   3. 存储按可用空间选盘，优先 /tmp 大盘；找不到足够空间时明确报错而非默默塞进 32G 盘
#   4. 补 DISK_FMT=qcow2 / DISK_DISCARD=unmap，容量检查按实际配置计算
#   5. 配置存在则不覆盖（--force 才重写），保护用户手工调整
#   6. CPU/内存按宿主资源自适应；检测 3389 冲突；备份数量有限；使用脚本所在目录
#
# 用法：
#   bash start.fixed.sh [win11|ubuntu|stop|restart|status|help] [all|win11|ubuntu] [--force]
# 常用环境变量：
#   WINDOWS_STORAGE_PATH=/tmp/windows/docker-windows-storage
#   ALLOW_SMALL_STORAGE=Y                  # 允许退回当前目录（不推荐）
#   WINDOWS_CPU_CORES / WINDOWS_RAM_SIZE / WINDOWS_DISK_SIZE / WINDOWS_DISK2_SIZE
#   WINDOWS_USERNAME / WINDOWS_PASSWORD / WINDOWS_SHUTDOWN
#   ROOT_PASSWORD / AUTO_FORWARD_PORTS=Y

set -euo pipefail

# ---------- 参数解析 ----------
MODE="win11"
TARGET="all"
FORCE=0
POSITIONAL=()
for arg in "$@"; do
    case "$arg" in
        --force|-f) FORCE=1 ;;
        *) POSITIONAL+=("$arg") ;;
    esac
done
if [ "${#POSITIONAL[@]}" -ge 1 ]; then MODE="${POSITIONAL[0]}"; fi
if [ "${#POSITIONAL[@]}" -ge 2 ]; then TARGET="${POSITIONAL[1]}"; fi

MIN_SIZE_GB="${MIN_SIZE_GB:-50}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

WINDOWS_DIR="windows"
UBUNTU_DIR="ubuntu"
WINDOWS_STORAGE_SUBDIR="windows/docker-windows-storage"
UBUNTU_STORAGE_SUBDIR="ubuntu/ubuntu-data"

WINDOWS_PATH="$SCRIPT_DIR/$WINDOWS_DIR"
UBUNTU_PATH="$SCRIPT_DIR/$UBUNTU_DIR"
WINDOWS_COMPOSE_FILE="$WINDOWS_PATH/docker-compose.yml"
UBUNTU_COMPOSE_FILE="$UBUNTU_PATH/docker-compose.yml"
UBUNTU_DOCKERFILE="$UBUNTU_PATH/Dockerfile"
UBUNTU_ENTRYPOINT="$UBUNTU_PATH/entrypoint.sh"

# ---------- 资源默认值（按宿主自适应） ----------
HOST_CORES="$(nproc 2>/dev/null || echo 2)"
WINDOWS_CPU_CORES="${WINDOWS_CPU_CORES:-$HOST_CORES}"
if [ "$WINDOWS_CPU_CORES" -gt "$HOST_CORES" ]; then
    echo "⚠️  WINDOWS_CPU_CORES=$WINDOWS_CPU_CORES 超过宿主逻辑核心数 $HOST_CORES，自动降为 $HOST_CORES"
    WINDOWS_CPU_CORES="$HOST_CORES"
fi

AVAIL_MEM_GB="$(free -g 2>/dev/null | awk '/^Mem:/{print $7}' || echo 4)"
if [ -z "${WINDOWS_RAM_SIZE:-}" ]; then
    if [ "$AVAIL_MEM_GB" -ge 6 ]; then
        WINDOWS_RAM_SIZE="4G"
    elif [ "$AVAIL_MEM_GB" -ge 4 ]; then
        WINDOWS_RAM_SIZE="3G"
    else
        WINDOWS_RAM_SIZE="2G"
    fi
fi

WINDOWS_USERNAME="${WINDOWS_USERNAME:-MASTER}"
WINDOWS_PASSWORD="${WINDOWS_PASSWORD:-admin@123}"
WINDOWS_VERSION="${WINDOWS_VERSION:-11}"
WINDOWS_DISK_SIZE="${WINDOWS_DISK_SIZE:-64G}"
WINDOWS_DISK2_SIZE="${WINDOWS_DISK2_SIZE:-10G}"
WINDOWS_SHUTDOWN="${WINDOWS_SHUTDOWN:-Y}"
UBUNTU_ROOT_PASSWORD="${ROOT_PASSWORD:-root}"

if [ "$WINDOWS_PASSWORD" = "admin@123" ] || [ "$UBUNTU_ROOT_PASSWORD" = "root" ]; then
    echo "⚠️  正在使用公开仓库中的默认密码，建议通过 WINDOWS_PASSWORD / ROOT_PASSWORD 覆盖"
fi

# ---------- 工具函数 ----------
backup_file() {
    local file="$1"
    if [ -f "$file" ]; then
        local backup="${file}.bak.$(date +%s)"
        mv "$file" "$backup"
        echo "💾 已备份原文件: $backup"
        # 只保留最近 3 份备份，避免 .bak 无限堆积
        find "$(dirname "$file")" -maxdepth 1 -name "$(basename "$file").bak.*" \
            | sort | head -n -3 | xargs -r rm -f
    fi
}

detect_compose_cmd() {
    if docker compose version &>/dev/null; then
        COMPOSE_CMD="docker compose"
    elif docker-compose version &>/dev/null; then
        COMPOSE_CMD="docker-compose"
    else
        echo "❌ 未检测到 docker compose 或 docker-compose，请先安装 Docker"
        exit 1
    fi
}

# 把 "64G" / "512M" / "64" 转成 GB 整数（向上取整）
to_gb() {
    local val="${1:-0}"
    if [[ "$val" =~ ^([0-9]+)[Gg]$ ]]; then
        echo "${BASH_REMATCH[1]}"
    elif [[ "$val" =~ ^([0-9]+)[Mm]$ ]]; then
        echo $(( (BASH_REMATCH[1] + 1023) / 1024 ))
    elif [[ "$val" =~ ^[0-9]+$ ]]; then
        echo $(( (val + 1023) / 1024 ))
    else
        echo 0
    fi
}

# 按“可用空间”探测大容量盘，优先 /tmp；允许环境变量显式覆盖
detect_large_storage() {
    local override="$1"   # WINDOWS_STORAGE_PATH 或 UBUNTU_STORAGE_PATH
    echo "🔍 检测大容量数据盘（阈值 ${MIN_SIZE_GB}G）..."

    TARGET_MOUNT=""
    TARGET_DEV=""
    TARGET_SIZE_GB=0
    TARGET_AVAIL_GB=0

    if [ -n "$override" ]; then
        TARGET_MOUNT="$override"
        mkdir -p "$TARGET_MOUNT"
        TARGET_DEV="$(findmnt -n -o SOURCE -T "$TARGET_MOUNT" 2>/dev/null || df -P "$TARGET_MOUNT" | awk 'NR==2{print $1}')"
        TARGET_SIZE_GB="$(df -P "$TARGET_MOUNT" | awk 'NR==2{print int($2/1024/1024)}')"
        TARGET_AVAIL_GB="$(df -P "$TARGET_MOUNT" | awk 'NR==2{print int($4/1024/1024)}')"
        echo "✅ 使用显式指定的存储路径: $TARGET_MOUNT（设备: $TARGET_DEV, 可用: ${TARGET_AVAIL_GB}G）"
        return 0
    fi

    # 1) 优先 /tmp：Codespaces 上通常是独立的 /dev/sdb1 大容量临时盘
    if mountpoint -q /tmp 2>/dev/null; then
        local tmp_dev tmp_avail
        tmp_dev="$(findmnt -n -o SOURCE -T /tmp 2>/dev/null || df -P /tmp | awk 'NR==2{print $1}')"
        tmp_avail="$(df -P /tmp | awk 'NR==2{print int($4/1024/1024)}')"
        if [[ "$tmp_dev" == /dev/* ]] && [ "$tmp_avail" -ge "$MIN_SIZE_GB" ]; then
            TARGET_MOUNT="/tmp"
            TARGET_DEV="$tmp_dev"
            TARGET_SIZE_GB="$(df -P /tmp | awk 'NR==2{print int($2/1024/1024)}')"
            TARGET_AVAIL_GB="$tmp_avail"
            echo "✅ 使用 /tmp（设备: $tmp_dev, 容量: ${TARGET_SIZE_GB}G, 可用: ${TARGET_AVAIL_GB}G）"
            return 0
        fi
    fi

    # 2) 扫描其他非伪文件系统，按可用空间排序（排除根盘与 workspace 盘）
    local best_dev="" best_mnt="" best_avail=0
    while read -r dev size avail mnt; do
        [ -z "${dev:-}" ] && continue
        [[ "$avail" =~ ^[0-9]+$ ]] || continue
        [[ "$dev" == /dev/loop* || "$dev" == /dev/ram* ]] && continue
        case "$mnt" in /|/vscode|/workspaces|/boot|/dev|/proc|/sys|/tmp) continue ;; esac
        if [ "$avail" -ge "$MIN_SIZE_GB" ] && [ "$avail" -gt "$best_avail" ]; then
            best_avail="$avail"; best_dev="$dev"; best_mnt="$mnt"
        fi
    done < <(df -P -x tmpfs -x devtmpfs -x overlay -x proc -x sysfs -x cgroup2 -x cgroup 2>/dev/null | awk 'NR>1{print $1, int($2/1024/1024), int($4/1024/1024), $6}')

    if [ -n "$best_mnt" ]; then
        TARGET_MOUNT="$best_mnt"
        TARGET_DEV="$best_dev"
        TARGET_AVAIL_GB="$best_avail"
        TARGET_SIZE_GB="$(df -P "$best_mnt" | awk 'NR==2{print int($2/1024/1024)}')"
        echo "✅ 使用数据盘: $best_dev -> $best_mnt（可用: ${best_avail}G）"
        return 0
    fi

    # 3) 找不到足够大的盘：默认拒绝，避免把 Windows 数据塞进 32G 持久化盘
    local cur_dev cur_avail
    cur_dev="$(findmnt -n -o SOURCE -T "$SCRIPT_DIR" 2>/dev/null || df -P "$SCRIPT_DIR" | awk 'NR==2{print $1}')"
    cur_avail="$(df -P "$SCRIPT_DIR" | awk 'NR==2{print int($4/1024/1024)}')"
    echo "❌ 未检测到可用空间 >= ${MIN_SIZE_GB}G 的数据盘；当前目录 $SCRIPT_DIR 仅剩 ${cur_avail}G（设备: $cur_dev）" >&2
    echo "   请不要把 Windows 虚拟盘放在 32G 持久化盘上，否则会很快写满并触发 <5% 告警。" >&2
    echo "   解决办法（任选其一）：" >&2
    echo "   1) 手动指定大盘路径：WINDOWS_STORAGE_PATH=/tmp/windows/docker-windows-storage bash $0 $MODE" >&2
    echo "   2) 确认 /tmp 是否为独立大容量盘：df -h /tmp; mountpoint -q /tmp && echo TMP_IS_MOUNT" >&2
    echo "   3) 若确实要冒风险使用当前目录：ALLOW_SMALL_STORAGE=Y bash $0 $MODE" >&2
    if [ "${ALLOW_SMALL_STORAGE:-N}" != "Y" ]; then
        exit 1
    fi
    TARGET_MOUNT="$SCRIPT_DIR"
    TARGET_DEV="$cur_dev"
    TARGET_SIZE_GB="$(df -P "$SCRIPT_DIR" | awk 'NR==2{print int($2/1024/1024)}')"
    TARGET_AVAIL_GB="$cur_avail"
    echo "⚠️  已按 ALLOW_SMALL_STORAGE=Y 强制使用当前目录: $TARGET_MOUNT"
}

prepare_windows_storage() {
    if [ -n "${WINDOWS_STORAGE_PATH:-}" ]; then
        # 显式指定的是完整存储路径，不再重复拼接子目录
        detect_large_storage "$WINDOWS_STORAGE_PATH"
    else
        detect_large_storage ""
        WINDOWS_STORAGE_PATH="$TARGET_MOUNT/$WINDOWS_STORAGE_SUBDIR"
    fi
    mkdir -p "$WINDOWS_STORAGE_PATH"
    echo "📂 Windows Storage 路径: $WINDOWS_STORAGE_PATH"
}

prepare_ubuntu_storage() {
    if [ -n "${UBUNTU_STORAGE_PATH:-}" ]; then
        detect_large_storage "$UBUNTU_STORAGE_PATH"
    else
        detect_large_storage ""
        UBUNTU_STORAGE_PATH="$TARGET_MOUNT/$UBUNTU_STORAGE_SUBDIR"
    fi
    mkdir -p "$UBUNTU_STORAGE_PATH"
    echo "📂 Ubuntu Storage 路径: $UBUNTU_STORAGE_PATH"
}

check_port_conflict() {
    local port="$1" other="$2"
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$other"; then
        echo "❌ 端口 ${port} 与正在运行的容器 '$other' 冲突，请先执行：bash $0 stop $other"
        exit 1
    fi
}

verify_running() {
    local name="$1"
    local i
    for i in $(seq 1 20); do
        if [ "$(docker inspect --format '{{.State.Running}}' "$name" 2>/dev/null || echo false)" = "true" ]; then
            return 0
        fi
        sleep 1
    done
    echo "❌ 容器 '$name' 启动后未能保持运行，最近日志：" >&2
    docker logs --tail=30 "$name" 2>&1 >&2 || true
    exit 1
}

forward_ports_hint() {
    echo "💡 若 Codespaces 的 PORTS 面板没有自动出现端口，可执行："
    echo "   gh codespace ports forward 8006:8006"
    if [ "${AUTO_FORWARD_PORTS:-N}" = "Y" ] && command -v gh >/dev/null 2>&1; then
        gh codespace ports forward 8006:8006 || true
    fi
}

# ---------- Windows ----------
start_windows() {
    echo "🪟 模式: Windows 11"
    detect_compose_cmd
    check_port_conflict 3389 "ubuntu-web"
    mkdir -p "$WINDOWS_PATH"
    prepare_windows_storage

    local need_gb
    need_gb=$(( $(to_gb "$WINDOWS_DISK_SIZE") + $(to_gb "$WINDOWS_DISK2_SIZE") ))
    echo "   可用空间: ${TARGET_AVAIL_GB}G，虚拟磁盘配置: ${need_gb}G"
    if [ "$TARGET_AVAIL_GB" -lt "$need_gb" ]; then
        echo "⚠️  警告: 可用空间 ${TARGET_AVAIL_GB}G 小于虚拟磁盘配置 ${need_gb}G"
        echo "    已启用 qcow2 稀疏格式，实际占用取决于 Windows 内部写入量；"
        echo "    若 Windows 内部使用超过 ${TARGET_AVAIL_GB}G，仍会写满磁盘。"
    fi

    if [ -f "$WINDOWS_COMPOSE_FILE" ] && [ "$FORCE" -eq 0 ]; then
        echo "ℹ️  已存在 $WINDOWS_COMPOSE_FILE，保留不覆盖（加 --force 可重新生成）"
    else
        backup_file "$WINDOWS_COMPOSE_FILE"
        local disk2_block=""
        if [ "$(to_gb "$WINDOWS_DISK2_SIZE")" -gt 0 ]; then
            disk2_block="      DISK2_SIZE: \"${WINDOWS_DISK2_SIZE}\""
        fi
        cat > "$WINDOWS_COMPOSE_FILE" << EOF
services:
  windows:
    image: dockurr/windows
    container_name: windows
    restart: unless-stopped
    environment:
      VERSION: "${WINDOWS_VERSION}"
      USERNAME: "${WINDOWS_USERNAME}"
      PASSWORD: "${WINDOWS_PASSWORD}"
      RAM_SIZE: "${WINDOWS_RAM_SIZE}"
      CPU_CORES: "${WINDOWS_CPU_CORES}"
      DISK_SIZE: "${WINDOWS_DISK_SIZE}"
${disk2_block}
      DISK_FMT: "qcow2"
      DISK_DISCARD: "unmap"
      SHUTDOWN: "${WINDOWS_SHUTDOWN}"
    devices:
      - /dev/kvm
      - /dev/net/tun
    cap_add:
      - NET_ADMIN
    ports:
      - "8006:8006"
      - "3389:3389/tcp"
      - "3389:3389/udp"
    volumes:
      - "${WINDOWS_STORAGE_PATH}:/storage"
    stop_grace_period: 2m
EOF
        echo "✅ 已生成: $WINDOWS_COMPOSE_FILE"
    fi

    echo ""
    echo "🚀 执行: $COMPOSE_CMD -f $WINDOWS_COMPOSE_FILE up -d"
    echo ""
    $COMPOSE_CMD -f "$WINDOWS_COMPOSE_FILE" up -d
    verify_running "windows"

    echo ""
    echo "🎉 容器 windows 正在运行"
    echo "   管理界面: http://localhost:8006"
    echo "   RDP 连接: localhost:3389"
    echo "   用户名: ${WINDOWS_USERNAME}"
    echo "   密码: ${WINDOWS_PASSWORD}"
    echo "   配置目录: $WINDOWS_PATH"
    echo "   数据存储: $WINDOWS_STORAGE_PATH"
    echo "   宿主机设备: $TARGET_DEV"
    forward_ports_hint
}

# ---------- Ubuntu ----------
start_ubuntu() {
    echo "🐧 模式: Ubuntu Desktop"
    detect_compose_cmd
    check_port_conflict 3389 "windows"
    mkdir -p "$UBUNTU_PATH"
    prepare_ubuntu_storage

    if [ -f "$UBUNTU_DOCKERFILE" ] && [ "$FORCE" -eq 0 ]; then
        echo "ℹ️  已存在 $UBUNTU_DOCKERFILE，保留不覆盖（加 --force 可重新生成）"
    else
        backup_file "$UBUNTU_DOCKERFILE"
        cat > "$UBUNTU_DOCKERFILE" << 'EOF'
FROM ubuntu:22.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && \
    apt-get install -y --no-install-recommends \
      shellinabox openssh-server sudo vim nano curl wget \
      ca-certificates net-tools iproute2 locales tzdata procps \
      dbus-x11 xrdp xfce4 xfce4-terminal && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*
RUN mkdir -p /run/sshd /workspace && \
    printf '\nPermitRootLogin yes\nPasswordAuthentication yes\n' >> /etc/ssh/sshd_config && \
    echo "startxfce4" > /root/.xsession && \
    chmod +x /root/.xsession && \
    adduser xrdp ssl-cert
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh
EXPOSE 22 3389 4200
CMD ["/entrypoint.sh"]
EOF
        echo "✅ 已生成: $UBUNTU_DOCKERFILE"
    fi

    if [ -f "$UBUNTU_ENTRYPOINT" ] && [ "$FORCE" -eq 0 ]; then
        echo "ℹ️  已存在 $UBUNTU_ENTRYPOINT，保留不覆盖"
    else
        backup_file "$UBUNTU_ENTRYPOINT"
        cat > "$UBUNTU_ENTRYPOINT" << 'EOF'
#!/bin/bash
set -e
: "${ROOT_PASSWORD:=root}"
echo "🔐 设置 root 密码..."
echo "root:${ROOT_PASSWORD}" | chpasswd
echo "🔑 生成 SSH host keys..."
ssh-keygen -A
echo "📁 准备运行目录..."
mkdir -p /var/run/sshd /var/run/xrdp /var/log/xrdp
rm -f /var/run/xrdp/xrdp.pid /var/run/xrdp/xrdp-sesman.pid
echo "🚀 启动 SSH 服务，外部端口 8022，容器内端口 22..."
/usr/sbin/sshd
echo "🚀 启动 Web 终端，端口 4200..."
/usr/bin/shellinaboxd -t -p 4200 -s "/:LOGIN" &
echo "🚀 启动 XRDP 会话服务..."
/usr/sbin/xrdp-sesman
echo "✅ Ubuntu 容器已启动"
echo "   RDP: 3389"
echo "   SSH: 8022"
echo "   Web Terminal: 4200"
exec /usr/sbin/xrdp --nodaemon
EOF
        chmod +x "$UBUNTU_ENTRYPOINT"
        echo "✅ 已生成: $UBUNTU_ENTRYPOINT"
    fi

    if [ -f "$UBUNTU_COMPOSE_FILE" ] && [ "$FORCE" -eq 0 ]; then
        echo "ℹ️  已存在 $UBUNTU_COMPOSE_FILE，保留不覆盖（加 --force 可重新生成）"
    else
        backup_file "$UBUNTU_COMPOSE_FILE"
        cat > "$UBUNTU_COMPOSE_FILE" << EOF
services:
  ubuntu:
    build: .
    container_name: ubuntu-web
    restart: unless-stopped
    environment:
      ROOT_PASSWORD: "${UBUNTU_ROOT_PASSWORD}"
    ports:
      - "3389:3389"
      - "8022:22"
      - "4200:4200"
    volumes:
      - "${UBUNTU_STORAGE_PATH}:/workspace"
EOF
        echo "✅ 已生成: $UBUNTU_COMPOSE_FILE"
    fi

    echo ""
    echo "🚀 执行: $COMPOSE_CMD -f $UBUNTU_COMPOSE_FILE up -d --build"
    echo ""
    $COMPOSE_CMD -f "$UBUNTU_COMPOSE_FILE" up -d --build
    verify_running "ubuntu-web"

    echo ""
    echo "🎉 容器 ubuntu-web 正在运行"
    echo "   RDP: localhost:3389"
    echo "   SSH: localhost:8022"
    echo "   Web 终端: http://localhost:4200"
    echo "   用户名: root"
    echo "   密码: ${UBUNTU_ROOT_PASSWORD}"
    echo "   配置目录: $UBUNTU_PATH"
    echo "   数据目录: $UBUNTU_STORAGE_PATH"
    echo "   宿主机设备: $TARGET_DEV"
    echo "💡 若 PORTS 面板未出现端口：gh codespace ports forward 4200:4200 8022:8022"
}

# ---------- 停止 / 重启 / 状态 ----------
stop_windows() {
    echo "🛑 停止 Windows 容器..."
    if [ -f "$WINDOWS_COMPOSE_FILE" ]; then
        detect_compose_cmd
        $COMPOSE_CMD -f "$WINDOWS_COMPOSE_FILE" down 2>/dev/null || true
    fi
    if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "windows"; then
        docker stop windows 2>/dev/null || true
        docker rm windows 2>/dev/null || true
    fi
    echo "✅ Windows 容器已停止（数据目录保留）"
}

stop_ubuntu() {
    echo "🛑 停止 Ubuntu 容器..."
    if [ -f "$UBUNTU_COMPOSE_FILE" ]; then
        detect_compose_cmd
        $COMPOSE_CMD -f "$UBUNTU_COMPOSE_FILE" down 2>/dev/null || true
    fi
    if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "ubuntu-web"; then
        docker stop ubuntu-web 2>/dev/null || true
        docker rm ubuntu-web 2>/dev/null || true
    fi
    echo "✅ Ubuntu 容器已停止（数据目录保留）"
}

apply_target() {
    local action="$1" target="$2"
    case "$target" in
        all)
            "$action" "windows"; "$action" "ubuntu"
            ;;
        win|win11|windows)
            "$action" "windows"
            ;;
        ubuntu|linux)
            "$action" "ubuntu"
            ;;
        *)
            echo "❌ 不支持的目标: $target"
            echo "   可选: all | win11 | ubuntu"
            exit 1
            ;;
    esac
}

stop_target() { apply_target stop_windows "$TARGET"; }

restart_target() {
    case "$TARGET" in
        win|win11|windows)
            stop_windows; start_windows
            ;;
        ubuntu|linux)
            stop_ubuntu; start_ubuntu
            ;;
        all)
            echo "❌ restart 不支持 all：Windows 与 Ubuntu 共用 3389 端口，不能同时运行。"
            echo "   请分别执行：bash $0 restart win11 或 bash $0 restart ubuntu"
            exit 1
            ;;
        *)
            echo "❌ 不支持的目标: $TARGET（可选: win11 | ubuntu）"
            exit 1
            ;;
    esac
}

show_status() {
    echo "📊 容器状态:"
    docker ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}' 2>/dev/null || echo "Docker 不可用"
    for name in windows ubuntu-web; do
        if docker inspect "$name" >/dev/null 2>&1; then
            docker inspect --format "${name}: Running={{.State.Running}} Status={{.State.Status}} Exit={{.State.ExitCode}} Restarts={{.RestartCount}} Restart={{.HostConfig.RestartPolicy.Name}}" "$name"
        fi
    done
    echo ""
    echo "💽 磁盘使用:"
    df -h / /tmp "$SCRIPT_DIR" 2>/dev/null || true
}

show_usage() {
    cat << EOF
用法:
  bash $0                      # 默认启动 Windows 11
  bash $0 win11                # 启动 Windows 11（后台 + 自动重启）
  bash $0 ubuntu               # 启动 Ubuntu Desktop
  bash $0 stop [win11|ubuntu|all]
  bash $0 restart [win11|ubuntu|all]
  bash $0 status
  bash $0 help
  bash $0 win11 --force        # 强制重新生成 compose 配置

配置目录:
  Windows: $WINDOWS_PATH
  Ubuntu:  $UBUNTU_PATH

数据目录:
  Windows: <大容量盘>/$WINDOWS_STORAGE_SUBDIR
  Ubuntu:  <大容量盘>/$UBUNTU_STORAGE_SUBDIR

常用环境变量:
  WINDOWS_STORAGE_PATH=/tmp/windows/docker-windows-storage
  ALLOW_SMALL_STORAGE=Y      # 允许退回当前目录（不推荐）
  WINDOWS_USERNAME=MASTER WINDOWS_PASSWORD=admin@123
  WINDOWS_VERSION=11 WINDOWS_RAM_SIZE=${WINDOWS_RAM_SIZE} WINDOWS_CPU_CORES=${WINDOWS_CPU_CORES}
  WINDOWS_DISK_SIZE=${WINDOWS_DISK_SIZE} WINDOWS_DISK2_SIZE=${WINDOWS_DISK2_SIZE}
  WINDOWS_SHUTDOWN=${WINDOWS_SHUTDOWN}
  ROOT_PASSWORD=root AUTO_FORWARD_PORTS=Y
EOF
}

case "$MODE" in
    win|win11|windows) start_windows ;;
    ubuntu|linux)      start_ubuntu ;;
    stop)              stop_target ;;
    restart|reboot)    restart_target ;;
    status|ps)         show_status ;;
    help|-h|--help)    show_usage ;;
    *)
        echo "❌ 不支持的模式: $MODE"
        echo ""
        show_usage
        exit 1
        ;;
esac
