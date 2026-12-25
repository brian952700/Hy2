#!/usr/bin/env python3
# Managed by brian952700/sing-box-reality.
"""Manage named users in an installed sing-box VLESS inbound."""
import argparse
import base64
import binascii
from collections import Counter
from copy import deepcopy
from contextlib import contextmanager
import fcntl
from hashlib import sha256
from ipaddress import IPv4Address, ip_address
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
import uuid
from urllib.parse import quote, urlencode, urlsplit, unquote, parse_qsl

ROOT = Path("/opt/sing-box-reality")
CONFIG = ROOT / "config.json"
BINARY = ROOT / "sing-box"
LOCK = Path("/opt/.sing-box-reality-install.lock")
UNINSTALL_PENDING = Path("/opt/.sing-box-reality-uninstall-pending")
INSTALL_TRANSACTION = Path("/opt/.sing-box-reality-install-transaction")
XY = Path("/usr/local/bin/xy")
OWNER = "brian952700/sing-box-reality"
XY_HEADER = f"# Managed by {OWNER}.".encode()
NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,63}")
HOST_LABEL = re.compile(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?")
IP_CACHE_SECONDS = 600
SERVICE_ERRORS = (OSError, ValueError, subprocess.SubprocessError)


@contextmanager
def operation_lock(shared=False, timeout=15):
    flags = os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW
    with os.fdopen(os.open(LOCK, flags, 0o600), "rb") as lock:
        mode = fcntl.LOCK_SH if shared else fcntl.LOCK_EX
        deadline = time.monotonic() + timeout
        while True:
            try:
                fcntl.flock(lock, mode | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise ValueError("另一个 sing-box 管理操作尚未完成，请稍后重试。") from None
                time.sleep(min(0.2, remaining))
        yield


def service_manager():
    if Path("/run/openrc").is_dir():
        return "openrc"
    if Path("/run/systemd/system").is_dir():
        return "systemd"
    raise ValueError("未找到 OpenRC 或 systemd。")


def command(*args, timeout=30, check=True, quiet=False):
    return subprocess.run(
        args, check=check, stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL if quiet else None,
        stderr=subprocess.DEVNULL if quiet else None,
        timeout=timeout,
    )


def managed_pids(manager, timeout):
    if manager == "systemd":
        try:
            result = subprocess.run(
                ("systemctl", "show", "--property=MainPID", "--value", "sing-box-reality.service"),
                capture_output=True, text=True, timeout=timeout, stdin=subprocess.DEVNULL,
                check=True,
            )
            pid = result.stdout.strip()
            return [pid] if pid.isdecimal() and pid != "0" else []
        except subprocess.TimeoutExpired:
            return []

    try:
        supervisor = Path("/run/sing-box-reality.pid").read_text(encoding="ascii").strip()
        if not supervisor.isdecimal():
            return []
        children = Path(f"/proc/{supervisor}/task/{supervisor}/children")
        try:
            return children.read_text(encoding="ascii").split()
        except FileNotFoundError:
            # Custom kernels may omit the optional /proc children file.
            return openrc_children(supervisor)
    except OSError:
        return []


def openrc_children(supervisor):
    pids = []
    for process in Path("/proc").iterdir():
        if not process.name.isdecimal():
            continue
        try:
            with (process / "status").open(encoding="utf-8", errors="replace") as status:
                for line in status:
                    if line.startswith("PPid:"):
                        if line.split()[1] == supervisor:
                            pids.append(process.name)
                        break
        except OSError:
            continue
    return pids


def listener_pid(ports, pids):
    """Return the PID of sing-box if it owns a listening socket on each port."""
    sockets = {}
    for table in ("/proc/net/tcp", "/proc/net/tcp6"):
        try:
            with open(table, encoding="ascii") as source:
                next(source, None)
                for line in source:
                    fields = line.split()
                    if len(fields) < 10 or fields[3] != "0A":
                        continue
                    port = int(fields[1].rsplit(":", 1)[1], 16)
                    if port in ports:
                        sockets[f"socket:[{fields[9]}]"] = port
        except FileNotFoundError:
            continue
    if not ports.issubset(sockets.values()):
        return None

    executable = str(BINARY.resolve())
    for pid in pids:
        if not pid.isdecimal():
            continue
        process = Path("/proc") / pid
        try:
            if os.readlink(process / "exe") != executable:
                continue
            owned_ports = set()
            for descriptor in (process / "fd").iterdir():
                try:
                    target = os.readlink(descriptor)
                except OSError:
                    continue
                if target in sockets:
                    owned_ports.add(sockets[target])
        except OSError:
            continue
        if owned_ports == ports:
            return process.name
    return None


def wait_for_listener(ports, timeout=12):
    ports = {int(port) for port in ports}
    if not ports:
        raise ValueError("没有可检查的 sing-box TCP 监听端口。")
    manager = service_manager()
    deadline = time.monotonic() + timeout
    previous_pid = None
    while (remaining := deadline - time.monotonic()) > 0:
        pids = managed_pids(manager, min(2, remaining))
        pid = listener_pid(ports, pids) if pids else None
        if pid and pid == previous_pid:
            return
        previous_pid = pid
        time.sleep(max(0, min(0.35, deadline - time.monotonic())))
    port_list = ", ".join(str(port) for port in sorted(ports))
    raise ValueError(f"sing-box 未在规定时间内监听 TCP {port_list}。")


def service_state(manager):
    if manager == "openrc":
        code = command("rc-service", "sing-box-reality", "status", timeout=5, check=False, quiet=True).returncode
        return {0: "运行中", 3: "已停止", 4: "停止中", 8: "启动中", 16: "未激活",
                32: "已崩溃", 64: "失去监管"}.get(code, "状态未知")
    query = subprocess.run(
        ("systemctl", "is-active", "sing-box-reality.service"), capture_output=True, text=True,
        timeout=5, stdin=subprocess.DEVNULL,
    )
    return {"active": "运行中", "inactive": "已停止", "failed": "运行失败",
            "activating": "启动中", "deactivating": "停止中",
            "reloading": "重载中"}.get(query.stdout.strip(), "状态未知")


def checked_running(manager):
    for attempt in range(5):
        if attempt:
            time.sleep(0.25)
        state = service_state(manager)
        if state in ("运行中", "已停止"):
            return state == "运行中"
        if state not in ("启动中", "停止中", "重载中"):
            break
    check = "rc-service sing-box-reality status" if manager == "openrc" else "systemctl status sing-box-reality"
    raise ValueError(f"sing-box {state}，暂不修改配置。请执行 {check} 检查，或在菜单选择 7 重启。")


def validate_config(binary, path, progress):
    result = subprocess.run(
        (str(binary), "check", "--disable-color", "-c", str(path)), capture_output=True,
        text=True, errors="replace", stdin=subprocess.DEVNULL, timeout=15,
    )
    lines = (result.stdout + "\n" + result.stderr).splitlines()
    diagnostic = f"可在本机执行 {binary} check -c {path} 查看详情。"
    if result.returncode:
        reason = next((line for line in reversed(lines) if line.strip()), "未返回诊断信息")
        reason = re.sub(r"(?i)\b(?:vless|ss)://\S+|[a-zA-Z0-9_-]{32,}|"
                        r"(?i:\b(?:password|private_?key|short_?ids?|id)\b).*", "[已隐藏]", reason)
        reason = "".join(ch for ch in reason if ch.isprintable())[:240]
        raise ValueError(f"配置校验失败（退出码 {result.returncode}）{reason}")
    warnings = [line for line in lines if "warn" in line.lower()]
    if warnings:
        labels = set()
        for line in warnings:
            if "non-443" in line:
                labels.add("非 443 监听端口存在封锁风险")
            elif "Choosing" in line and "target" in line:
                labels.add("所选 REALITY 目标存在封锁风险")
            elif "deprecated" in line:
                labels.add("部分功能已弃用")
            else:
                labels.add("请核对 sing-box 警告")
        progress(f"! 校验通过，{len(warnings)} 条警告 · " + "，".join(sorted(labels)))
        if path == CONFIG:
            progress(diagnostic)
        else:
            progress(f"  生效后可执行 {BINARY} check -c {CONFIG} 查看详情。")


def restart_command():
    return (("rc-service", "sing-box-reality", "restart") if service_manager() == "openrc"
            else ("systemctl", "restart", "sing-box-reality"))


def restart_and_check(restart, port, progress):
    progress("正在重启 sing-box 服务并检查监听…")
    command(*restart)
    wait_for_listener([port])
    progress("✓ sing-box 服务已重启，监听端口已就绪。")


def sync_root():
    fd = os.open(ROOT, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def durable_replace(path, data):
    with tempfile.NamedTemporaryFile(dir=ROOT, prefix=".xy-", delete=False) as out:
        tmp = Path(out.name)
        try:
            out.write(data)
            out.flush()
            os.fsync(out.fileno())
        except BaseException:
            tmp.unlink(missing_ok=True)
            raise
    try:
        os.replace(tmp, path)
        sync_root()
    finally:
        tmp.unlink(missing_ok=True)


def clear_pending():
    (ROOT / ".users-pending.json").unlink()
    sync_root()


def recover_users(progress):
    """Called only while holding the exclusive installer lock."""
    pending = ROOT / ".users-pending.json"
    if not pending.exists():
        return
    backup = ROOT / "config.previous.json"
    if any(path.is_symlink() for path in (pending, backup, CONFIG)):
        raise ValueError("恢复文件不能是符号链接。")
    record = json.loads(pending.read_bytes())
    original = backup.read_bytes()
    current_hash = sha256(CONFIG.read_bytes()).hexdigest()
    if (sha256(original).hexdigest() != record["old"]
            or current_hash not in (record["old"], record["new"])):
        raise ValueError("备份或配置已被其他程序修改，已暂停恢复，请检查 config.previous.json。")
    progress("上次修改尚未确认，正在恢复原配置与服务…")
    if current_hash != record["old"]:
        durable_replace(CONFIG, original)
    command(*restart_command())
    wait_for_listener([record["port"]])
    clear_pending()
    progress("✓ 已恢复原配置和监听。")


def save(config, original, port, progress):
    if config == json.loads(original):
        return False
    data = (json.dumps(config, ensure_ascii=False, indent=2) + "\n").encode()
    with tempfile.TemporaryDirectory(prefix=".users-", dir=ROOT) as directory:
        candidate = Path(directory) / "config.json"
        candidate.write_bytes(data)
        progress("正在验证配置…")
        validate_config(BINARY, candidate, progress)
    running = checked_running(service_manager())
    if CONFIG.read_bytes() != original:
        raise ValueError("配置已在校验期间变化，请重试。")
    durable_replace(ROOT / "config.previous.json", original)
    if not running:
        durable_replace(CONFIG, data)
        progress("! 服务已停止，仅保存配置，启动后生效。")
        return True

    record = dict(old=sha256(original).hexdigest(), new=sha256(data).hexdigest(), port=port)
    durable_replace(ROOT / ".users-pending.json", json.dumps(record).encode())
    try:
        durable_replace(CONFIG, data)
        restart_and_check(restart_command(), port, progress)
    except SERVICE_ERRORS + (KeyboardInterrupt,) as original_error:
        try:
            recover_users(lambda message: None)
        except SERVICE_ERRORS + (KeyboardInterrupt,) as rollback_error:
            raise ValueError(
                f"应用配置失败（{original_error or '操作已中断'}）。"
                f"回滚未完成（{rollback_error or '操作已中断'}）。"
                f"已保留 {ROOT / 'config.previous.json'}，请排查后再次运行 xy。"
            ) from None
        raise ValueError(
            f"应用配置失败（{original_error or '操作已中断'}）。已恢复原配置和监听。"
        ) from None
    clear_pending()
    return True


def manage(action, name=None, progress=lambda message: None, expected_id=None,
           expected_config=None, selected_ids=None, outbound=None):
    os.umask(0o077)
    read_only = action in ("list", "list-links", "snapshot", "summary")
    pending = ROOT / ".users-pending.json"
    shared = read_only and not pending.exists()
    with operation_lock(shared=shared):
        if INSTALL_TRANSACTION.exists() or INSTALL_TRANSACTION.is_symlink():
            raise ValueError("上次安装或升级尚未完成，请重新运行安装脚本以恢复。")
        if UNINSTALL_PENDING.exists() or UNINSTALL_PENDING.is_symlink():
            raise ValueError("卸载尚未完成，请先通过 xy 菜单继续卸载。")
        if pending.exists():
            if shared:
                raise ValueError("上次修改尚未确认，请再次运行 xy 完成恢复。")
            recover_users(progress)
        original = CONFIG.read_bytes()
        config = json.loads(original)
        inbounds = [item for item in config["inbounds"]
                    if item.get("type") == "vless"]
        if len(inbounds) != 1:
            raise ValueError("配置必须恰好包含一个 VLESS 入站。")
        if action == "restart":
            port = inbounds[0]["listen_port"]
            validate_config(BINARY, CONFIG, progress)
            restart_and_check(restart_command(), port, progress)
            return
        clients = inbounds[0]["users"]
        if action == "summary":
            return inbounds[0]["listen_port"], len(clients)
        if action == "snapshot":
            return config, sha256(original).hexdigest()
        if action == "egress":
            if sha256(original).hexdigest() != expected_config:
                raise ValueError("配置已被其他操作修改，请重新选择用户。")
            if not apply_egress(config, inbounds[0], selected_ids, outbound):
                return "配置未变化，已跳过写入和重启。"
            save(config, original, inbounds[0]["listen_port"], progress)
            return "已恢复原始路由。" if outbound is None else "出口配置已保存。"
        if action == "list":
            return clients
        if action == 'list-links':
            return inbounds[0]

        matches = [client for client in clients if client.get("name") == name]
        if action == "remove":
            if len(matches) != 1:
                raise ValueError("找不到该用户名，或用户名重复。")
            if expected_id is not None and matches[0]['uuid'] != expected_id:
                raise ValueError('用户已变更，请重新选择。')
            if len(clients) == 1:
                raise ValueError("至少保留一名用户。")
            clients.remove(matches[0])
            remove_egress_users(config, inbounds[0], {name})
            result = f"已删除 {name}。"
        else:
            if matches:
                raise ValueError("该用户名已存在。")
            if action == "name-existing":
                unnamed = [client for client in clients if not client.get("name")]
                if len(unnamed) != 1:
                    raise ValueError("只有恰好一名未命名用户时才能使用此命令。")
                client = unnamed[0]
                client["name"] = name
            else:
                client = {"name": name, "uuid": str(uuid.uuid4()),
                          "flow": "xtls-rprx-vision"}
                clients.append(client)
            result = f'{name}\t{client["uuid"]}'
        save(config, original, inbounds[0]["listen_port"], progress)
        return result

ERRORS = SERVICE_ERRORS + (KeyError, TypeError, IndexError)
NAME_HINT = "用户名须为 1–64 位字母、数字、点、下划线或连字符，首位为字母或数字。"


def color(value, code):
    if sys.stdout.isatty() and os.environ.get("TERM") != "dumb" and not os.environ.get("NO_COLOR"):
        return f"\033[{code}m{value}\033[0m"
    return value


def display_users(users):
    names = [client.get("name") or "（未命名）" for client in users]
    width = max([8, *(len(name) + (5 if name == "（未命名）" else 0) for name in names)])
    print(color(f"{'#':>3}  {'Username':<{width}}  UUID", "36"))
    for index, (name, client) in enumerate(zip(names, users), 1):
        columns = len(name) + (5 if name == "（未命名）" else 0)
        print(f"{index:>3}  {name}{' ' * (width - columns)}  {client['uuid']}")
    print(f"\n共 {len(users)} 位用户。")


def format_server_address(value):
    try:
        address = ip_address(value)
        if address.version == 6:
            if address.scope_id is not None:
                raise ValueError("节点地址不能使用 IPv6 区域标识。")
            return f"[{address}]"
        return str(address)
    except ValueError:
        pass
    ascii_name = value.encode("idna").decode("ascii")
    labels = ascii_name.rstrip(".").split(".")
    if (len(ascii_name) <= 253 and len(labels) >= 2
            and not all(label.isdecimal() for label in labels)
            and all(HOST_LABEL.fullmatch(label) for label in labels)):
        return ascii_name.lower().rstrip(".")
    raise ValueError("节点地址必须是域名、IPv4 或 IPv6 地址。")


def server_address():
    """Resolve the node address for a connection link, with a bounded fallback."""
    try:
        configured = (ROOT / "server-address").read_text(encoding="utf-8").strip()
    except FileNotFoundError:
        pass
    except (OSError, UnicodeError):
        print("无法读取节点地址文件，尝试获取公网 IPv4。", file=sys.stderr)
    else:
        try:
            return format_server_address(configured)
        except ValueError:
            print("节点地址文件内容无效，尝试获取公网 IPv4。", file=sys.stderr)
    cache = ROOT / "server-ip.cache"
    current_install = None
    try:
        current_install = ROOT.stat()
        with cache.open(encoding="ascii") as source:
            age = time.time() - os.fstat(source.fileno()).st_mtime
            if 0 <= age < IP_CACHE_SECONDS:
                return str(IPv4Address(source.read().strip()))
    except (OSError, ValueError):
        pass
    deadline = time.monotonic() + 3
    for endpoint in ("https://api.ipify.org", "https://ifconfig.me/ip"):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        try:
            result = subprocess.run(
                ["curl", "-fsS4", "--connect-timeout", "1", "--max-time",
                 f"{min(1.4, remaining):.3f}", endpoint],
                capture_output=True, text=True, check=True, timeout=min(1.5, remaining),
            )
            address = str(IPv4Address(result.stdout.strip()))
        except (OSError, ValueError, subprocess.SubprocessError):
            continue
        try:
            with operation_lock(timeout=0):
                if current_install and os.path.samestat(current_install, ROOT.stat()):
                    with tempfile.TemporaryDirectory(prefix=".address-", dir=ROOT) as directory:
                        candidate = Path(directory) / cache.name
                        candidate.write_text(address + "\n", encoding="ascii")
                        candidate.chmod(0o600)
                        os.replace(candidate, cache)
        except (OSError, ValueError):
            pass
        return address
    return "YOUR_SERVER_IP"


def display_links(inbound, user_id=None):
    clients = inbound["users"]
    if user_id is None:
        display_users(clients)
    else:
        clients = [client for client in clients if client["uuid"] == user_id]
        if not clients:
            raise ValueError("该用户已不在当前配置中。")
    if not clients:
        return
    from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
    from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat
    tls = inbound["tls"]
    reality = tls["reality"]
    private = X25519PrivateKey.from_private_bytes(base64.urlsafe_b64decode(reality["private_key"] + "="))
    raw = private.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)
    public_key = base64.urlsafe_b64encode(raw).decode().rstrip("=")
    ids = reality["short_id"]
    sid = ids[0] if isinstance(ids, list) else ids

    server = server_address()
    if server == "YOUR_SERVER_IP":
        print(color("无法检测公网 IPv4，请将链接中的 YOUR_SERVER_IP 替换为节点地址。", "33"))

    for client in clients:
        name = client.get("name") or "未命名"
        params = {
            "encryption": "none", "security": "reality",
            "sni": tls.get("server_name") or reality["handshake"]["server"], "fp": "chrome",
            "pbk": public_key, "sid": sid,
            "type": "tcp",
        }
        if client.get("flow"):
            params["flow"] = client["flow"]
        print(color(f"\n{name}", "36"))
        print(f"vless://{quote(client['uuid'], safe='')}@{server}:{inbound['listen_port']}"
              f"?{urlencode(params)}#{quote(name, safe='')}")


def display_added_link(user_id):
    try:
        display_links(manage("list-links"), user_id)
    except ERRORS as error:
        print(color(f"用户已添加，但未能生成链接：{error}", "33"), file=sys.stderr)


def xy_is_owned():
    if XY.is_symlink() or not XY.is_file():
        return False
    with XY.open("rb") as source:
        first = source.readline(128).rstrip(b"\r\n")
        second = source.readline(128).rstrip(b"\r\n")
        if first == b"#!/usr/bin/env python3" and second == XY_HEADER:
            return True
        return False


def uninstall():
    manager = service_manager()
    if manager == "openrc":
        service = Path("/etc/init.d/sing-box-reality")
        stop = ("rc-service", "sing-box-reality", "stop")
        disable = ("rc-update", "del", "sing-box-reality", "default")
    else:
        service = Path("/etc/systemd/system/sing-box-reality.service")
        stop = ("systemctl", "stop", "sing-box-reality.service")
        disable = ("systemctl", "disable", "sing-box-reality.service")

    print(color("\n将停止 sing-box、取消开机自启，并永久删除以下内容：", "33"))
    print(f"  {service}\n  {ROOT}（含程序、配置和全部用户）\n  {XY}（若由本安装器创建）\n")
    if input("输入 UNINSTALL 确认，回车取消：").strip() != "UNINSTALL":
        print("已取消卸载。")
        return False

    os.umask(0o077)
    with operation_lock():
        if INSTALL_TRANSACTION.exists() or INSTALL_TRANSACTION.is_symlink():
            raise ValueError("上次安装或升级尚未完成，请重新运行安装脚本以恢复。")
        if ROOT.is_symlink() or service.is_symlink() or UNINSTALL_PENDING.is_symlink():
            raise ValueError("安装目录、服务文件或卸载记录异常，已取消卸载。")
        marker = ROOT / ".installer-owned"
        if marker.is_symlink() or (marker.exists() and (
                not marker.is_file() or marker.read_text(encoding="utf-8").strip() != OWNER)):
            raise ValueError("安装目录归属标记不匹配，已取消卸载。")
        if (ROOT / ".users-pending.json").exists():
            raise ValueError("用户配置尚未恢复，请先运行 xy list 处理。")
        pending = UNINSTALL_PENDING.is_file()
        if pending and UNINSTALL_PENDING.read_text(encoding="utf-8").strip() != OWNER:
            raise ValueError("卸载记录内容异常，已取消卸载。")
        if (ROOT.exists() or not pending) and not ROOT.is_dir():
            raise ValueError(f"安装目录异常：{ROOT}")
        if service.is_file():
            definition = service.read_text(encoding="utf-8").splitlines()
            if (f"command={BINARY}" not in definition
                    and not any(line.startswith(f"ExecStart={BINARY} run ") for line in definition)):
                raise ValueError(f"服务文件未指向 {BINARY}，已取消卸载。")
            known = {"sing-box", "config.json", "config.previous.json", "server-address",
                     "server-ip.cache", ".installer-owned", ".users.lock"}
            extra = sorted(repr(item.name) for item in ROOT.iterdir() if item.name not in known)
            if not marker.exists() and not pending:
                if not (xy_is_owned() and CONFIG.is_file() and BINARY.is_file()):
                    raise ValueError("无法确认旧版安装归属，已取消卸载。")
                print(color("旧版安装没有归属标记，请核对安装目录。", "33"))
            if extra:
                print(color("还将删除额外文件或目录：" + "、".join(extra), "33"))
            if (extra or not marker.exists()) and not pending:
                if input("确认清空整个目录请输入 /opt/sing-box-reality，回车取消：").strip() != str(ROOT):
                    print("已取消卸载。")
                    return False
            print(color("正在停止服务并取消开机自启…", "36"), flush=True)
            command(*stop)
            if manager == "systemd" or Path("/etc/runlevels/default/sing-box-reality").is_symlink():
                command(*disable)
            if not pending:
                with tempfile.TemporaryDirectory(prefix=".uninstall-", dir=UNINSTALL_PENDING.parent) as directory:
                    candidate = Path(directory) / UNINSTALL_PENDING.name
                    candidate.write_text(OWNER + "\n", encoding="utf-8")
                    os.replace(candidate, UNINSTALL_PENDING)
            service.unlink()
        elif service.exists() or not pending:
            raise ValueError(f"未找到安装器创建的服务文件：{service}")

        if manager == "systemd":
            command("systemctl", "daemon-reload")
        else:
            command("rc-update", "-u", "show", "default")
        if ROOT.exists():
            shutil.rmtree(ROOT)
        if xy_is_owned():
            XY.unlink()
        UNINSTALL_PENDING.unlink()

    print(color("\n✓ sing-box 已卸载。", "32"))
    return True


EGRESS_PREFIX = "xy-egress-"


def decode_base64(value):
    try:
        return base64.b64decode(value + "=" * (-len(value) % 4),
                                altchars=b"-_", validate=True).decode("utf-8")
    except (ValueError, UnicodeError, binascii.Error):
        raise ValueError("链接的 Base64 内容无效。") from None


def link_endpoint(parsed):
    try:
        port = parsed.port
        host = parsed.hostname
        if not host or port is None or not 1 <= port <= 65535:
            raise ValueError()
        host = format_server_address(host).strip("[]")
        return host, port
    except (ValueError, UnicodeError):
        raise ValueError("出口链接需要有效的服务器地址和 1–65535 端口。") from None


def parse_exit_link(link):
    if len(link) > 32768 or any(char.isspace() for char in link):
        raise ValueError("请粘贴一条完整链接，不能包含空白字符。")
    if link.startswith("ss://"):
        # SIP002 encodes only userinfo; older links encode the entire authority.
        body = link[5:].split("#", 1)[0]
        if "@" not in body.split("?", 1)[0]:
            if "?" in body:
                raise ValueError("旧式 SS 链接不能包含额外参数。")
            body = decode_base64(body)
        parsed = urlsplit("ss://" + body)
        if parsed.query or parsed.path not in ("", "/"):
            raise ValueError("暂不支持带插件或其他参数的 SS 链接。")
        host, port = link_endpoint(parsed)
        authority = parsed.netloc.rsplit("@", 1)
        if len(authority) != 2:
            raise ValueError("SS 链接缺少认证信息。")
        auth = unquote(authority[0])
        if ":" not in auth:
            auth = decode_base64(auth)
        method, separator, password = auth.partition(":")
        if not separator or not password:
            raise ValueError("SS 链接缺少加密方式或密码。")
        methods = {"aes-128-gcm", "aes-256-gcm", "chacha20-ietf-poly1305",
                   "chacha20-poly1305", "xchacha20-ietf-poly1305",
                   "2022-blake3-aes-128-gcm", "2022-blake3-aes-256-gcm",
                   "2022-blake3-chacha20-poly1305"}
        if method not in methods:
            raise ValueError("此 SS 加密方式暂不支持。")
        if method == "chacha20-poly1305":
            method = "chacha20-ietf-poly1305"
        return {"type": "shadowsocks", "server": host, "server_port": port,
                "method": method, "password": password}

    if not link.startswith("vless://"):
        raise ValueError("仅支持 vless:// 或 ss:// 出口链接。")
    parsed = urlsplit(link)
    host, port = link_endpoint(parsed)
    if parsed.password is not None or parsed.path not in ("", "/"):
        raise ValueError("VLESS 链接格式无效。")
    try:
        user_id = str(uuid.UUID(unquote(parsed.username or "")))
    except ValueError:
        raise ValueError("VLESS 链接需要有效的 UUID。") from None
    query = {}
    for key, value in parse_qsl(parsed.query, keep_blank_values=True):
        if key in query:
            raise ValueError(f"链接参数重复：{key}")
        query[key] = value
    allowed = {"encryption", "flow", "security", "type", "sni", "serverName",
               "fp", "pbk", "sid", "spx", "alpn", "path", "host", "serviceName",
               "mode", "authority", "headerType", "packetEncoding", "extra"}
    unknown = set(query) - allowed
    if unknown:
        raise ValueError("暂不支持以下链接参数：" + ", ".join(sorted(unknown)))
    network = query.get("type", "tcp") or "tcp"
    network = {"raw": "tcp", "splithttp": "xhttp"}.get(network, network)
    if network not in {"tcp", "ws", "grpc", "xhttp", "httpupgrade"}:
        raise ValueError("暂不支持该 VLESS 传输方式。")
    security = query.get("security", "none") or "none"
    if security not in {"none", "tls", "reality"}:
        raise ValueError("暂不支持该 VLESS 安全协议。")
    if query.get("headerType", "none") != "none":
        raise ValueError("暂不支持 TCP 头部伪装。")
    transport_parameters = {
        "path": {"ws", "xhttp", "httpupgrade"},
        "host": {"ws", "xhttp", "httpupgrade"},
        "serviceName": {"grpc"}, "authority": {"grpc"},
        "mode": {"grpc", "xhttp"}, "extra": {"xhttp"},
    }
    for key, networks in transport_parameters.items():
        if query.get(key) and network not in networks:
            raise ValueError(f"链接参数 {key} 不适用于 {network} 传输。")
    if security != "reality" and any(query.get(key) for key in ("pbk", "sid", "spx")):
        raise ValueError("链接含 REALITY 参数，请检查 security。")
    if network == "xhttp" or query.get("spx") or query.get("authority") or query.get("mode", "gun") != "gun":
        raise ValueError("本版 sing-box 不支持 XHTTP、spx、gRPC authority 或非 gun 模式。")
    if query.get("encryption") not in (None, "", "none"):
        raise ValueError("此版本仅支持 encryption=none。")
    if security == "none" and any(query.get(k) for k in ("sni", "serverName", "fp", "alpn")):
        raise ValueError("未启用 TLS，不能使用 TLS 参数。")
    if query.get("sni") and query.get("serverName") and query["sni"] != query["serverName"]:
        raise ValueError("SNI 参数冲突。")
    out = {"type": "vless", "server": host, "server_port": port, "uuid": user_id}
    if query.get("flow"):
        if query["flow"] != "xtls-rprx-vision" or network != "tcp" or security == "none":
            raise ValueError("Vision flow 需要 TCP 配合 TLS 或 REALITY。")
        out["flow"] = query["flow"]
    if query.get("packetEncoding"):
        if query["packetEncoding"] not in {"xudp", "packet"}:
            raise ValueError("不支持该 packetEncoding。")
        out["packet_encoding"] = "packetaddr" if query["packetEncoding"] == "packet" else "xudp"
    if security != "none":
        tls = out["tls"] = {"enabled": True, "server_name": query.get("sni") or query.get("serverName") or host,
                            "utls": {"enabled": True, "fingerprint": query.get("fp") or "chrome"}}
        if query.get("alpn"):
            tls["alpn"] = query["alpn"].split(",")
        if security == "reality":
            sid = query.get("sid", "")
            if network not in {"tcp", "grpc"} or not re.fullmatch(r"[A-Za-z0-9_-]{43}", query.get("pbk", "")):
                raise ValueError("REALITY 需要有效公钥及 TCP 或 gRPC。")
            if not re.fullmatch(r"(?:[0-9a-fA-F]{2}){0,8}", sid):
                raise ValueError("REALITY shortId 格式无效。")
            tls["reality"] = {"enabled": True, "public_key": query["pbk"], "short_id": sid}
    if network in ("ws", "httpupgrade"):
        transport = out["transport"] = {"type": network, "path": query.get("path") or "/"}
        if query.get("host"):
            if network == "ws":
                transport["headers"] = {"Host": query["host"]}
            else:
                transport["host"] = query["host"]
    if network == "grpc":
        out["transport"] = {"type": "grpc", "service_name": query.get("serviceName", "")}
    return out


def managed_rule(rule, inbound):
    # Preserve custom rules even when they refer to an xy-created outbound.
    return (bool(inbound.get("tag"))
            and set(rule) == {"action", "inbound", "auth_user", "outbound"}
            and rule.get("action") == "route"
            and rule.get("inbound") == [inbound["tag"]]
            and isinstance(rule.get("auth_user"), list) and bool(rule["auth_user"])
            and all(isinstance(name, str) and name for name in rule["auth_user"])
            and re.fullmatch(EGRESS_PREFIX + r"[0-9a-f]{32}", rule.get("outbound") or ""))


def egress_index(config, inbound):
    index = {}
    for rule in config.get("route", {}).get("rules", []):
        if managed_rule(rule, inbound):
            for name in rule["auth_user"]:
                index.setdefault(name, rule["outbound"])
    return index


def remove_egress_users(config, inbound, names, keep=None):
    if not names:
        return False
    rules = config.get("route", {}).get("rules", [])
    removed = set()
    retained = []
    for rule in rules:
        if managed_rule(rule, inbound) and not names.isdisjoint(rule["auth_user"]):
            removed.add(rule["outbound"])
            rule["auth_user"] = [name for name in rule["auth_user"] if name not in names]
            if not rule["auth_user"]:
                continue
        retained.append(rule)
    if not removed:
        return False
    config["route"]["rules"] = retained
    # Preserve the default and any external references.
    outbounds = config.get("outbounds", [])
    referenced = set()

    def collect(value):
        if isinstance(value, dict):
            for child in value.values():
                collect(child)
        elif isinstance(value, list):
            for child in value:
                collect(child)
        elif isinstance(value, str) and value in removed:
            referenced.add(value)

    for key, value in config.items():
        if key != "outbounds":
            collect(value)
    for item in outbounds:
        collect({key: value for key, value in item.items() if key != "tag"})
    if outbounds:
        config["outbounds"] = [
            item for i, item in enumerate(outbounds)
            if not i or item.get("tag") not in removed or item.get("tag") == keep
            or item.get("tag") in referenced or item.get("type") not in {"vless", "shadowsocks"}
        ]
    return True


def apply_egress(config, inbound, selected_ids, outbound):
    if not config.get("outbounds"):
        raise ValueError("原配置缺少默认出口，请先检查 outbounds。")
    clients = inbound["users"]
    selected_ids = set(selected_ids)
    selected = [client for client in clients if client["uuid"] in selected_ids]
    if not selected or len(selected) != len(selected_ids):
        raise ValueError("选中的用户已变更，请重新选择。")
    if inbound.get("tag") and sum(item.get("tag") == inbound["tag"]
                                  for item in config["inbounds"]) != 1:
        raise ValueError("入站 tag 重复，无法按用户配置出口。")
    counts = Counter(client.get("name") for entry in config["inbounds"]
                     for client in entry.get("users", []))
    names = []
    for client in selected:
        name = client.get("name")
        if name and counts[name] != 1:
            raise ValueError("用户名重复，请先调整配置中的 name。")
        if not name:
            if outbound is None:
                continue
            name = "user-" + str(uuid.uuid4())
            client["name"] = name
        names.append(name)
    if outbound is None:
        return remove_egress_users(config, inbound, set(names))
    if not inbound.get("tag"):
        inbound["tag"] = "xy-inbound-" + uuid.uuid4().hex

    index = egress_index(config, inbound)
    managed = set(index.values())
    identical = {
        item["tag"] for item in config["outbounds"][1:]
        if item.get("tag") in managed
        and {k: v for k, v in item.items() if k != "tag"} == outbound
    }
    changed = [name for name in names if index.get(name) not in identical]
    if not changed:
        return False
    target = min(identical) if identical else EGRESS_PREFIX + uuid.uuid4().hex
    remove_egress_users(config, inbound, set(changed), keep=target)
    if not identical:
        config["outbounds"].append(dict(deepcopy(outbound), tag=target))
    rules = config.setdefault("route", {}).setdefault("rules", [])
    if rules and managed_rule(rules[0], inbound) and rules[0]["outbound"] == target:
        rules[0]["auth_user"].extend(changed)
    else:
        rules.insert(0, {"action": "route", "inbound": [inbound["tag"]],
                         "auth_user": changed, "outbound": target})
    return True


def describe_egress(outbound):
    address = outbound["server"]
    if ":" in address:
        address = f"[{address}]"
    protocol = "SS" if outbound["type"] == "shadowsocks" else "VLESS"
    return f"{protocol} · {address}:{outbound['server_port']}"


def configure_egress():
    config, revision = manage("snapshot")
    inbound = next(item for item in config["inbounds"] if item.get("type") == "vless")
    users = inbound["users"]
    print(color("\n── 为用户配置出口 ──\n", "36"))
    exits = {item.get("tag"): item for item in config.get("outbounds", [])}
    bindings = egress_index(config, inbound)
    width = min(22, max([10] + [len(user.get("name") or "") for user in users]))
    print(color("  编号  用户名" + " " * (width - 6) + "  当前出口", "36"))
    for index, user in enumerate(users, 1):
        tag = bindings.get(user.get("name"))
        desc = "原配置"
        if tag:
            desc = describe_egress(exits[tag]) if tag in exits else "出口缺失"
        name = user.get("name") or "未命名"
        spaces = max(0, width - (len(name) if name.isascii() else len(name) * 2))
        print(f"  {index:>4}  {name}{' ' * spaces}  {desc}")
    print(f"\n  共 {len(users)} 位用户。")
    if not users:
        print("当前没有可配置出口的用户。")
        return
    selected = input("\n  › 用户编号（空格或逗号分隔，回车选择全部当前用户）：").strip()
    choices = {str(index): user for index, user in enumerate(users, 1)}
    numbers = set(re.split(r"[\s,，]+", selected)) if selected else set(choices)
    if not numbers.issubset(choices):
        raise ValueError("用户编号无效。")
    selected_users = [user for index, user in choices.items() if index in numbers]
    print("\n  1. 设置或更换出口\n  2. 恢复原始路由\n  0. 返回")
    action = input("\n  › 请选择 [0–2]，回车返回：").strip()
    if action in ("0", ""):
        return
    if action == "1":
        link = input("  › 粘贴 vless:// 或 ss:// 出口链接，回车取消：").strip()
        if not link:
            return
        outbound = parse_exit_link(link)
        print(f"\n  出口  {describe_egress(outbound)}")
    elif action == "2":
        outbound = None
        print("\n  恢复原始路由，仅解除所选用户的 xy 出口绑定。")
    else:
        raise ValueError("请选择 0、1 或 2。")
    if len(selected_users) == len(users):
        print(f"  范围  全部当前用户（共 {len(users)} 人）")
    unnamed = "未命名（将自动命名）" if outbound is not None else "未命名"
    print("  用户  " + ", ".join(user.get("name") or unnamed for user in selected_users))
    if len(selected_users) < len(users):
        print("  未选中的用户保留现有规则。")
    if input("\n确认应用？输入 y 确认，回车取消：").strip().lower() != "y":
        print("已取消。")
        return
    message = manage("egress", expected_config=revision,
                     selected_ids=[user["uuid"] for user in selected_users], outbound=outbound,
                     progress=show_progress)
    print(color("\n✓ " + message, "32"))


def show_progress(text):
    code = "33" if text.startswith("!") else "32" if text.startswith("✓") else "36"
    print(color("  " + text, code), flush=True)


def menu_header():
    print(color("\n  ── sing-box · 管理中心 ──────────────────", "36"))
    try:
        port, count = manage("summary", progress=show_progress)
        manager = service_manager()
        state = service_state(manager)
        if manager == "openrc":
            boot = "已启用" if Path("/etc/runlevels/default/sing-box-reality").is_symlink() else "已关闭"
        else:
            code = command("systemctl", "is-enabled", "--quiet", "sing-box-reality.service",
                           timeout=3, check=False, quiet=True).returncode
            boot = {0: "已启用", 1: "已关闭"}.get(code, "未知")
        status = color("● " + state, "32" if state == "运行中" else "33")
        print(f"\n  服务状态    {status}    开机自启  {boot}")
        print(f"  监听端口    {port}/TCP    用户数量  {count}")
    except ERRORS as error:
        print(color(f"\n  ! {error}", "33"))
    print(color("\n  ── 用户管理 ──", "36"))
    print("    1. 查看所有用户及链接\n    2. 新增用户\n    3. 给原有用户命名\n    4. 删除用户")
    print(color("\n  ── 出口管理 ──", "36"))
    print("    5. 配置用户出口")
    print(color("\n  ── 服务管理 ──", "36"))
    print("    7. 重启 sing-box 服务")
    print(color("    6. 完整卸载 sing-box", "31"))
    print("\n    0. 退出\n")


def menu():
    actions = {"2": "add", "3": "name-existing", "4": "remove"}
    while True:
        try:
            menu_header()
            choice = input("  › 请选择 [0–7]：").strip()
            if choice == "0":
                return
            if choice == "7":
                manage("restart", progress=show_progress)
                print()
                continue
            if choice == "6":
                if uninstall():
                    return
                continue
            if choice == "5":
                configure_egress()
                continue
            if choice == "1":
                display_links(manage("list-links"))
                continue
            if choice not in actions:
                print(color("请输入 0–7。", "33"))
                continue

            expected_id = None
            if choice == "4":
                users = [client for client in manage("list") if client.get("name")]
                if not users:
                    print(color("没有可按名称删除的用户。", "33"))
                    continue
                display_users(users)
                selected = input("输入用户编号，回车取消：").strip()
                if not selected:
                    continue
                choices = {str(i): client for i, client in enumerate(users, 1)}
                if selected not in choices:
                    print(color("编号无效。", "33"))
                    continue
                client = choices[selected]
                name, expected_id = client["name"], client["uuid"]
                if input(f"确认删除 {name}？输入 y 确认，回车取消：").strip().lower() != "y":
                    continue
            else:
                while True:
                    name = input("输入用户名，回车取消：").strip()
                    if not name or NAME.fullmatch(name):
                        break
                    print(color(NAME_HINT, "33"))
                if not name:
                    continue

            result = manage(actions[choice], name, show_progress, expected_id)
            if choice == "4":
                print(color(result, "32"))
            else:
                user, user_id = result.split("\t", 1)
                print(color(f"\n✓ 已保存用户 {user}", "32"))
                print(f"UUID  {user_id}")
                if choice == "2":
                    display_added_link(user_id)
        except (EOFError, KeyboardInterrupt):
            print()
            return
        except ERRORS as error:
            print(color(f"错误：{error}", "31"))


def main():
    parser = argparse.ArgumentParser(description="管理 sing-box VLESS 用户")
    parser.add_argument("--version", action="version", version="xy 2.0.0")
    parser.add_argument("action", nargs="?", choices=("list", "add", "remove", "name-existing"))
    parser.add_argument("name", nargs="?")
    args = parser.parse_args()
    if os.geteuid() != 0:
        parser.error("请用 root 执行。")
    os.umask(0o077)
    if args.action is None:
        if not sys.stdin.isatty():
            parser.error("菜单需要交互终端。可指定 list、add、remove 或 name-existing。")
        menu()
        return
    if args.action == "list":
        if args.name:
            parser.error("list 不需要用户名。")
    elif not NAME.fullmatch(args.name or ""):
        parser.error(NAME_HINT)
    try:
        if args.action == "list":
            display_links(manage("list-links", progress=lambda msg: print(msg, file=sys.stderr)))
            return
        result = manage(args.action, args.name, progress=lambda message: print(message, file=sys.stderr, flush=True))
        print(result)
        if args.action == "add":
            display_added_link(result.split("\t", 1)[1])
    except ERRORS as error:
        parser.exit(1, f"错误：{error}\n")


if __name__ == "__main__":
    main()
