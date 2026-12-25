# sing-box REALITY 安装器

支持 Alpine Linux（OpenRC）和 Debian 12 及以上（systemd）。需 root 权限、可用软件源与 GitHub 网络连接。未运行对应服务管理器的容器不适用。

## 一键安装与升级

固定使用 [官方 sing-box 1.14.11](https://github.com/SagerNet/sing-box/releases/tag/v1.14.11)，支持 amd64、arm64、armv7、s390x。Alpine 前三种架构选用 musl 包。独立服务名为 `sing-box-reality`。首次安装在本机随机生成 admin UUID、REALITY 私钥和短 ID。升级保留已有凭据，不会自动轮换旧版固定凭据。请妥善保管配置和链接。

已有其他项目的 `xy` 时安装会安全退出，不接管原命令、不导入其他服务配置。请在没有命令冲突的主机安装。

在服务器 root 终端执行，无需 Token 或登录 GitHub。重复运行同一命令即可升级。

~~~sh
curl -fsSL https://raw.githubusercontent.com/brian952700/sing-box-reality/main/install-fixed.sh | sh
~~~

如果没有 curl，请在 Debian 上先运行 `apt-get update && apt-get install -y curl ca-certificates`，在 Alpine 上运行 `apk add --no-cache curl ca-certificates`。也可[下载脚本](https://github.com/brian952700/sing-box-reality/blob/main/install-fixed.sh)后执行 `sh install-fixed.sh`，管理程序已内嵌。

首次安装时依次输入两项。

1. **监听端口**必须填写，范围为 10000–65535。
2. **REALITY 目标域名**可直接回车使用 `addons.mozilla.org`，也可填写自定义域名。请只填域名，不带协议、路径或端口。目标使用 443 端口，链接中的 SNI 与域名一致。

初始用户名为 `admin`。安装完成后会显示 VLESS 链接。已有安装保留原端口、目标域名、用户、凭据和出口规则。

## 安装和升级

- 依赖齐全时跳过软件包安装。安装器分别核对本地 sing-box 和 `xy` 的 SHA-256，按需下载内核或提取内嵌管理程序。新下载的 sing-box 同时校验压缩包和解压后的程序。仅更新 `xy` 时不会重启 sing-box。
- 安装器保留已停止服务的状态。更新运行中的 sing-box 内核后会检查进程与 TCP 监听。升级失败时尝试恢复原文件、服务和自启状态。
- 如果安装中途被打断，重新执行安装命令。持有本地安装脚本且已安装 Python 3 时，可运行 `sh install-fixed.sh`，先尝试从事务备份恢复，再检查更新。首次运行一键命令仍需联网获取脚本。
- 校验通过时显示中文警告摘要。要查看当前配置的完整校验结果，可运行 `/opt/sing-box-reality/sing-box check -c /opt/sing-box-reality/config.json`。通过 `NO_COLOR=1` 可禁用颜色。

## 管理菜单

以 root 运行 `xy`。首页显示本机服务状态、开机自启、监听端口和用户数量。

| 选项 | 功能 |
| --- | --- |
| 1 | 查看所有用户及对应的 VLESS 链接 |
| 2 | 新增用户并显示链接 |
| 3 | 给原有的未命名用户命名 |
| 4 | 删除用户，至少保留一名用户 |
| 5 | 设置、更换出口或恢复原始路由 |
| 7 | 验证配置后重启 sing-box 并检查监听 |
| 6 | 完整卸载，需输入 `UNINSTALL` 确认 |
| 0 | 退出 |

也支持 `xy list`、`xy add 用户名`、`xy remove 用户名` 和 `xy name-existing 用户名`。用户名为 1–64 位英文字母、数字、点、下划线或连字符，首位为字母或数字。

运行中修改用户或出口时，`xy` 会先校验配置，再保存、重启和检查监听。服务明确停止时只保存，启动后生效。服务异常或状态无法确认时暂停写入。若重启失败，`xy` 会尝试回滚。若保存过程中意外中断，下次进入会尝试恢复未确认的变更。发现配置被外部修改时会停止恢复，请先核对 `/opt/sing-box-reality/config.previous.json`。

完整卸载会删除整个 `/opt/sing-box-reality` 目录。归属标记冲突时取消卸载。识别到旧版无标记安装或额外文件时，卸载前需再次确认目录。请预先备份要保留的文件。

## 连接地址

如果有固定域名或公网 IP，可以把地址写入 `/opt/sing-box-reality/server-address`。`xy` 优先使用这个地址。未设置时复用近期探测到的公网 IPv4，探测失败时可手动替换链接中的 `YOUR_SERVER_IP`。

```sh
printf '%s\n' 'proxy.example.com' > /opt/sing-box-reality/server-address
```

## 按用户配置出口

1. 运行 `xy`，选择 `5. 配置用户出口`。查看用户及当前的受管出口。
2. 输入用户编号，例如 `1 3` 或 `1,3`。**编号留空会选择全部现有用户**，新增用户仍沿用原始路由。
3. 选择 `1` 设置或更换出口，粘贴一条 `vless://` 或 `ss://` 链接。选择 `2` 可解除选中用户的受管出口绑定，恢复原配置的路由行为。选择 `0` 或回车返回。
4. 核对选中的用户和操作，输入 `y` 后应用。链接留空或在确认时回车可取消。

不同用户可使用不同出口。完全相同的出口参数可以复用。重复设置相同出口时跳过写入和重启。未选中的用户保留各自的绑定。首次给未命名用户设置出口时会自动分配唯一用户名，原 UUID 继续有效。

出口和规则保存在 `/opt/sing-box-reality/config.json` 中。请给手工规则使用独立的出口标签，避免复用 `xy-egress-` 前缀。恢复原始路由会移除所选用户的受管绑定，实际出口仍取决于其他路由规则。

VLESS 支持 UUID、TCP/RAW、WebSocket、gRPC、HTTPUpgrade，以及无 TLS、TLS 和 REALITY。packetEncoding=packet 映射为 packetaddr（UDP 目标需为 IP）。本版内核没有等价的 XHTTP / SplitHTTP、REALITY spx、gRPC multi 和自定义 authority，实现中明确拒绝这些链接以及非 none 的 VLESS encryption。SS 支持常见 AEAD/2022 加密与标准、旧式 Base64 链接。带 SS 插件、未知参数或不支持的传输方式会提示错误。脚本在写入前调用当前 sing-box 校验配置，应用失败时尝试恢复原配置与监听。服务原本停止时只保存配置。

出口可达性取决于提供的节点。请在应用后使用选中用户的客户端实际连接确认。

## 服务管理

Debian：

```sh
systemctl status sing-box-reality
systemctl restart sing-box-reality
systemctl stop sing-box-reality
journalctl -u sing-box-reality -n 50 --no-pager
```

Alpine：

```sh
rc-service sing-box-reality status
rc-service sing-box-reality restart
rc-service sing-box-reality stop
```

## 部署说明

请在主机防火墙与云安全组放行你选择的 TCP 端口，脚本不修改防火墙。需有可访问的公网地址；NAT 主机还需端口转发。公网 IPv4 查询失败时，手动替换输出链接中的 YOUR_SERVER_IP。

配置位于 `/opt/sing-box-reality/config.json`。使用本脚本初始化的配置文件权限为 600。
