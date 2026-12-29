# github_vps

在 GitHub 上申请免费的 VPS。

> 图文教程：https://mp.weixin.qq.com/s/vnA2AXD5zXiXGJNPdNH0BA

## 创建示例

### Ubuntu
<p align="center">
  <img width="512" alt="image" src="https://github.com/user-attachments/assets/93f97616-8aaf-4206-857a-5d17aed8c4d2" />
</p>

### Windows
<p align="center">
  <img width="512" alt="image" src="https://github.com/user-attachments/assets/f40bc167-62b7-4b29-91e0-15e07a76e21c" />
</p>

## 部署教程

先给脚本添加执行权限。

```bash
chmod +x start.sh
```

## Ubuntu 使用教程

### 启动 Ubuntu

```bash
bash start.sh ubuntu
```

### 默认登录信息

Web 终端：

```text
地址：http://<url>:4200
用户名：root
密码：root
```

SSH：

```text
地址：<url>:8022
用户名：root
密码：root
```

RDP：

```text
地址：<url>:3389
用户名：root
密码：root
```

### 修改 Ubuntu root 密码

启动时可以通过 `ROOT_PASSWORD` 指定 root 密码。

```bash
ROOT_PASSWORD='admin@123' bash start.sh ubuntu
```

### 连接 SSH

本地连接示例：

```bash
ssh root@localhost -p 8022
```

如果使用外部地址，将 `localhost` 替换为你的访问地址。

```bash
ssh root@<url> -p 8022
```

### 连接 RDP

```text
地址：<url>:3389
用户名：root
密码：root
```

如果你启动时设置了 `ROOT_PASSWORD`，这里的密码就是你设置的值。

### 停止 Ubuntu

```bash
bash start.sh stop ubuntu
```

## Windows 使用教程

> 不同Windows版本可以在这里看：https://hub.docker.com/r/dockurr/windows
> 
> 然后改：
> ```bash
> environment:
>     VERSION: "11"
> ```

### 启动 Windows 11

默认启动 Windows 11。

```bash
bash start.sh
```

也可以显式指定 Win11。

```bash
bash start.sh win11
```

### 默认登录信息

管理界面：

```text
地址：http://<url>:8006
```

RDP：

```text
地址：<url>:3389
用户名：MASTER
密码：admin@123
```

### 修改 Windows 登录信息

启动前可以通过环境变量修改用户名和密码。

```bash
WINDOWS_USERNAME='MASTER' WINDOWS_PASSWORD='admin@123' bash start.sh win11
```

也可以修改资源配置。

```bash
WINDOWS_RAM_SIZE='4G' WINDOWS_CPU_CORES='4' WINDOWS_DISK_SIZE='64G' bash start.sh win11
```

### 停止 Windows

```bash
bash start.sh stop win11
```

## 停止全部

如果需要同时停止 Windows 和 Ubuntu，执行：

```bash
bash start.sh stop
```

## 新脚本 start_new.sh（推荐）

原 `start.sh` 保留不动；修复版单独放在 `start_new.sh`，用法一致但更稳：后台启动（`up -d`）+ 自动重启 + 启动后校验容器真实运行状态；配置文件默认存在即保留，需要重新生成时加 `--force`。

```bash
bash start_new.sh                    # 默认启动 Windows 11
bash start_new.sh ubuntu             # 启动 Ubuntu Desktop
bash start_new.sh status             # 查看容器与磁盘状态
bash start_new.sh restart win11      # 重启 Windows（不能用 all，因为与 Ubuntu 共用 3389）
bash start_new.sh win11 --force      # 强制重新生成 windows/docker-compose.yml
```

脚本会自动寻找可用空间 ≥ 50G 的数据盘（优先 `/tmp`），找不到时**报错退出**，避免把 Windows 虚拟盘写进 32G 的系统盘。可按需显式指定：

```bash
MIN_SIZE_GB=30 \
WINDOWS_STORAGE_PATH=/tmp/windows/docker-windows-storage \
WINDOWS_DISK_SIZE=32G WINDOWS_DISK2_SIZE=0 \
WINDOWS_RAM_SIZE=6G \
bash start_new.sh win11
```

`.devcontainer/devcontainer.json` 已配置 `forwardPorts`，Codespaces 会自动转发 8006 / 3389 / 4200 / 8022；若端口面板仍为空，可执行 `gh codespace ports forward 8006:8006`。

## CentOS 7（仅 SSH）

`start_centos7.sh` 会启动一个轻量 CentOS 7 容器（约 300MB，**仅 SSH，不占 3389**，可与 Windows 并存）。CentOS 7 已于 2024-06-30 EOL，脚本会自动把失效的 yum 源切换到归档源，仅建议用于旧环境兼容性测试。

```bash
CENTOS7_ROOT_PASSWORD='你的密码' bash start_centos7.sh
```

连接（Codespaces 里需先转发 8022 端口）：

```bash
ssh root@localhost -p 8022
```

其他命令：

```bash
bash start_centos7.sh status      # 查看状态
bash start_centos7.sh shell       # 进入容器
bash start_centos7.sh stop        # 停止（数据保留）
```

若 8022 与 Ubuntu 冲突，可设 `CENTOS7_SSH_PORT=8023`；若 yum 归档源不通，可设 `CENTOS7_MIRROR=vault` 并加 `--force` 重建。

## 端口说明

| 系统      | 服务       | 端口   |
| ------- | -------- | ---- |
| Ubuntu  | Web 终端   | 4200 |
| Ubuntu  | SSH      | 8022 |
| Ubuntu  | RDP      | 3389 |
| Windows | Web 管理界面 | 8006 |
| Windows | RDP      | 3389 |

注意，Ubuntu 和 Windows 都会使用 `3389` 端口。如果需要切换系统，请先停止当前正在运行的系统。

```bash
bash start.sh stop ubuntu
```

或者：

```bash
bash start.sh stop win11
```

## 常见问题
### 远程控制延迟太高
默认codespaces的VNC是卡的。可以在系统里装一个远程控制软件，比如Todesk、向日葵等，速度就很快了。

### 远程怎么访问
把URL从private改为public：

<img width="1080" height="434" alt="image" src="https://github.com/user-attachments/assets/f96a9008-dd7f-4874-954f-bcbb4dd6caf9" />

### 一小时就自动删了
没有活动下会被删，可以跑点任务，并把auto-delete关了：

<img width="1080" height="491" alt="image" src="https://github.com/user-attachments/assets/88001754-7bc5-4b43-b854-e3b2a02ee033" />






