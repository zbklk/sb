# VPS 网络优化脚本 2.2.1

[optimize.sh](optimize.sh) 保持单文件，支持 Linux 上的 POSIX sh。运行时不需要 Python。脚本不自动安装软件、更换内核、重启主机或重载整套系统参数。

2.2.1 沿用 2.2.0 的选档规则和快照格式。新增只读回滚预览、可选的默认队列偏好、配置来源与多队列明细。原来已稳定运行的主机可以只更新本地脚本文件。下载本身不会改变内核参数。

## 下载和升级

老用户仍可使用原地址。可先在 root 的工作目录下载、检查语法和版本，再预览本机计划。

```sh
wget -O optimize.sh.new https://raw.githubusercontent.com/zbklk/sb/refs/heads/main/optimize.sh &&
sh -n optimize.sh.new &&
[ "$(sh optimize.sh.new --version)" = 2.2.1 ] &&
chmod 755 optimize.sh.new &&
mv -f optimize.sh.new optimize.sh &&
sh optimize.sh --dry-run
```

确认计划后，在需要调优的虚拟机上以 root 执行。已稳定运行的主机也可以只下载新版，先做诊断。

```sh
sh optimize.sh && sh optimize.sh --verify
```

| 命令 | 用途 |
| --- | --- |
| `sh optimize.sh --diagnose` | 检查 BBR、实际网卡队列、TCP 重传段、网卡丢弃、内存、Swap、文件句柄、内核模块和启动加载条件 |
| `sh optimize.sh --status` | 查看运行值、MTU 探测、配置来源、实际根队列与子队列、已存档位及当前资源 |
| `sh optimize.sh --dry-run` | 只读预览，列出管理员配置的文件和行号，以及将从受管文件移除的参数。模块与写权限在正式执行时确认 |
| `sh optimize.sh --prefer-fq --dry-run` | 预览允许把默认 fq_codel 改为 fq 时的整套调优计划 |
| `sh optimize.sh --bandwidth 400 --rtt 90 --dry-run` | 按单流有效带宽 400 Mbps 和实际 RTT 90 ms 估算 |
| `sh optimize.sh --profile small --no-limits` | 选择 small 并跳过系统文件句柄参数 |
| `sh optimize.sh --verify` | 逐项核对运行值及可访问的受管文件快照。完整校验建议以 root 运行 |
| `sh optimize.sh --list-backups` | 以 root 查看快照 ID、档位与恢复状态 |
| `sh optimize.sh --restore-preview` | 只读预览最近一次回滚涉及的文件、内核值、OpenRC 和网卡变更 |
| `sh optimize.sh --restore-preview ID` | 从最新一份逐步模拟到指定记录，包含该记录，遇到冲突停止并列出明细 |
| `sh optimize.sh --restore` | 恢复最近一次实际发生变更前的状态 |
| `sh optimize.sh --restore ID` | 将 ID 替换为列表中的完整编号。从最新记录开始逐一撤销，含指定记录 |

`--restore-preview`、`--restore`、`--status`、`--diagnose`、`--verify` 和 `--list-backups` 互斥。它们不能搭配 `--dry-run` 或调优选项。回滚预览请单独用 `--restore-preview`。

| 退出码 | 含义 |
| --- | --- |
| 0 | 操作成功。没有历史快照时，校验结果只涵盖当前配置和运行值 |
| 1 | 校验失败、配置冲突、操作失败或无法读取指定快照 |
| 2 | 参数错误 |
| 3 | 因容器或只读挂载已跳过写入 |
| 4 | `--verify` 发现运行值符合当前配置，但无法访问快照目录，校验不完整。请以 root 重试，无需放宽目录权限 |

快照目录默认权限为 0700。普通用户执行 `--dry-run` 时，若不能访问快照，脚本会提示跳过该项并继续预览。`--verify` 检出实际运行值不匹配时仍返回 1。网卡队列与启动服务单列显示，参数校验结果不保证网卡或重启后的状态。

## 自动选档

| 有效内存 | 档位 | 基线目标 | 计算上限 |
| --- | --- | ---: | ---: |
| 128 MiB 及以下 | tiny | 4 MiB | 4 MiB |
| 129–256 MiB | tiny | 8 MiB | 8 MiB |
| 257–512 MiB | small | 16 MiB | 16 MiB |
| 513–1024 MiB | standard | 16 MiB | 32 MiB |
| 1025–2048 MiB | balanced | 32 MiB | 64 MiB |
| 2049 MiB 及以上 | balanced-plus | 32 MiB | 64 MiB |
| 手动选择 `--profile performance` | performance | 64 MiB | 128 MiB，仍受内存限制 |

脚本结合可见内存、在线 CPU、CPU 亲和性、cgroup v1/v2 当前层与可见父级的限额选档。`--profile` 可以手动指定档位。输入带宽和 RTT 时，按两倍带宽时延积向上选档，不低于基线。`--buffer-mib` 可指定 4 至 256 的十进制目标，优先于带宽估算，最终受档位与内存双重限制。上表是脚本新设值的目标，不代表预分配内存或实测带宽。现有更高的数值会保留。

## 运行值与重启后的配置

例如，2.2.0 已将 `tcp_wmem` 的上限保存为 32 MiB。之后临时提高到 64 MiB，重新执行脚本时目标为 32 MiB。若没有其他管理员声明接管该项，2.2.1 保留 64 MiB 运行值及原文件中的 32 MiB，并明确报告差异。`--verify` 在两者仍有差异时会返回 1。未由脚本管理的较高值不会自动写入配置。

