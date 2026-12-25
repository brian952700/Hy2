#!/bin/sh
# Alpine Linux (OpenRC) / Debian 12+ (systemd)
# root 执行: sh install-fixed.sh
# 首次安装在本机生成独立凭据。
set -eu
umask 077
NO_COLOR_VALUE=${NO_COLOR-}
TERM_VALUE=${TERM:-dumb}
C_BLUE='' C_GREEN='' C_YELLOW='' C_RED='' C_RESET=''
if [ -z "$NO_COLOR_VALUE" ] && [ "$TERM_VALUE" != dumb ] && { test -t 1 || test -t 2; }; then
  C_BLUE=$(printf '\033[36m'); C_GREEN=$(printf '\033[32m')
  C_YELLOW=$(printf '\033[33m'); C_RED=$(printf '\033[31m'); C_RESET=$(printf '\033[0m')
fi
section() { printf '\n%s── %s ──%s\n\n' "$C_BLUE" "$*" "$C_RESET"; }
ok() { printf '  %s✓%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
fail() { printf '\n  %s✗%s %s\n\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }
run_quiet() {
  TASK_LABEL=$1; shift
  TASK_TIMER=
  if [ -t 1 ] && [ "$TERM_VALUE" != dumb ]; then
    printf '  %s…%s 正在%s' "$C_BLUE" "$C_RESET" "$TASK_LABEL"
    (
      elapsed=0
      while sleep 1; do
        elapsed=$((elapsed + 1))
        printf '\r  正在%s，已等待 %s 秒' "$TASK_LABEL" "$elapsed"
      done
    ) &
    TASK_TIMER=$!
  else
    printf '  正在%s…\n' "$TASK_LABEL"
  fi
  task_status=0
  "$@" </dev/null >"$STAGE/task.log" 2>&1 || task_status=$?
  stop_task_timer
  if [ "$task_status" -eq 0 ]; then
    ok "$TASK_LABEL"
  else
    printf '\n%s执行失败：%s%s\n' "$C_RED" "$TASK_LABEL" "$C_RESET" >&2
    cat "$STAGE/task.log" >&2
    fail '安装未完成，请根据以上日志排查后重试。'
  fi
}

stop_task_timer() {
  if [ -n "${TASK_TIMER-}" ]; then
    kill "$TASK_TIMER" 2>/dev/null || :
    wait "$TASK_TIMER" 2>/dev/null || :
    TASK_TIMER=
    printf '\r\033[K'
  fi
}

download_core() {
  if [ -t 2 ] && [ "$TERM_VALUE" != dumb ]; then
    printf '  正在下载 sing-box %s（临时网络错误会自动重试）\n' "$SB_VERSION" >&2
    curl -fL --progress-bar --retry 2 --retry-max-time 120 --connect-timeout 10 \
      --max-time 90 "$SB_URL" -o "$STAGE/core.tar.gz" ||
      fail '下载 sing-box 失败，请检查网络后重试。'
    ok "下载 sing-box $SB_VERSION"
  else
    run_quiet "下载 sing-box $SB_VERSION" curl -fsSL --retry 2 --retry-max-time 120 \
      --connect-timeout 10 --max-time 90 "$SB_URL" -o "$STAGE/core.tar.gz"
  fi
}

ask_port() {
  section "安装配置"
  printf "  请输入 10000–65535 的整数端口，不能为空。\n\n"
  # 从终端读取，避免 curl | sh 时把脚本内容当作输入。
  PORT=
  if [ -r /dev/tty ] && [ -w /dev/tty ] && ( : </dev/tty ) 2>/dev/null; then
    while :; do
      printf '  %s› 监听端口：%s' "$C_BLUE" "$C_RESET" > /dev/tty
      if ! IFS= read -r INPUT_PORT < /dev/tty; then
        fail '无法读取端口，请在交互式终端中重新执行。'
      fi
      case "$INPUT_PORT" in
        *[!0-9]*|'') printf '\n  %s!%s 端口必须是整数，不能为空，请重新输入。\n\n' "$C_YELLOW" "$C_RESET" > /dev/tty; continue ;;
      esac
      # 去除前导零，避免 JSON 数字不合法或被解释为八进制。
      INPUT_PORT=$(printf '%s' "$INPUT_PORT" | sed 's/^0*//')
      if [ -n "$INPUT_PORT" ] && [ "${#INPUT_PORT}" -le 5 ] && [ "$INPUT_PORT" -ge 10000 ] && [ "$INPUT_PORT" -le 65535 ]; then
        PORT=$INPUT_PORT
        break
      fi
      printf '\n  %s!%s 端口必须在 10000–65535 之间，请重新输入。\n\n' "$C_YELLOW" "$C_RESET" > /dev/tty
    done
  else
    fail '未检测到交互式终端，必须在终端中输入端口后才能安装。'
  fi
}

ask_reality_target() {
  while :; do
    printf '  %s› REALITY 目标域名 [addons.mozilla.org]：%s' "$C_BLUE" "$C_RESET" > /dev/tty
    if ! IFS= read -r DOMAIN < /dev/tty; then
      fail '无法读取 REALITY 目标域名，请在交互式终端中重新执行。'
    fi
    DOMAIN=${DOMAIN:-addons.mozilla.org}
    if [ "${#DOMAIN}" -le 253 ] && printf '%s\n' "$DOMAIN" |
        LC_ALL=C grep -Eq '^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$'; then
      DOMAIN=$(printf '%s' "$DOMAIN" | LC_ALL=C tr '[:upper:]' '[:lower:]')
      return
    fi
    printf '  %s!%s 请输入有效域名，回车使用默认值。\n' "$C_YELLOW" "$C_RESET" > /dev/tty
  done
}

make_initial_config() {
  python3 - "$PORT" "$DOMAIN" > "$STAGE/config.json" <<'INITIAL_CONFIG' || fail '无法生成初始配置。'
import base64
import json
import secrets
import sys
import uuid
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
from cryptography.hazmat.primitives.serialization import Encoding, PrivateFormat, NoEncryption

private = X25519PrivateKey.generate().private_bytes(Encoding.Raw, PrivateFormat.Raw, NoEncryption())
print(json.dumps({
  "log": {"level": "warn"},
  "inbounds": [{
    "type": "vless", "tag": "reality-in", "listen": "::", "listen_port": int(sys.argv[1]),
    "users": [{"uuid": str(uuid.uuid4()), "name": "admin", "flow": "xtls-rprx-vision"}],
    "tls": {"enabled": True, "server_name": sys.argv[2], "reality": {
      "enabled": True, "handshake": {"server": sys.argv[2], "server_port": 443},
      "private_key": base64.urlsafe_b64encode(private).decode().rstrip("="), "short_id": [secrets.token_hex(8)]
    }}
  }],
  "outbounds": [{"type": "direct", "tag": "direct"}],
  "route": {"final": "direct", "rules": []}
}, indent=2))
INITIAL_CONFIG
}

write_service() {
  if [ "$SERVICE_MANAGER" = systemd ]; then
    cat > "$STAGE/service" << 'UNIT'
[Unit]
Description=sing-box VLESS REALITY Service
Wants=network-online.target
After=network-online.target

[Service]
Type=exec
ExecStart=/opt/sing-box-reality/sing-box run -c /opt/sing-box-reality/config.json
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
UNIT
  else
    cat > "$STAGE/service" << 'RC'
#!/sbin/openrc-run
name=sing-box-reality
description="sing-box VLESS REALITY Service"
supervisor=supervise-daemon
command=/opt/sing-box-reality/sing-box
command_args="run -c /opt/sing-box-reality/config.json"
pidfile=/run/sing-box-reality.pid
respawn_delay=2
respawn_max=5
respawn_period=60
depend() {
    need net
}
RC
  fi
}

ensure_dependencies() {
  missing=
  if [ "$SERVICE_MANAGER" = openrc ]; then
    for package in ca-certificates curl tar gzip python3 py3-cryptography; do
      if ! apk info -e "$package" >/dev/null 2>&1; then
        missing="$missing $package"
      fi
    done
    if [ -n "$missing" ]; then
      # Packages come from the fixed list above.
      # shellcheck disable=SC2086
      run_quiet '安装缺少的依赖' apk add --no-cache $missing
    fi
  else
    for package in ca-certificates curl tar gzip python3 python3-cryptography; do
      if [ "$(dpkg-query -W -f '${Status}' "$package" 2>/dev/null || true)" != 'install ok installed' ]; then
        missing="$missing $package"
      fi
    done
    if [ -n "$missing" ]; then
      run_quiet '更新软件源索引' apt-get update
      # shellcheck disable=SC2086
      run_quiet '安装缺少的依赖' env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends $missing
    fi
  fi
  if [ -z "$missing" ]; then
    ok '所需依赖已齐全'
  fi
}

deploy() {
  SB_INSTALL_VERSION="$SB_VERSION" python3 - "$STAGE" "$SERVICE_MANAGER" "$1" "$BINARY_SHA256" "$XY_SHA256" <<'PY'
from contextlib import contextmanager
import filecmp
from hashlib import sha256
import fcntl
import json
import os
from pathlib import Path
import re
import runpy
import shutil
import signal
import subprocess
import sys
import tempfile
import time

stage = Path(sys.argv[1])
systemd = sys.argv[2] == "systemd"
root = Path("/opt/sing-box-reality")
service = Path("/etc/systemd/system/sing-box-reality.service" if systemd else "/etc/init.d/sing-box-reality")
binary = root / "sing-box"
config = root / "config.json"
xy = Path("/usr/local/bin/xy")
owned = root / ".installer-owned"
owner = "brian952700/sing-box-reality"
transaction = root.parent / ".sing-box-reality-install-transaction"
journal = transaction / "journal.json"
uninstall_pending = root.parent / ".sing-box-reality-uninstall-pending"
paths = {"binary": binary, "config": config, "service": service, "xy": xy, "owned": owned}
recover_only = sys.argv[3] == "recover"
binary_hash, xy_hash = sys.argv[4:6]
manager = None if recover_only else runpy.run_path(str(stage / "xy"))
lock_wait = 30


@contextmanager
def locked(path):
    fd = os.open(path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "r+b") as lock:
        deadline = time.monotonic() + lock_wait
        waiting = False
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if not waiting:
                    print("  正在等待其他 sing-box 管理操作完成…", flush=True)
                    waiting = True
                if time.monotonic() >= deadline:
                    raise RuntimeError("另一项 sing-box 管理操作正在执行，请稍后重试。") from None
                time.sleep(0.1)
        yield


def command(*args, check=True, capture=False, timeout=45):
    return subprocess.run(
        args, check=check, capture_output=capture, text=True, stdin=subprocess.DEVNULL,
        timeout=timeout,
    )


def active(*, restoring=False):
    if not restoring and manager and service.exists():
        return manager["checked_running"]("systemd" if systemd else "openrc")
    args = ("systemctl", "is-active", "sing-box-reality.service") if systemd else ("rc-service", "sing-box-reality", "status")
    result = command(*args, check=False, capture=True, timeout=5)
    if systemd and result.stdout.strip() in {"activating", "deactivating", "reloading"}:
        raise RuntimeError("sing-box 服务正在切换状态，请稍后重试。")
    if not systemd and service.exists() and result.returncode not in {0, 3, 16, 32, 64}:
        raise RuntimeError("OpenRC 状态不明确，请检查 rc-service sing-box-reality status 后重试。")
    if systemd and result.returncode not in {0, 3, 4}:
        raise RuntimeError(result.stderr.strip() or "无法查询 sing-box 服务状态。")
    return result.returncode == 0


def boot_enabled():
    if systemd:
        result = command("systemctl", "is-enabled", "sing-box-reality.service", check=False, capture=True, timeout=5)
        state = result.stdout.strip()
        if state not in {"enabled", "enabled-runtime", "static", "indirect", "disabled", "not-found", ""}:
            raise RuntimeError(f"sing-box 自启状态无法安全调整：{state}")
        if not state and service.exists():
            raise RuntimeError(result.stderr.strip() or "无法查询 sing-box 自启状态。")
        return state == "enabled"
    return Path("/etc/runlevels/default/sing-box-reality").is_symlink()


def set_boot(enable):
    if systemd:
        command("systemctl", "enable" if enable else "disable", "sing-box-reality.service")
    else:
        command("rc-update", "add" if enable else "del", "sing-box-reality", "default")
        command("rc-update", "-u", "show", "default")


def service_action(action):
    if systemd:
        command("systemctl", action, "sing-box-reality.service")
    else:
        command("rc-service", "sing-box-reality", action)


def reload_service():
    if systemd:
        command("systemctl", "daemon-reload")
    else:
        command("rc-update", "-u", "show", "default")


def sync_dir(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def place(source, target, mode=None):
    target.parent.mkdir(parents=True, exist_ok=True, mode=0o755)
    fd, name = tempfile.mkstemp(prefix=f".{target.name}.", dir=target.parent)
    tmp = Path(name)
    try:
        os.close(fd)
        shutil.copy2(source, tmp)
        if mode is not None:
            tmp.chmod(mode)
        with tmp.open("rb") as file:
            os.fsync(file.fileno())
        os.replace(tmp, target)
        sync_dir(target.parent)
    finally:
        tmp.unlink(missing_ok=True)


def remove(path):
    if path.exists() or path.is_symlink():
        path.unlink()
        sync_dir(path.parent)


def clear_journal():
    # Once the journal disappears, any remaining copies can be deleted on the next run.
    remove(journal)
    try:
        shutil.rmtree(transaction)
        sync_dir(transaction.parent)
    except OSError as error:
        print(f"清理事务备份失败：{error}。下次安装时会重试清理。", file=sys.stderr)


def restore():
    saved = json.loads(journal.read_text(encoding="utf-8"))
    # A timed-out service command can still have work queued in the service manager.
    if saved["service_changed"]:
        if systemd:
            command("systemctl", "stop", "sing-box-reality.service", check=False)
            if active(restoring=True):
                raise RuntimeError("回滚前无法停止 sing-box 服务。")
        elif service.exists() and active(restoring=True):
            service_action("stop")
    if saved["boot_change"] and service.exists() and boot_enabled() != saved["enabled"]:
        set_boot(saved["enabled"])
    for key, existed in saved["files"].items():
        if existed:
            place(transaction / key, paths[key])
        else:
            remove(paths[key])
    if saved["service_changed"]:
        reload_service()
        if saved["active"]:
            service_action("start")
            wait_for_service(saved["port"])
    if not saved["had_root"] and root.is_dir():
        # Leave any files added by the administrator or another tool untouched.
        if not any(root.iterdir()):
            root.rmdir()
            sync_dir(root.parent)
    clear_journal()


def inbound_port(path):
    data = json.loads(path.read_text(encoding="utf-8"))
    inbounds = [entry for entry in data["inbounds"] if entry.get("type") == "vless"]
    if len(inbounds) != 1:
        raise ValueError("用户管理需要恰好一个 VLESS 入站。")
    port = inbounds[0].get("listen_port")
    if type(port) is not int or not 1 <= port <= 65535:
        raise ValueError("VLESS 入站需要使用单一 TCP 端口。")
    return port


def refuse_downgrade():
    pinned = os.environ.get("SB_INSTALL_VERSION")
    if not pinned:
        return
    try:
        result = command(str(binary), "version", check=False, capture=True, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return
    installed = re.match(r"sing-box version v?([0-9]+)\.([0-9]+)\.([0-9]+)(?:\s|$)", result.stdout)
    if result.returncode == 0 and installed:
        existing_version = tuple(map(int, installed.groups()))
        pinned_version = tuple(map(int, pinned.removeprefix("v").split(".")))
        if existing_version > pinned_version:
            display = ".".join(installed.groups())
            raise ValueError(f"当前 sing-box {display} 高于安装器版本 {pinned}，已停止以避免降级。")


def digest(path):
    result = sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            result.update(block)
    return result.hexdigest()


def wait_for_service(port):
    checker = manager
    if not checker and xy.is_file() and not xy.is_symlink() and digest(xy) == xy_hash:
        checker = runpy.run_path(str(xy))
    if checker:
        checker["wait_for_listener"]([port], timeout=12)
    else:
        # Offline recovery can predate xy. Verify the restored service and
        # wait for the TCP listener without importing unverified local code.
        deadline = time.monotonic() + 12
        while time.monotonic() < deadline:
            for table in (Path("/proc/net/tcp"), Path("/proc/net/tcp6")):
                if not table.is_file():
                    continue
                with table.open(encoding="ascii") as source:
                    if any(len(row) > 3 and row[3] == "0A" and row[1].endswith(f":{port:04X}")
                           for row in map(str.split, source)):
                        break
            else:
                time.sleep(0.25)
                continue
            break
        else:
            raise RuntimeError(f"恢复后未检测到 TCP {port} 监听。")
    if not active(restoring=recover_only):
        raise RuntimeError("检测到监听后，sing-box 服务仍未保持运行。")


def abort_signal(signum, frame):
    raise InterruptedError(f"收到信号 {signum}，安装已中断。")


def prepare_journal(changes, *, port, service_changed, was_active, was_enabled, boot_change):
    transaction.mkdir(mode=0o700)
    originals = {}
    for key, (target, _, _) in changes.items():
        originals[key] = target.exists()
        if originals[key]:
            place(target, transaction / key)
    data = dict(
        files=originals, port=port, service_changed=service_changed,
        active=was_active, enabled=was_enabled, boot_change=boot_change, had_root=root.exists(),
    )
    staged_journal = stage / "journal.json"
    staged_journal.write_text(json.dumps(data), encoding="utf-8")
    place(staged_journal, journal, 0o600)
    sync_dir(transaction.parent)


def update():
    if uninstall_pending.exists() or uninstall_pending.is_symlink():
        if (uninstall_pending.is_symlink() or not uninstall_pending.is_file()
                or uninstall_pending.read_text(encoding="utf-8").strip() != owner
                or any(path.exists() or path.is_symlink() for path in (root, service, xy))):
            raise RuntimeError("发现未完成的卸载。请先用 xy 继续卸载，再运行安装脚本。")
        # Uninstall can be interrupted after removing xy, before clearing its record.
        remove(uninstall_pending)
    if root.is_symlink() or (root.exists() and not root.is_dir()):
        raise RuntimeError("sing-box 安装目录不是预期的目录。")
    if transaction.is_symlink():
        raise RuntimeError("sing-box 事务目录不能是符号链接。")
    if transaction.exists():
        if journal.exists():
            print("检测到未完成的安装事务，正在恢复原状态…", flush=True)
            restore()
        else:
            shutil.rmtree(transaction)
            sync_dir(transaction.parent)

    if recover_only and not (root / ".users-pending.json").exists():
        return

    for target in paths.values():
        if target.is_symlink() or (target.exists() and not target.is_file()):
            raise RuntimeError(f"安装路径不是普通文件：{target}")
    if service.exists():
        definition = service.read_text(encoding="utf-8")
        expected = f"ExecStart={binary} run " if systemd else f"command={binary}\n"
        if expected not in definition:
            raise RuntimeError("现有 sing-box 服务不属于此安装器。")
    if owned.exists() and owned.read_text(encoding="utf-8").strip() != owner:
        raise RuntimeError("sing-box 安装目录的归属标记不匹配。")
    if recover_only:
        if xy.is_file() and digest(xy) == xy_hash:
            runpy.run_path(str(xy))["recover_users"](lambda msg: print("  " + msg, flush=True))
        return
    if xy.exists() and not manager["xy_is_owned"]():
        raise RuntimeError("现有 /usr/local/bin/xy 不属于此安装器。")

    if root.exists() and not owned.exists() and not service.exists():
        unmanaged = [item for item in root.iterdir() if item.name != ".users.lock"]
        if unmanaged:
            raise RuntimeError("安装目录已有文件，缺少服务定义和归属标记，已停止以保护原目录。")
    manager["recover_users"](lambda msg: print("  " + msg, flush=True))
    previous_install = config.exists()
    candidate = config if previous_install else stage / "config.json"
    if not candidate.exists():
        raise RuntimeError("没有可用的配置，请重新运行安装并输入端口。")
    port = inbound_port(candidate)
    staged_binary = stage / "sing-box"
    executable = staged_binary if staged_binary.is_file() else binary
    if not executable.is_file() or digest(executable) != binary_hash:
        raise RuntimeError("sing-box 程序校验失败或文件已变化，请重试。")
    manager["validate_config"](executable, candidate, manager["show_progress"])
    manager["show_progress"]("✓ 配置验证通过")

    staged_marker = stage / "owned"
    staged_marker.write_text(owner + "\n", encoding="utf-8")
    desired = {
        "binary": (binary, executable, 0o755),
        "xy": (xy, stage / "xy", 0o755),
        "owned": (owned, staged_marker, 0o600),
    }
    if not previous_install:
        desired["config"] = (config, candidate, 0o600)
    if not service.exists():
        desired["service"] = (service, stage / "service", 0o644 if systemd else 0o755)

    changes = {
        key: item for key, item in desired.items()
        if not item[0].exists() or (item[0] != item[1] and not filecmp.cmp(item[0], item[1], shallow=False))
        or item[0].stat().st_mode & 0o777 != item[2]
    }
    if binary.exists() and "binary" in changes and executable != binary:
        refuse_downgrade()
    was_active = active()
    was_enabled = boot_enabled()
    if not service.exists() and (was_active or was_enabled):
        raise RuntimeError("检测到由其他路径管理的 sing-box 服务。")
    start_needed = not previous_install or not service.exists()
    restart_needed = was_active and "binary" in changes
    service_changed = start_needed or restart_needed
    boot_change = start_needed and not was_enabled
    if not changes and not service_changed:
        manager["show_progress"]("✓ 已是当前版本，文件无变化，未重启服务。")
    if changes or service_changed:
        try:
            prepare_journal(
                changes, port=port, service_changed=service_changed, was_active=was_active,
                was_enabled=was_enabled, boot_change=boot_change,
            )
            for target, source, mode in changes.values():
                place(source, target, mode)
            if "service" in changes:
                reload_service()
            if service_changed:
                try:
                    operation = "重启" if was_active else "启动"
                    print(f"  正在{operation} sing-box 服务…", flush=True)
                    service_action("restart" if was_active else "start")
                    print(f"  正在检查 TCP {port} 监听…", flush=True)
                    wait_for_service(port)
                    manager["show_progress"](f"✓ sing-box 已{operation}，监听端口已就绪。")
                except (OSError, RuntimeError, ValueError, subprocess.SubprocessError):
                    if systemd:
                        try:
                            command("journalctl", "-u", "sing-box-reality.service", "-n", "20", "--no-pager", check=False, timeout=5)
                        except (OSError, subprocess.SubprocessError):
                            pass
                    raise
            if boot_change:
                set_boot(True)
            clear_journal()
        except (Exception, KeyboardInterrupt):
            if journal.exists():
                try:
                    restore()
                    print("已恢复安装前的文件和服务状态。", file=sys.stderr)
                except (Exception, KeyboardInterrupt) as recovery:
                    print(f"自动回滚失败：{recovery}。事务备份保留在 {transaction}，可重新运行安装重试回滚。", file=sys.stderr)
            raise

    if not previous_install:
        (stage / "show-links").touch()
    print(f"\n── {'升级完成' if previous_install else '安装完成'} ──\n")
    print(f"  监听端口    {port} / TCP")
    print(f"  配置文件    {config}")
    if not previous_install:
        print("  初始用户    admin")
    print("  用户管理    xy（也可运行 /usr/local/bin/xy）")
    state_text = manager["color"]("● 运行中", "32") if was_active or service_changed else manager["color"]("● 保持停止", "33")
    print(f"  服务状态    {state_text}")
    print(f"  开机自启    {'启用' if was_enabled or boot_change else '保持关闭'}")
    print(f"  请在主机防火墙和云安全组放行 TCP {port}。", flush=True)


signal.signal(signal.SIGTERM, abort_signal)
signal.signal(signal.SIGHUP, abort_signal)
try:
    with locked(root.parent / ".sing-box-reality-install.lock"):
        if root.is_dir() and not root.is_symlink():
            # Also coordinate with an older xy that is already saving a change.
            with locked(root / ".users.lock"):
                update()
        else:
            update()
except (Exception, KeyboardInterrupt) as error:
    print(f"安装未完成：{error}", file=sys.stderr)
    sys.exit(1)
PY
}

verified_file() {
  [ -f "$1" ] && [ ! -L "$1" ] &&
    printf '%s  %s\n' "$2" "$1" | sha256sum -c - >/dev/null 2>&1
}

prepare_files() {
  if [ -x /opt/sing-box-reality/sing-box ] && verified_file /opt/sing-box-reality/sing-box "$BINARY_SHA256"; then
    ok "sing-box $SB_VERSION 已校验，跳过下载和解压"
  else
    download_core
    verified_file "$STAGE/core.tar.gz" "$SB_SHA256" || fail 'sing-box 压缩包校验失败。'
    tar -xOzf "$STAGE/core.tar.gz" "$PACKAGE/sing-box" > "$STAGE/sing-box" || fail 'sing-box 解压失败。'
    chmod 755 "$STAGE/sing-box"
  fi
  if verified_file /usr/local/bin/xy "$XY_SHA256"; then
    cp /usr/local/bin/xy "$STAGE/xy"
    ok '用户管理脚本已校验，跳过下载'
  else
    cat > "$STAGE/xy" <<'XY_MANAGER'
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
XY_MANAGER
  fi
  verified_file "$STAGE/xy" "$XY_SHA256" || fail '用户管理脚本校验失败。'
  python3 "$STAGE/xy" --help >/dev/null || fail '用户管理脚本验证失败。'
}

main() {
  printf '\n%s╭──────────────────────────────────────────╮\n│          sing-box · REALITY 安装助手          │\n╰──────────────────────────────────────────╯%s\n' "$C_BLUE" "$C_RESET"
  [ "$(id -u)" -eq 0 ] || fail '请使用 root 执行。'
  [ -r /etc/os-release ] || fail '无法识别系统。'
  # shellcheck source=/dev/null
  . /etc/os-release
  section '[1/5] 检查运行环境'
  case "$ID" in
    alpine)
      if [ ! -d /run/openrc ] || ! command -v rc-service >/dev/null 2>&1; then
        fail '需要运行 OpenRC 的 Alpine 主机。'
      fi
      SERVICE_MANAGER=openrc
      ;;
    debian)
      MAJOR=${VERSION_ID%%.*}
      case "$MAJOR" in ''|*[!0-9]*) fail '无法识别 Debian 版本。';; esac
      [ "$MAJOR" -ge 12 ] || fail '仅支持 Debian 12 及以上版本。'
      if [ ! -d /run/systemd/system ] || ! command -v systemctl >/dev/null 2>&1; then
        fail '需要运行 systemd 的 Debian 主机。'
      fi
      SERVICE_MANAGER=systemd
      ;;
    *) fail "暂不支持此系统：$ID" ;;
  esac
  case "$(uname -m)" in
    x86_64|amd64)
      SB_ARCH=amd64
      BINARY_SHA256=3e061edbe5b44c1d6fcaa56858ed68bd3dec500151c2d183f7788dbc130b04a5
      SB_SHA256=4ee312005becc6cdb9315508f42238d2908eac62cde895d2000aa278ec7feeec ;;
    aarch64|arm64)
      SB_ARCH=arm64
      BINARY_SHA256=c7abde4741ec364851f78105efdc369a9abc3f5cd91fb726ee26ae165ae412ef
      SB_SHA256=ec4d676f4f92b6f75065eb9b8e5ea9a3f4181d0624ba1517b5bebd4409bf4182 ;;
    armv7*)
      SB_ARCH=armv7
      BINARY_SHA256=cebd529ac929eddf78360160ae9beb501a4164e33a491d15f76d432b1efea757
      SB_SHA256=a5ab2c914082f3f3c20fbb3608ffcc7fc13ca134889a0925dd46e0b64216e137 ;;
    s390x)
      SB_ARCH=s390x
      BINARY_SHA256=247e96485683c7638721e6f16495fa243c677b99e33d02e511896cc417b47927
      SB_SHA256=9eb08b034429816b10ca32d0cd93dee6be4d956933b2854380c1b411c4ec3239 ;;
    *) fail "不支持的 CPU 架构：$(uname -m)" ;;
  esac
  if [ "$SERVICE_MANAGER" = openrc ]; then
    case "$SB_ARCH" in
      amd64)
        SB_ARCH=amd64-musl
        BINARY_SHA256=ad26847e285590942e7ed1466f7ad8f4f58d1ee65892d6fcb96e2be3019cb1d0
        SB_SHA256=95f82cd869cb8589c8f76964bfb9d6ec9eb60cfc16bcaf6ba9c16cba5378036e ;;
      arm64)
        SB_ARCH=arm64-musl
        BINARY_SHA256=64063d770d2d366090b59e7f66b80f4c30c8f63b7e6a17620ccfe3723972ba74
        SB_SHA256=e3baa266d0cdc3e893802c49464455fc043cf0e2712946ea438d01aad2a0624a ;;
      armv7)
        SB_ARCH=armv7-musl
        BINARY_SHA256=0138cca7b15df8cc5651818c8b503a30c493eabda7c37f13c5a80071f16535fc
        SB_SHA256=bbbf851708e233266da44a2e9634bfdd25ed9a892febe343380cbde7bb8c1a18 ;;
    esac
  fi
  ok "${PRETTY_NAME:-$ID} / $(uname -m)"
  mkdir -p /opt
  STAGE=$(mktemp -d /opt/.sing-box-reality-install-stage.XXXXXX)
  trap 'stop_task_timer; rm -rf "$STAGE"' EXIT
  trap 'exit 1' HUP INT TERM

  SB_VERSION=v1.14.11
  PACKAGE="sing-box-${SB_VERSION#v}-linux-$SB_ARCH"
  SB_URL="https://github.com/SagerNet/sing-box/releases/download/$SB_VERSION/$PACKAGE.tar.gz"
  XY_SHA256=66fb1c2dfe39b64b014a15d6c49b6a36b6a268762bdc7836da8a9fe9e0148900

  deps_checked=no
  if [ -d /opt/.sing-box-reality-install-transaction ] || [ -f /opt/sing-box-reality/.users-pending.json ]; then
    if ! command -v python3 >/dev/null 2>&1; then
      ensure_dependencies
      deps_checked=yes
    fi
    deploy recover
  fi

  initialize=no
  existing_xy=$(command -v xy || true)
  if [ -n "$existing_xy" ] && [ "$existing_xy" != /usr/local/bin/xy ]; then
    fail "已存在其他 xy 命令：$existing_xy，已停止以避免冲突。"
  fi
  if [ -L /usr/local/bin/xy ] || { [ -e /usr/local/bin/xy ] &&
      { [ ! -f /usr/local/bin/xy ] || [ "$(sed -n '2p;2q' /usr/local/bin/xy)" != '# Managed by brian952700/sing-box-reality.' ]; }; }; then
    fail '已有其他程序管理 /usr/local/bin/xy，已停止，不会覆盖原命令。'
  fi
  if [ ! -f /opt/sing-box-reality/config.json ]; then
    ask_port
    ask_reality_target
    initialize=yes
  else
    ok '保留已有端口、目标域名、用户和出口配置'
  fi

  section '[2/5] 检查所需依赖'
  if [ "$deps_checked" = no ]; then
    ensure_dependencies
  else
    ok '所需依赖已检查'
  fi

  section '[3/5] 校验本地文件，按需下载'
  if [ "${initialize:-no}" = yes ]; then
    make_initial_config
  fi
  prepare_files
  write_service

  section '[4/5] 验证配置并更新服务'
  deploy install

  section '[5/5] 用户与连接链接'
  if [ ! -f "$STAGE/show-links" ]; then
    printf '  运行 xy 可查看现有用户和连接链接。\n'
  elif ! /usr/local/bin/xy list; then
    printf '  %s!%s 暂时无法生成链接，请稍后使用 xy 查看。\n' "$C_YELLOW" "$C_RESET" >&2
  fi
  if [ "$SERVICE_MANAGER" = systemd ]; then
    printf '\n  查看状态：systemctl status sing-box-reality\n  查看日志：journalctl -u sing-box-reality -n 50 --no-pager\n'
  else
    printf '\n  查看状态：rc-service sing-box-reality status\n'
  fi
}

main "$@"
