"""Run with python3 tests/test_optimize.py. No network, root or live sysctl writes."""

import os
import re
import shlex
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

SOURCE = (Path(__file__).resolve().parents[1] / "optimize.sh").read_text()
SHELL = shlex.split(os.environ.get("TEST_SHELL", "sh"))

MOCK = r"""#!/bin/sh
cmd=${0##*/}
printf '%s %s\n' "$cmd" "$*" >> "$LAB/log"
case "$cmd" in
id) echo 0 ;;
uname) case "$1" in -r) echo 6.18.68-0-virt ;; *) echo Linux ;; esac ;;
getconf) echo 8 ;;
systemd-detect-virt) case "$1" in --container) cat "$LAB/container" ;; *) echo kvm ;; esac ;;
sysctl)
    case "$1" in
        -w) key=${2%%=*}; value=${2#*=} ;;
        -n) key=$2 ;;
        *) exit 90 ;;
    esac
    p="$LAB/proc/sys/$(printf '%s' "$key" | tr . /)"
    [ -f "$p" ] || exit 1
    if [ "$1" = -w ]; then
        [ "$DENY" != all ] && [ "$DENY" != "$key" ] || exit 1
        [ "$IGNORE" = "$key" ] || printf '%s\n' "$value" > "$p"
    fi
    cat "$p" ;;
systemctl) [ "$1" = is-enabled ] && echo static ;;
rc-update)
    case "$*" in
        'show boot') [ ! -f "$LAB/boot" ] || echo 'sysctl | boot' ;;
        'show sysinit') exit 0 ;;
        'add sysctl boot') : > "$LAB/boot" ;;
        'del sysctl boot') rm "$LAB/boot" ;;
        *) exit 1 ;;
    esac ;;
tc)
    case "$*" in
        'qdisc show dev eth0') cat "$LAB/qdisc" ;;
        'qdisc replace dev eth0 root handle 1f01: fq') echo 'qdisc fq 1f01: root refcnt 2 limit 10000p' > "$LAB/qdisc" ;;
        'qdisc replace dev eth0 root pfifo_fast') cp "$LAB/original" "$LAB/qdisc" ;;
        *) exit 1 ;;
    esac ;;
modprobe|ss|rc-service) exit 0 ;;
*) exit 91 ;;
esac
"""

PFIFO = "qdisc pfifo_fast 0: root refcnt 2 bands 3 priomap 1 2 2 2 1 2 0 0 1 1 1 1 1 1 1 1\n"
MQ = """qdisc mq 0: root refcnt 3
qdisc fq 0: parent :1 limit 10000p
qdisc fq_codel 0: parent :2 limit 10240p
qdisc clsact ffff: parent ffff:fff1
"""
LEGACY = """# VPS Network Optimizer 2.1.1
# Profile: small
# Buffer: 16 MiB (profile default)

net.core.somaxconn = 4096
net.ipv4.tcp_keepalive_time = 600
net.ipv4.ip_local_port_range = 10240 65535
fs.file-max = 262144
"""


class OptimizerTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="optimizer-")
        self.addCleanup(temporary.cleanup)
        r = self.root = Path(temporary.name)
        self.mocks = r / "mocks"
        self.conf = r / "etc/sysctl.d/99-zz-vps-optimize.conf"
        self.master = r / "etc/sysctl.conf"
        self.backups = r / "var/lib/vps-optimize/backups"
        self.log = r / "log"
        self.script = r / "test.sh"
        for d in (
            "mocks",
            "sys/fs/cgroup",
            "sys/class/net/eth0",
            "etc/sysctl.d",
            "run/systemd/system",
            "lib/modules/6.18.68-0-virt",
            "proc/1",
            "proc/self",
            "proc/net",
        ):
            (r / d).mkdir(parents=True)
        self.master.write_text("# manual\n")
        (r / "etc/os-release").write_text("ID=debian\n")
        (r / "container").write_text("none\n")
        (r / "qdisc").write_text("qdisc fq 8001: root refcnt 2 limit 10000p\n")
        (r / "original").write_text(PFIFO)
        (r / "proc/1/cgroup").write_text("0::/\n")
        (r / "proc/self/cgroup").write_text("0::/\n")
        (r / "proc/self/status").write_text("Cpus_allowed_list:\t0-7\n")
        (r / "proc/self/mountinfo").write_text(
            f"23 18 0:41 / {r}/sys/fs/cgroup rw - cgroup2 cgroup rw\n"
        )
        self.ram(434)
        (r / "proc/net/snmp").write_text("Tcp: OutSegs RetransSegs\nTcp: 10000 32\n")
        (r / "proc/net/dev").write_text(
            "header\nheader\neth0: 99 66 3 7 0 0 0 0 88 55 1 5 0 0 0 0\n"
        )
        for (
            name
        ) in "id uname sysctl modprobe systemctl systemd-detect-virt tc ss getconf rc-service rc-update apt-get apk dnf pacman".split():
            f = self.mocks / name
            f.write_text(MOCK)
            f.chmod(0o755)
        for k, v in {
            "net.ipv4.tcp_available_congestion_control": "reno cubic bbr",
            "net.ipv4.tcp_congestion_control": "cubic",
            "net.core.default_qdisc": "pfifo_fast",
            "net.core.somaxconn": "8192",
            "net.core.netdev_max_backlog": "1000",
            "net.ipv4.tcp_max_syn_backlog": "2048",
            "net.ipv4.tcp_mtu_probing": "0",
            "net.ipv4.tcp_rmem": "4096\t131072\t33554432",
            "net.ipv4.tcp_wmem": "4096 16384 4194304",
            "net.core.rmem_max": "212992",
            "net.core.wmem_max": "212992",
            "fs.file-max": "9223372036854775807",
        }.items():
            p = self.key(k)
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(v + "\n")
        # Rewrite only a private copy. Production code accepts no test path overrides.
        pattern = r"""(?<![.0-9a-zA-Z_/])/(?:proc|sys|etc|run|lib/modules|var/lib|\.dockerenv)(?=[/\s"']|$)"""
        source = re.sub(pattern, lambda m: str(r) + m[0], SOURCE)
        extra = os.environ.get("TEST_APPLETS", "/usr/bin")
        source, n = re.subn(
            r"^PATH=.*$",
            f'PATH="{self.mocks}:{extra}:/usr/bin:/bin"',
            source,
            flags=re.M,
        )
        self.assertEqual(n, 1)
        self.assertIsNone(re.search(pattern, source))
        self.assertIn(f'CONFIG_FILE="{self.conf}"', source)
        self.assertIn(f'STATE_DIR="{self.backups.parent}"', source)
        self.script.write_text(source)

    def key(self, name):
        return self.root / "proc/sys" / name.replace(".", "/")

    def ram(self, mem):
        (self.root / "proc/meminfo").write_text(
            f"MemTotal: {mem*1024} kB\nSwapTotal: 0 kB\n"
        )

    def alpine(self):
        (self.root / "run/systemd/system").rmdir()
        (self.root / "etc/os-release").write_text("ID=alpine\n")
        (self.root / "boot").touch()
        f = self.root / "etc/init.d/sysctl"
        f.parent.mkdir(exist_ok=True)
        f.write_text("for f in /etc/sysctl.d/*.conf /etc/sysctl.conf\n")
        f.chmod(0o755)

    def call(self, *args, code=0, deny="", ignore=""):
        self.log.write_text("")
        env = {
            "LAB": str(self.root),
            "PATH": "/usr/bin:/bin",
            "DENY": deny,
            "IGNORE": ignore,
            "LC_ALL": "C",
        }
        p = subprocess.run(
            [*SHELL, self.script, *args],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=30,
        )
        self.assertEqual(p.returncode, code, p.stdout)
        log = self.log.read_text()
        self.assertNotRegex(
            log,
            r"(?m)^(apt-get|apk|dnf|pacman|systemctl (restart|daemon)|sysctl (--system|-p))",
        )
        self.writes = [
            x
            for x in log.splitlines()
            if x.startswith(
                (
                    "sysctl -w",
                    "modprobe",
                    "tc qdisc replace",
                    "rc-update add",
                    "rc-update del",
                )
            )
        ]
        return p.stdout

    def ids(self):
        return sorted(
            d.name for d in self.backups.glob("v22-*") if (d / "ready").exists()
        )

    def current(self):
        return {
            p.relative_to(self.root): p.read_text().split()
            for p in (self.root / "proc/sys").rglob("*")
            if p.is_file()
        }

    def test_read_only(self):
        self.assertEqual(self.call("--version").strip(), "2.2.1")
        for a in ("--help", "--dry-run", "--list-backups", "--status", "--diagnose"):
            output = self.call(a)
            if a == "--diagnose":
                self.assertIn("重传段数 32", output)
                self.assertIn("接收丢弃 7 发送丢弃 5", output)
            self.assertFalse(self.writes)
        self.assertFalse(self.backups.parent.exists())
        self.assertFalse(self.conf.exists())

    def test_conflicting_actions_are_inert(self):
        self.call()
        for args in (
            "--dry-run --restore",
            "--restore --dry-run",
            "--verify --restore",
            "--restore --status",
            "--restore ../bad",
            "--restore --no-limits",
            "--restore-preview ../bad",
            "--restore-preview --restore",
            "--restore-preview --dry-run",
            "--prefer-fq --restore-preview",
            "--status --prefer-fq",
            "--status --fq-interface eth0",
            "--buffer-mib 0",
            "--rtt 20",
            "--bandwidth 400 --rtt 0",
        ):
            self.call(*args.split(), code=2)
            self.assertFalse(self.writes)
            self.assertTrue(self.conf.exists())
        self.assertEqual(len(self.ids()), 1)

    def test_adaptive_profiles(self):
        for mem, profile, sz in [
            (128, "tiny", 4),
            (256, "tiny", 8),
            (434, "small", 16),
            (512, "small", 16),
            (1024, "standard", 16),
            (2048, "balanced", 32),
            (4096, "balanced-plus", 32),
            (8192, "balanced-plus", 32),
        ]:
            self.ram(mem)
            out = self.call("--dry-run")
            self.assertIn(f"配置档位  {profile} ", out)
            self.assertIn(f"缓冲区目标  {sz} MiB", out)
        self.assertIn("目标  8 MiB", self.call("--dry-run", "--buffer-mib", "08"))
        self.assertIn(
            "目标  64 MiB",
            self.call("--dry-run", "--bandwidth", "1000", "--rtt", "180"),
        )
        self.assertIn(
            "目标  128 MiB",
            self.call("--dry-run", "--profile", "performance", "--buffer-mib", "256"),
        )

    def test_v2_ancestors_and_container(self):
        self.ram(8192)
        r = self.root
        (r / "container").write_text("lxc\n")
        (r / "proc/self/cgroup").write_text("0::/limited/shell\n")
        d = r / "sys/fs/cgroup/limited"
        (d / "shell").mkdir(parents=True)
        (d / "memory.max").write_text("536870912\n")
        (d / "shell/memory.max").write_text("max\n")
        (d / "cpu.max").write_text("100000 100000\n")
        for args, code in [([], 3), (["--restore"], 3), (["--dry-run"], 0)]:
            out = self.call(*args, code=code)
            self.assertIn("512 MiB / 1 CPU", out)
            self.assertIn("配置档位  small ", out)
            self.assertFalse(self.writes)
            self.assertFalse(self.backups.parent.exists())

    def test_v1_limits_and_affinity(self):
        self.ram(8192)
        r = self.root
        (r / "proc/self/cgroup").write_text(
            "2:memory:/tenant/job\n3:cpu,cpuacct:/tenant/job\n"
        )
        (r / "proc/self/status").write_text("Cpus_allowed_list:\t0,2-3\n")
        (r / "proc/self/mountinfo").write_text(
            f"20 5 0:10 /tenant {r}/m rw - cgroup cgroup rw,memory\n21 5 0:11 /tenant {r}/c rw - cgroup cgroup rw,cpu,cpuacct\n"
        )
        for d in ("m", "c"):
            (r / d / "job").mkdir(parents=True)
        (r / "m/memory.limit_in_bytes").write_text("268435456\n")
        (r / "c/job/cpu.cfs_quota_us").write_text("200000\n")
        (r / "c/job/cpu.cfs_period_us").write_text("100000\n")
        self.assertIn("256 MiB / 2 CPU", self.call("--dry-run"))
        (r / "c/job/cpu.cfs_quota_us").write_text("-1\n")
        self.assertIn("256 MiB / 3 CPU", self.call("--dry-run"))

    def test_apply_repeat_verify_restore(self):
        for distro in ("debian", "ubuntu", "rocky", "fedora", "arch", "alpine"):
            with self.subTest(distro=distro):
                if distro == "alpine":
                    self.alpine()
                (self.root / "etc/os-release").write_text(f"ID={distro}\n")
                before = self.current()
                self.call()
                self.assertTrue(self.conf.exists())
                old = self.conf.read_bytes()
                self.call("--verify")
                ids = self.ids()
                self.call()
                self.assertEqual(self.ids(), ids)
                self.assertFalse(any(x.startswith("sysctl -w") for x in self.writes))
                self.assertEqual(self.conf.read_bytes(), old)
                self.assertEqual(self.master.read_text(), "# manual\n")
                self.call("--restore")
                self.assertEqual(self.current(), before)
                self.assertFalse(self.conf.exists())
                self.assertFalse(any(x.startswith("rc-update") for x in self.writes))

    def test_explicit_admin_policy_and_higher_values(self):
        self.master.write_text("net.ipv4.tcp_congestion_control = cubic\n")
        (self.conf.parent / "70-manual.conf").write_text("net/core/rmem_max = 212992\n")
        self.key("net.core.default_qdisc").write_text("cake\n")
        self.call()
        data = self.conf.read_text()
        for key in (
            "tcp_congestion_control",
            "default_qdisc",
            "net.core.rmem_max",
            "fs.file-max",
            "somaxconn",
            "tcp_rmem",
            "ip_local_port_range",
            "keepalive",
            "fastopen",
        ):
            self.assertNotIn(key, data)
        self.assertIn("net.ipv4.tcp_wmem = 4096 16384 16777216", data)
        self.master.write_text("# added later\n")
        self.call("--restore")
        self.assertEqual(self.master.read_text(), "# added later\n")

    def test_no_limits(self):
        self.key("fs.file-max").write_text("32768\n")
        self.call("--no-limits")
        self.assertNotIn("fs.file-max", self.conf.read_text())
        self.assertEqual(self.key("fs.file-max").read_text(), "32768\n")
        self.call()
        self.assertEqual(self.key("fs.file-max").read_text(), "262144\n")
        self.call("--restore")
        self.assertEqual(self.key("fs.file-max").read_text(), "32768\n")

    def test_failed_write_rolls_back(self):
        before = self.current()
        for failure in (
            dict(deny="all"),
            dict(deny="net.core.wmem_max"),
            dict(ignore="net.ipv4.tcp_wmem"),
        ):
            self.call(code=1, **failure)
            self.assertFalse(self.conf.exists())
            self.assertEqual(self.current(), before)
            self.assertEqual(self.ids(), [])
        self.call("--buffer-mib", "4")
        original = self.conf.read_bytes()
        before = self.current()
        self.call(code=1, deny="net.ipv4.tcp_wmem")
        self.assertEqual(original, self.conf.read_bytes())
        self.assertEqual(self.current(), before)

    def test_upgrade_and_rollback(self):
        self.alpine()
        self.conf.write_text(LEGACY)
        self.master.write_text(
            "# before\n# BEGIN VPS_NETWORK_OPTIMIZE\n"
            + LEGACY
            + "# END VPS_NETWORK_OPTIMIZE\n# after\n"
        )
        original = self.master.read_bytes()
        self.call()
        self.assertEqual(self.master.read_text(), "# before\n# after\n")
        self.call("--verify")
        self.call("--restore")
        self.assertEqual(self.master.read_bytes(), original)
        self.assertEqual(self.conf.read_text(), LEGACY)

    def test_manual_changes_protected(self):
        self.call()
        content = self.conf.read_text()
        self.conf.write_text(content + "# edited\n")
        for args in ([], ["--restore"], ["--verify"]):
            self.call(*args, code=1)
            self.assertFalse(self.writes)
            self.assertIn("# edited", self.conf.read_text())
        self.conf.write_text(content)
        self.key("net.core.wmem_max").write_text("4194304\n")
        self.call("--restore", code=1)
        self.assertFalse(self.writes)
        self.assertEqual(self.conf.read_text(), content)
        self.call("--verify", code=1)

    def test_malformed_legacy_block(self):
        self.master.write_text("# BEGIN VPS_NETWORK_OPTIMIZE\n# user data\n")
        self.call(code=1)
        self.assertFalse(self.writes)
        self.assertIn("user data", self.master.read_text())
        self.master.write_text("# local\n")
        self.conf.write_text("# empty\n")
        self.call("--verify", code=1)
        self.call(code=1)
        self.assertFalse(self.writes)

    def test_openrc_fallback_and_service(self):
        self.alpine()
        (self.root / "boot").unlink()
        (self.root / "etc/init.d/sysctl").write_text(f"sysctl -p {self.master}\n")
        self.call()
        self.assertFalse(self.conf.exists())
        self.assertTrue((self.root / "boot").exists())
        self.call("--verify")
        self.call()
        self.assertEqual(
            self.master.read_text().count("# BEGIN VPS_NETWORK_OPTIMIZE"), 1
        )
        self.call("--restore")
        self.assertEqual(self.master.read_text(), "# manual\n")
        self.assertFalse((self.root / "boot").exists())

    def test_fifo_only(self):
        path = self.root / "qdisc"
        for q in ("mq", "cake", "htb", "fq_codel"):
            path.write_text(f"qdisc {q} 0: root\n")
            self.call("--fq-interface", "eth0", code=1)
            self.assertFalse(self.writes)
        path.write_text(PFIFO + "qdisc clsact ffff: parent ffff:fff1\n")
        self.call("--fq-interface", "eth0", code=1)
        path.write_text(PFIFO)
        self.call("--dry-run", "--fq-interface", "eth0")
        self.assertFalse(self.writes)
        self.call("--fq-interface", "eth0")
        original = path.read_text()
        self.assertIn("fq 1f01:", original)
        path.write_text("qdisc cake 8010: root\n")
        self.call("--restore", code=1)
        self.assertFalse(self.writes)
        path.write_text(original)
        self.call("--restore")
        self.assertEqual(path.read_text(), PFIFO)

    def test_retention_and_restore_by_id(self):
        old = self.backups / "legacy"
        old.mkdir(parents=True)
        (old / "manifest").touch()
        for size in [4, 5, 6, 7, 8, 9, 10]:
            self.call("--buffer-mib", str(size))
        ids = self.ids()
        self.assertEqual(len(ids), 5)
        self.assertIn(ids[0], self.call("--list-backups"))
        self.assertTrue(old.is_dir())
        self.call("--restore", ids[0])
        self.assertIn("# Buffer: 5 MiB", self.conf.read_text())
        self.call("--verify")
        self.call("--restore", code=1)

    def test_failed_persistence_reverts_runtime(self):
        before = self.current()
        f = self.mocks / "mv"
        f.write_text("#!/bin/sh\nexit 1\n")
        f.chmod(0o755)
        self.call(code=1)
        self.assertFalse(self.conf.exists())
        self.assertEqual(self.current(), before)
        self.assertFalse(list(self.conf.parent.glob(".vps-optimize.*")))
        self.assertFalse(self.ids())

    def test_interrupted_apply_is_recoverable(self):
        before = self.current()
        self.call()
        record = self.backups / self.ids()[0]
        (record / "committed").unlink()
        self.assertIn("中断待恢复", self.call("--list-backups"))
        self.call(code=1)
        self.assertFalse(self.writes)
        self.call("--restore")
        self.assertEqual(self.current(), before)
        self.assertFalse(self.conf.exists())

    def test_corrupt_snapshot_does_not_partially_restore(self):
        self.call()
        record = self.backups / self.ids()[0]
        (record / "dropin.before.absent").unlink()
        self.call("--restore", code=1)
        self.assertFalse(self.writes)
        self.assertTrue(self.conf.exists())

    def test_read_only_sysctl_mount(self):
        (self.root / "proc/self/mountinfo").write_text(
            f"23 18 0:41 /sys {self.root}/proc/sys ro,nosuid - proc proc rw\n"
        )
        self.call(code=3)
        self.assertFalse(self.writes)
        self.assertFalse(self.backups.parent.exists())

    def test_busy_lock(self):
        lock = self.backups.parent / "lock"
        lock.mkdir(parents=True)
        (lock / "pid").write_text("1\n")
        self.call(code=1)
        self.assertEqual((lock / "pid").read_text(), "1\n")
        self.assertFalse(self.writes)

    @unittest.skipUnless(shutil.which("flock"), "stale lock recovery requires flock")
    def test_stale_lock(self):
        lock = self.backups.parent / "lock"
        lock.mkdir(parents=True)
        (lock / "pid").write_text("999999999\n")
        self.call()
        self.assertFalse(lock.exists())
        self.call("--restore")

    def test_late_queue_error_undoes_files_and_service(self):
        self.alpine()
        (self.root / "boot").unlink()
        (self.root / "qdisc").write_text(PFIFO)
        tc = self.mocks / "tc"
        tc.write_text(MOCK.replace("tc)\n", 'tc)\n    [ "$2" != replace ] || exit 1\n'))
        before = self.current()
        self.call("--fq-interface", "eth0", code=1)
        self.assertFalse((self.root / "boot").exists())
        self.assertFalse(self.conf.exists())
        self.assertFalse(self.ids())
        self.assertEqual(before, self.current())

    def test_protected_admin_file_and_missing_qdisc(self):
        self.key("net.core.default_qdisc").unlink()
        self.key("net.ipv4.tcp_congestion_control").write_text("custom\n")
        self.call()
        self.assertNotIn("net.core.default_qdisc", self.conf.read_text())
        self.assertNotIn("tcp_congestion_control", self.conf.read_text())
        self.assertFalse(any(w.startswith("modprobe") for w in self.writes))
        self.call("--restore")
        self.conf.symlink_to(self.master)
        self.call(code=1)
        self.assertFalse(self.writes)
        self.assertEqual(self.master.read_text(), "# manual\n")

    def test_preserve_managed_higher_ceiling(self):
        self.call()
        self.call("--buffer-mib", "4")
        self.assertIn("net.core.wmem_max = 16777216", self.conf.read_text())
        self.assertIn("net.ipv4.tcp_wmem = 4096 16384 16777216", self.conf.read_text())
        self.call("--verify")

    def test_kernel_mismatch(self):
        self.alpine()
        (self.root / "lib/modules/6.18.68-0-virt").rename(
            self.root / "lib/modules/6.18.69-0-virt"
        )
        self.call(code=1)
        self.assertFalse(self.writes)

    def test_unreadable_snapshots_are_not_silently_verified(self):
        self.call()
        state = self.backups.parent
        before = self.conf.read_text()
        self.conf.write_text(before.replace("# Buffer: 16", "# Buffer: 19"))
        self.call("--verify", code=1)  # readable snapshot detects the edit
        # Root can traverse mode 000. On root-only runners emulate EACCES on
        # this test copy while retaining the normal read-only validation path.
        state.chmod(0)
        try:
            if os.access(state, os.X_OK):
                self.script.write_text(self.script.read_text().replace(
                    '[ ! -x "$sd" ]', '[ "$sd" = "$STATE_DIR" ]'
                ))
            out = self.call("--verify", code=4)
            self.assertIn("仅完成部分校验", out)
            self.assertNotIn("验证通过", out)
            self.assertFalse(self.writes)
            self.assertIn("已跳过快照", self.call("--dry-run"))
            self.assertFalse(self.writes)
            for arg in ("--restore-preview", "--list-backups"):
                self.call(arg, code=1)
                self.assertFalse(self.writes)
            self.key("net.ipv4.tcp_mtu_probing").write_text("0\n")
            self.assertIn("校验失败", self.call("--verify", code=1))
        finally:
            state.chmod(0o700)

    def test_temporary_high_values_preserve_boot_policy(self):
        self.ram(965)
        self.call("--bandwidth", "2000", "--rtt", "163")
        prior, ids = self.conf.read_bytes(), self.ids()
        self.assertIn(b"# Buffer: 32 MiB", prior)
        self.key("net.ipv4.tcp_wmem").write_text("4096 16384 67108864\n")
        self.key("net.core.wmem_max").write_text("67108864\n")
        before = self.current()
        for args in (["--dry-run"], []):
            out = self.call("--buffer-mib", "32", *args)
            self.assertIn("保留原持久化值 4096 16384 33554432", out)
            self.assertIn("保留原持久化值 33554432", out)
            self.assertNotIn("将移除受管项", out)
            self.assertEqual(self.current(), before)
            self.assertEqual(self.conf.read_bytes(), prior)
            self.assertEqual(self.ids(), ids)
            self.assertFalse(self.writes)
        self.assertIn("67108864", self.call("--verify", code=1))
        self.key("net.ipv4.tcp_wmem").write_text("4096 16384 33554432\n")
        self.key("net.core.wmem_max").write_text("33554432\n")
        self.call("--verify")

    def test_high_value_in_openrc_main_config_survives_other_changes(self):
        self.alpine()
        (self.root / "etc/init.d/sysctl").write_text(f"sysctl -p {self.master}\n")
        self.call("--buffer-mib", "8")
        self.key("net.ipv4.tcp_wmem").write_text("4096 32768 67108864\n")
        self.call("--buffer-mib", "16")
        data = self.master.read_text()
        self.assertIn("tcp_wmem = 4096 16384 8388608", data)
        self.assertIn("net.core.rmem_max = 16777216", data)
        self.assertNotIn("67108864", data)
        self.assertFalse(self.conf.exists())

    def test_managed_removals_shown_in_preview(self):
        self.conf.write_text(LEGACY)
        out = self.call("--dry-run")
        self.assertIn("将移除受管项 net.ipv4.tcp_keepalive_time", out)
        self.assertEqual(self.conf.read_text(), LEGACY)
        self.assertFalse(self.writes)
        self.call()
        self.master.write_text("net.core.wmem_max = 67108864\n")
        out = self.call("--dry-run")
        self.assertIn("将移除受管项 net.core.wmem_max", out)
        self.assertIn(f"{self.master}:1", out)
        self.assertFalse(self.writes)
        self.call()
        self.assertNotIn("net.core.wmem_max", self.conf.read_text())

    def test_admin_source_lines_and_link_deduplication(self):
        self.master.write_text("# keep\n-net/core/default_qdisc = fq_codel\n")
        alias = self.conf.parent / "99-sysctl.conf"
        alias.symlink_to(self.master)
        manual = self.root / "run/sysctl.d/70 other.conf"
        manual.parent.mkdir()
        manual.write_text("net.core.default_qdisc=fq_codel\n")
        self.key("net.core.default_qdisc").write_text("fq_codel\n")
        for args in (["--dry-run", "--prefer-fq"], ["--status"], ["--prefer-fq"]):
            out = self.call(*args)
            self.assertEqual(out.count(f"{self.master}:2"), 1)
            self.assertIn(f"{manual}:1", out)
            self.assertNotIn(str(alias), out)
        self.assertNotIn("default_qdisc", self.conf.read_text())
        alias.unlink()
        alias.symlink_to(self.conf)
        previous = self.conf.read_bytes()
        self.call()
        self.assertEqual(previous, self.conf.read_bytes())

    def test_mq_children_status_and_no_implicit_replacement(self):
        (self.root / "qdisc").write_text(MQ)
        self.call()
        for args in [("--status",), ("--diagnose",), ("--verify",)]:
            out = self.call(*args)
            self.assertIn("net.ipv4.tcp_mtu_probing = 1", out)
            self.assertIn("可见子队列 2，使用 fq 的有 1", out)
            self.assertIn("fq_codel 0: parent :2", out)
            self.assertIn("附加队列  qdisc clsact", out)
            self.assertFalse(self.writes)
        out = self.call("--fq-interface", "eth0", "--prefer-fq", code=1)
        self.assertIn("mq 多队列", out)
        self.assertFalse(self.writes)
        self.assertEqual((self.root / "qdisc").read_text(), MQ)

    def test_prefer_fq_is_opt_in_and_only_changes_default(self):
        q = self.key("net.core.default_qdisc")
        q.write_text("fq_codel\n")
        iface = self.root / "qdisc"
        live = "qdisc fq_codel 0: root refcnt 2 limit 10240p\n"
        iface.write_text(live)
        self.call()
        self.assertEqual(q.read_text(), "fq_codel\n")
        self.assertNotIn("default_qdisc", self.conf.read_text())
        out = self.call("--dry-run", "--prefer-fq")
        self.assertIn("fq_codel -> fq", out)
        self.assertFalse(self.writes)
        self.call("--prefer-fq")
        self.assertFalse(any(w.startswith("tc ") for w in self.writes))
        self.assertEqual(iface.read_text(), live)
        self.assertEqual(q.read_text(), "fq\n")
        self.assertIn("net.core.default_qdisc = fq\n", self.conf.read_text())
        ids = self.ids()
        self.call("--prefer-fq")
        self.assertEqual(self.ids(), ids)
        self.call("--restore")
        self.assertEqual(q.read_text(), "fq_codel\n")

    def test_prefer_fq_keeps_custom_and_unavailable_defaults(self):
        q = self.key("net.core.default_qdisc")
        (self.mocks / "modprobe").write_text("#!/bin/sh\nexit 1\n")
        for initial in ("fq_codel", "cake", "htb", "mq"):
            q.write_text(initial + "\n")
            out = self.call("--prefer-fq")
            if initial == "fq_codel":
                self.assertIn("未确认可用的 fq", out)
            self.assertEqual(q.read_text().strip(), initial)
            self.assertNotIn("default_qdisc", self.conf.read_text())
            self.call("--restore")

    def preview(self, *args, code=0):
        def snapshot():
            return {
                p.relative_to(self.root): (
                    p.stat().st_mode, p.stat().st_mtime_ns,
                    p.read_bytes() if p.is_file() else None,
                )
                for p in self.root.rglob("*") if p != self.log
            }

        before = snapshot()
        out = self.call("--restore-preview", *args, code=code)
        self.assertEqual(snapshot(), before)
        self.assertFalse(self.writes)
        return out

    def test_preview_empty_invalid_and_multi_step(self):
        self.assertIn("没有可自动恢复", self.preview(code=1))
        self.assertFalse(self.backups.parent.exists())
        starting = self.current()
        for value in ("4", "8", "16"):
            self.call("--buffer-mib", value)
        first, second, third = self.ids()
        single = self.preview()
        self.assertIn(third, single)
        self.assertNotIn(second, single)
        self.assertIn("16777216 -> 8388608", single)
        partial = self.preview(second)
        self.assertNotIn(first, partial)
        self.assertIn("8388608 -> 4194304", partial)
        chain = self.preview(first)
        self.assertLess(chain.index(third), chain.index(second))
        self.assertLess(chain.index(second), chain.index(first))
        self.assertIn("将删除本次新增文件", chain)
        self.preview("v22-20000101-000000-0000", code=1)
        self.call("--restore", first)
        self.assertEqual(self.current(), starting)
        self.assertFalse(self.conf.exists())

    def test_preview_conflicts_and_apply_recheck(self):
        self.call()
        self.preview()
        self.conf.write_text(self.conf.read_text() + "# manual\n")
        self.key("net.core.wmem_max").write_text("777777\n")
        self.key("net.core.rmem_max").write_text("888888\n")
        for out in (self.preview(code=1), self.call("--restore", code=1)):
            self.assertIn(f"回滚冲突 {self.conf}", out)
            self.assertIn("net.core.rmem_max 当前 [888888]", out)
            self.assertIn("net.core.wmem_max 当前 [777777]", out)
            self.assertIn("快照 [16777216]，目标 [212992]", out)
        self.assertFalse(self.writes)
        self.assertIn("# manual", self.conf.read_text())

    def test_preview_detects_conflict_only_in_older_record(self):
        self.call("--buffer-mib", "8")
        oldest = self.ids()[0]
        self.call("--buffer-mib", "16")
        self.key("net.ipv4.tcp_congestion_control").write_text("custom\n")
        self.preview()
        out = self.preview(oldest, code=1)
        self.assertIn("回滚冲突 net.ipv4.tcp_congestion_control", out)
        self.assertIn(f"预览停止在 {oldest}", out)

    def test_preview_openrc_and_live_queue(self):
        self.alpine()
        (self.root / "boot").unlink()
        (self.root / "qdisc").write_text(PFIFO)
        self.call("--fq-interface", "eth0")
        out = self.preview()
        self.assertIn("撤销本次新增的 sysctl 开机启动项", out)
        self.assertIn("fq -> pfifo_fast", out)
        self.assertTrue((self.root / "boot").is_file())
        (self.root / "qdisc").write_text("qdisc cake 101: root\n")
        self.assertIn("回滚冲突 eth0", self.preview(code=1))

    def test_preview_missing_before_image(self):
        self.call()
        (self.backups / self.ids()[0] / "dropin.before.absent").unlink()
        self.assertIn("快照文件不完整", self.preview(code=1))


if __name__ == "__main__":
    unittest.main(verbosity=2)