`--dry-run` 会提示从受管配置移除的项，例如手工接管的键和 2.1.x 迁移中停用的旧设置。移除声明不会立即重设内核值。通过 `--status` 查看同一键的管理员声明，先确认配置来源再决定是否应用。

## 队列选项

| 选项 | 对默认队列的影响 | 对现有网卡的影响 |
| --- | --- | --- |
| 默认执行 | 保留 fq、fq_codel 和自定义队列。原值为 pfifo_fast 时优先尝试 fq | 不直接替换 |
| `--prefer-fq` | 另允许把没有管理员声明的 fq_codel 设为 fq。无法确认模块支持时保留原值 | 不直接替换 |
| `--fq-interface eth0` | 沿用本次调优的默认队列策略 | 仅尝试切换可识别的原生单一 pfifo_fast，已有 fq 保持原样 |

`--prefer-fq` 是调优选项，单独执行时仍会应用整套参数。要先看计划，请加 `--dry-run`。修改 `net.core.default_qdisc` 后，现有网卡可能仍使用原队列。多队列网卡常以 `mq` 为根，实际算法看各子队列。`--status`、`--diagnose` 和 `--verify` 会列出可见子队列和 fq 数量。

## 改动范围

- 独立 Linux 虚拟机可直接使用自动模式。识别为容器或检测到只读 `/proc/sys` 挂载时只做诊断。脚本不尝试绕过宿主机限制。
- 使用已有 `sysctl` 和常见系统工具。`modprobe`、`ss`、`tc` 缺失时相关功能降级。显式修改网卡需要 `tc`。Alpine 正在运行的内核与磁盘同类模块不匹配时停止正式调优。
- 识别 `/etc/sysctl.conf`、`/etc/sysctl.d/`、`/run/sysctl.d/` 中由管理员直接指定的键并跳过。保留非标准拥塞算法和已有自定义队列。默认不改 Keepalive、TCP Fast Open、本地临时端口范围、登录环境或服务的文件句柄软硬限制。`fs.file-max` 只在低于目标时增加。
- 配置来源按文件设备号与 inode 去重，软链接指向同一文件时只列首次扫描的路径，独立声明分别列出。来源提示仅标明脚本会避开的声明，系统的加载顺序仍由发行版与启动服务决定。
- 默认只考虑在可用时从 cubic 或 reno 切换到 BBR。`--fq-interface` 拒绝覆盖 fq_codel、MQ、HTB、CAKE 或复合队列。实时切换可能短暂掉包，建议先保留云控制台。
- 常规持久化使用 `/etc/sysctl.d/99-zz-vps-optimize.conf`。OpenRC 仅在启动脚本显示只读主配置时回退到主文件的受管块。升级时会核对旧版重复块，遇到不匹配、标记不完整或无法确认归属的配置会停止。
- 2.1.x 遗留的 PAM、systemd 和登录脚本配置会提示并原样保留。新版停止写入的旧版 TCP 参数可能仍在当前内核生效，重启后的值取决于系统其余配置。`--no-limits` 不会自动撤销旧版已设置的上限。

## 失败处理和回滚

先用 `sh optimize.sh --list-backups` 查看记录，再用 `sh optimize.sh --restore-preview` 检查最近一份。预览指定范围时，将同一个完整 ID 分别传给 `--restore-preview` 和确认执行时的 `--restore`。

预览只在内存中推算每次撤销后的状态，不创建锁、修改快照或执行写操作。预览不会预留快照，正式操作将重新检查。若同一份快照有多个参数冲突，输出列明当前值、快照中的改后值和回滚目标值。请先核对外部变更。脚本不提供强制覆盖选项。

脚本先保存本次变更的原值，逐项写入并读回，再用同目录临时文件更新配置。遇到失败会尝试撤销本次改动。不会执行全局 `sysctl --system`，也不会卸载已加载的内核模块。

`/var/lib/vps-optimize/backups/` 默认保留最近五个完整新版快照，包含已恢复的记录。无变更的重复执行不消耗快照名额。2.1.x 的旧快照缺少变更后的对照记录，只列出供人工检查，不会自动覆盖现有文件。通过新版完成升级后，首次新版快照可以恢复升级前的旧配置。

回滚时逐个快照做冲突检查。若文件或内核运行值已由其他程序修改，脚本保留当前内容并报告冲突。指定较早快照时，遇到冲突会停止，已完成的较新记录保持已恢复状态。未完成的调优会提示先恢复。缺少 `flock` 时，异常断电留下的锁需要核对 `/var/lib/vps-optimize/lock/pid` 对应任务后再处理。

诊断使用本机累计计数，不发测速流量。开机检查无法证明未来内核一定会加载模块，实际重启后可再运行 `--verify`。

## 开发测试

[隔离测试](tests/test_optimize.py) 使用 Python 标准库，将受管路径映射到测试目录，用模拟命令覆盖内核写入、服务管理与网卡切换。无需 root。

```sh
python3 tests/test_optimize.py
TEST_SHELL=dash python3 tests/test_optimize.py
TEST_SHELL=bash python3 tests/test_optimize.py
TEST_SHELL='busybox ash' python3 tests/test_optimize.py
```

测试覆盖脚本逻辑及错误恢复。真实内核的网络性能、各云厂商启动顺序和链路质量仍需在对应主机上验证。
