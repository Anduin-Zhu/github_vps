#!/bin/bash
# CentOS 7（EOL）SSH 命令行容器 —— 仅占用约 300MB，不与 Windows 的 3389 冲突
# 用法：
#   bash start_centos7.sh [start|stop|restart|status|shell] [--force]
# 环境变量：
#   CENTOS7_ROOT_PASSWORD   默认 centos7@123（公开仓库请使用自定义密码）
#   CENTOS7_SSH_PORT        默认 8022（若 Ubuntu 模式正在运行会冲突）
#   CENTOS7_MIRROR          aliyun（默认，国内快）| vault（官方归档）| almalinux
#   CENTOS7_STORAGE_PATH    自定义持久化目录，默认 <脚本目录>/centos7/data

set -euo pipefail

MODE="start"
FORCE=0
POSITIONAL=()
for arg in "$@"; do
    case "$arg" in
        --force|-f) FORCE=1 ;;
        *) POSITIONAL+=("$arg") ;;
    esac
done
if [ "${#POSITIONAL[@]}" -ge 1 ]; then MODE="${POSITIONAL[0]}"; fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CENTOS_DIR="$SCRIPT_DIR/centos7"
DOCKERFILE="$CENTOS_DIR/Dockerfile"
ENTRYPOINT="$CENTOS_DIR/entrypoint.sh"
COMPOSE_FILE="$CENTOS_DIR/docker-compose.yml"
CONTAINER="centos7-ssh"

ROOT_PASSWORD="${CENTOS7_ROOT_PASSWORD:-centos7@123}"
SSH_PORT="${CENTOS7_SSH_PORT:-8022}"
MIRROR="${CENTOS7_MIRROR:-aliyun}"
STORAGE_PATH="${CENTOS7_STORAGE_PATH:-$CENTOS_DIR/data}"

if [ "$ROOT_PASSWORD" = "centos7@123" ]; then
    echo "⚠️  正在使用默认密码，建议通过 CENTOS7_ROOT_PASSWORD 指定自己的密码"
fi
echo "⚠️  CentOS 7 已于 2024-06-30 EOL，无官方安全更新，仅建议用于旧环境兼容性测试"

backup_file() {
    local file="$1"
    if [ -f "$file" ]; then
        local backup="${file}.bak.$(date +%s)"
        mv "$file" "$backup"
        echo "💾 已备份: $backup"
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
        echo "❌ 未检测到 docker compose，请先安装 Docker"
        exit 1
    fi
}

check_port_conflict() {
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "ubuntu-web"; then
        echo "❌ 端口 ${SSH_PORT} 与正在运行的 ubuntu-web 冲突，请先执行：bash $0 stop 或停止 Ubuntu"
        exit 1
    fi
    if ss -ltn 2>/dev/null | grep -q ":${SSH_PORT} "; then
        echo "⚠️  端口 ${SSH_PORT} 已被占用，请设置 CENTOS7_SSH_PORT 换一个端口"
        exit 1
    fi
}

verify_running() {
    for i in $(seq 1 20); do
        if [ "$(docker inspect --format '{{.State.Running}}' "$CONTAINER" 2>/dev/null || echo false)" = "true" ]; then
            return 0
        fi
        sleep 1
    done
    echo "❌ 容器 $CONTAINER 启动失败，最近日志：" >&2
    docker logs --tail=30 "$CONTAINER" 2>&1 >&2 || true
    exit 1
}

# 根据所选镜像源生成 yum 修复命令
yum_fix_cmd() {
    case "$MIRROR" in
        aliyun)
            cat << 'EOF'
sed -i 's/^mirrorlist=/#mirrorlist=/g; s|^#baseurl=http://mirror.centos.org/centos/$releasever|baseurl=https://mirrors.aliyun.com/centos-vault/7.9.2009|g' /etc/yum.repos.d/CentOS-Base.repo
EOF
            ;;
        vault)
            cat << 'EOF'
sed -i 's/^mirrorlist=/#mirrorlist=/g; s|^#baseurl=http://mirror.centos.org/centos/$releasever|baseurl=http://vault.centos.org/7.9.2009|g' /etc/yum.repos.d/CentOS-Base.repo
EOF
            ;;
        almalinux)
            echo "curl -fsSL -o /etc/yum.repos.d/CentOS-Base.repo https://el7.repo.almalinux.org/centos/CentOS-Base.repo"
            ;;
        *)
            echo "❌ 不支持的 CENTOS7_MIRROR: $MIRROR（可选 aliyun | vault | almalinux）" >&2
            exit 1
            ;;
    esac
}

