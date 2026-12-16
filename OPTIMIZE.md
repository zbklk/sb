# VPS 网络优化脚本 2.2.0

[optimize.sh](optimize.sh) 保持单文件，支持 Linux 上的 POSIX sh。运行时不需要 Python。脚本不自动安装软件、更换内核、重启主机或重载整套系统参数。

## 下载和升级

老用户仍可使用原地址。可先在 root 的工作目录下载、检查语法和版本，再预览本机计划。

```sh
wget -O optimize.sh.new https://raw.githubusercontent.com/zbklk/sb/refs/heads/main/optimize.sh &&
sh -n optimize.sh.new &&
[ "$(sh optimize.sh.new --version)" = 2.2.0 ] &&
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
| `sh optimize.sh --status` | 查看当前参数、系统可见资源和用于选档的资源 |
| `sh optimize.sh --dry-run` | 只读预览，未加载的模块和写权限在正式执行时确认 |
| `sh optimize.sh --bandwidth 400 --rtt 90 --dry-run` | 按单流有效带宽 400 Mbps 和实际 RTT 90 ms 估算 |
| `sh optimize.sh --profile small --no-limits` | 选择 small 并跳过系统文件句柄参数 |
| `sh optimize.sh --verify` | 逐项核对运行值，空文件、无有效参数及异常标记均不能通过 |
| `sh optimize.sh --list-backups` | 以 root 查看快照 ID、档位与恢复状态 |
| `sh optimize.sh --restore` | 恢复最近一次实际发生变更前的状态 |
| `sh optimize.sh --restore ID` | 将 ID 替换为列表中的完整编号。从最新记录开始逐一撤销，含指定记录 |

`--restore`、`--status`、`--diagnose`、`--verify` 和 `--list-backups` 互斥，也不能与 `--dry-run` 混用。退出码 0 表示成功，1 表示执行失败或配置冲突，2 表示参数错误，3 表示因容器或只读挂载已跳过写入。调用方应检查退出码。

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

## 改动范围

- 独立 Linux 虚拟机可直接使用自动模式。识别为容器或检测到只读 `/proc/sys` 挂载时只做诊断。脚本不尝试绕过宿主机限制。
- 使用已有 `sysctl` 和常见系统工具。`modprobe`、`ss`、`tc` 缺失时相关功能降级。显式修改网卡需要 `tc`。Alpine 正在运行的内核与磁盘同类模块不匹配时停止正式调优。
- 识别 `/etc/sysctl.conf`、`/etc/sysctl.d/`、`/run/sysctl.d/` 中由管理员直接指定的键并跳过。保留非标准拥塞算法和已有自定义队列。默认不改 Keepalive、TCP Fast Open、本地临时端口范围、登录环境或服务的文件句柄软硬限制。`fs.file-max` 只在低于目标时增加。
- 默认只考虑在可用时从 cubic 或 reno 切换到 BBR。默认队列和网卡实际根队列分别检查。仅显式指定 `--fq-interface eth0` 才会尝试切换该网卡上可识别的原生单一 pfifo_fast。保留已有 fq，拒绝替换 MQ、HTB、CAKE 或复合队列。切换仅运行时有效，可能短暂掉包，建议先保留云控制台。
- 常规持久化使用 `/etc/sysctl.d/99-zz-vps-optimize.conf`。OpenRC 仅在启动脚本显示只读主配置时回退到主文件的受管块。升级时会核对旧版重复块，遇到不匹配、标记不完整或无法确认归属的配置会停止。
- 2.1.x 遗留的 PAM、systemd 和登录脚本配置会提示并原样保留。新版停止写入的旧版 TCP 参数可能仍在当前内核生效，重启后的值取决于系统其余配置。`--no-limits` 不会自动撤销旧版已设置的上限。

## 失败处理和回滚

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