start_centos7() {
    echo "🐧 模式: CentOS 7（仅 SSH）"
    detect_compose_cmd
    check_port_conflict
    mkdir -p "$CENTOS_DIR" "$STORAGE_PATH"

    if [ -f "$DOCKERFILE" ] && [ "$FORCE" -eq 0 ]; then
        echo "ℹ️  已存在 $DOCKERFILE，保留不覆盖（加 --force 重新生成）"
    else
        backup_file "$DOCKERFILE"
        local fix
        fix="$(yum_fix_cmd)"
        cat > "$DOCKERFILE" << EOF
FROM centos:7
ENV TZ=Asia/Shanghai
RUN ${fix} && \\
    yum clean all && \\
    yum makecache && \\
    yum install -y openssh-server passwd vim-enhanced net-tools iproute2 curl wget tar && \\
    yum clean all && \\
    rm -rf /var/cache/yum && \\
    ssh-keygen -A && \\
    mkdir -p /run/sshd && \\
    sed -i 's/^#*PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config && \\
    sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication yes/' /etc/ssh/sshd_config
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh
EXPOSE 22
CMD ["/entrypoint.sh"]
EOF
        echo "✅ 已生成: $DOCKERFILE（yum 源: $MIRROR）"
    fi

    if [ -f "$ENTRYPOINT" ] && [ "$FORCE" -eq 0 ]; then
        echo "ℹ️  已存在 $ENTRYPOINT，保留不覆盖"
    else
        backup_file "$ENTRYPOINT"
        cat > "$ENTRYPOINT" << 'EOF'
#!/bin/bash
set -e
: "${ROOT_PASSWORD:=centos7@123}"
echo "root:${ROOT_PASSWORD}" | chpasswd
mkdir -p /run/sshd
exec /usr/sbin/sshd -D -e
EOF
        chmod +x "$ENTRYPOINT"
        echo "✅ 已生成: $ENTRYPOINT"
    fi

    if [ -f "$COMPOSE_FILE" ] && [ "$FORCE" -eq 0 ]; then
        echo "ℹ️  已存在 $COMPOSE_FILE，保留不覆盖（加 --force 重新生成）"
    else
        backup_file "$COMPOSE_FILE"
        cat > "$COMPOSE_FILE" << EOF
services:
  centos7:
    build: .
    container_name: ${CONTAINER}
    restart: unless-stopped
    environment:
      ROOT_PASSWORD: "${ROOT_PASSWORD}"
    ports:
      - "${SSH_PORT}:22"
    volumes:
      - "${STORAGE_PATH}:/workspace"
EOF
        echo "✅ 已生成: $COMPOSE_FILE"
    fi

    echo ""
    echo "🚀 执行: $COMPOSE_CMD -f $COMPOSE_FILE up -d --build"
    echo ""
    $COMPOSE_CMD -f "$COMPOSE_FILE" up -d --build
    verify_running "$CONTAINER"

    echo ""
    echo "🎉 容器 $CONTAINER 正在运行"
    echo "   SSH: ssh root@localhost -p ${SSH_PORT}"
    echo "   用户名: root"
    echo "   密码: ${ROOT_PASSWORD}"
    echo "   持久化目录(容器内 /workspace): $STORAGE_PATH"
    echo "   进入容器: bash $0 shell"
    if command -v gh >/dev/null 2>&1; then
        echo "💡 若 Codespaces 端口面板未出现 ${SSH_PORT}：gh codespace ports forward ${SSH_PORT}:${SSH_PORT}"
    fi
}

stop_centos7() {
    echo "🛑 停止 CentOS 7 容器..."
    if [ -f "$COMPOSE_FILE" ]; then
        detect_compose_cmd
        $COMPOSE_CMD -f "$COMPOSE_FILE" down 2>/dev/null || true
    fi
    if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$CONTAINER"; then
        docker stop "$CONTAINER" 2>/dev/null || true
        docker rm "$CONTAINER" 2>/dev/null || true
    fi
    echo "✅ 已停止（数据目录 $STORAGE_PATH 保留）"
}

show_status() {
    echo "📊 容器状态:"
    docker ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}' 2>/dev/null || echo "Docker 不可用"
    if docker inspect "$CONTAINER" >/dev/null 2>&1; then
        docker inspect --format "${CONTAINER}: Running={{.State.Running}} Status={{.State.Status}} Exit={{.State.ExitCode}} Restart={{.HostConfig.RestartPolicy.Name}}" "$CONTAINER"
    fi
}

show_usage() {
    cat << EOF
用法:
  bash $0 [start|stop|restart|status|shell] [--force]

环境变量:
  CENTOS7_ROOT_PASSWORD=${ROOT_PASSWORD}
  CENTOS7_SSH_PORT=${SSH_PORT}
  CENTOS7_MIRROR=${MIRROR}       # aliyun | vault | almalinux
  CENTOS7_STORAGE_PATH=${STORAGE_PATH}

连接:
  ssh root@localhost -p ${SSH_PORT}
EOF
}

case "$MODE" in
    start)        start_centos7 ;;
    stop)         stop_centos7 ;;
    restart)      stop_centos7; start_centos7 ;;
    status|ps)    show_status ;;
    shell|exec)   docker exec -it "$CONTAINER" bash ;;
    help|-h|--help) show_usage ;;
    *)
        echo "❌ 不支持的模式: $MODE"
        show_usage
        exit 1
        ;;
esac
