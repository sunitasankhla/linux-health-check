# Linux Health Check

A Bash script that checks the health of a Linux server and reports the result as readable text, a log entry, and an **exit code** that cron or a monitoring tool can act on. It needs no dependencies beyond standard Linux tools.

## What it checks

| Check | How | Warning / critical |
|---|---|---|
| **CPU** | load average ÷ number of cores (`/proc/loadavg`, `nproc`) | 70% / 90% |
| **Memory** | `MemAvailable` vs `MemTotal` (`/proc/meminfo`), plus swap | 80% / 90% |
| **Disk** | `df -P` for every real filesystem, plus inode usage | 80% / 90% |
| **Services** | `systemctl is-active`, falling back to a process-name match (`pgrep`) | not running = critical |
| **DNS** | resolves each host with `dig`, `nslookup` or `getent` | cannot resolve = critical |
| **Top processes** | `ps` sorted by CPU | informational |

All thresholds, the service list and the DNS hosts are configurable.

## Exit codes

| Code | Meaning |
|---|---|
| `0` | everything OK |
| `1` | at least one WARNING |
| `2` | at least one CRITICAL |
| `64` | bad usage (unknown option, missing config file) |

## Example output

```
== System ==
[INFO] Host: web01 | OS: Ubuntu 24.04 LTS | Kernel: 6.8.0
[INFO] Uptime: up 12 days, 3 hours

== CPU ==
[OK  ] CPU load 12% of capacity (load avg 0.24 0.30 0.28, 2 cores)

== Memory ==
[OK  ] Memory 46% used (3712 MB of 8023 MB)

== Disk ==
[OK  ] Disk 41% used on /
[WARN] Disk 84% used on /var
[OK  ] Inodes 3% used on /

== Services ==
[OK  ] Service sshd is running
[CRIT] Service nginx is NOT running

== DNS ==
[OK  ] DNS resolves google.com

== Summary ==
Overall status: CRITICAL
```

(Illustrative output; your values will differ.)

## Usage

```bash
git clone https://github.com/<your-username>/linux-health-check.git
cd linux-health-check
chmod +x healthcheck.sh

./healthcheck.sh                 # full report
./healthcheck.sh -q              # only warnings and critical issues
./healthcheck.sh -c my.conf      # use a config file
./healthcheck.sh -h              # help
```

Configuration can come from a config file (copy `healthcheck.conf.example`) or environment variables:

```bash
DISK_WARN=70 SERVICES="sshd nginx" ./healthcheck.sh
```

Each run is appended to `logs/healthcheck.log` (path set by `LOG_FILE`), trimmed to the last 5,000 lines.

## Run it automatically with cron

```bash
crontab -e
```

```
*/15 * * * * /opt/linux-health-check/healthcheck.sh -q -c /opt/linux-health-check/healthcheck.conf >/dev/null 2>&1
```

See `cron.example`. To get emailed on problems, set `ALERT_EMAIL` in the config (requires the `mail` command).

Check the latest status from a script:

```bash
./healthcheck.sh -q >/dev/null; echo $?
```

## Tests

```bash
./tests/run_tests.sh
```

The tests run the script with controlled thresholds and verify the exit codes, the output messages, quiet mode, logging, config loading and error handling (15 checks).

## Design notes

- `set -u` and `set -o pipefail` catch unset variables and failed pipes.
- Memory uses `MemAvailable`, not "free", so the page cache is not counted as used.
- CPU is load average divided by core count, so the same threshold works on a 2-core VM and a 64-core server.
- Disk checks skip `tmpfs`, `devtmpfs`, `squashfs` and `overlay`, and include inodes because a full inode table fails like a full disk.
- The script exits non-zero instead of just printing, so it plugs into cron, Nagios-style checks or CI.

## Troubleshooting guide: what to do on each alert

| Alert | First steps |
|---|---|
| High CPU | `top` / `ps -eo pid,pcpu,comm --sort=-pcpu \| head`; check for runaway processes or cron jobs |
| High memory | `free -m`, `ps -eo pid,pmem,comm --sort=-pmem \| head`; look for leaks, check OOM kills with `dmesg \| grep -i oom` |
| Disk full | `df -h`, then `du -xh / --max-depth=2 \| sort -h \| tail`; check `/var/log`, old backups, `journalctl --vacuum-size=200M` |
| Service down | `systemctl status <svc>`, `journalctl -u <svc> -n 50`, then `systemctl restart <svc>` |
| DNS failure | `cat /etc/resolv.conf`, `dig <host> @<dns-server>`, `ping <dns-server>`, check firewall on port 53 |

## Ideas for improvement

- JSON output for dashboards
- Check open ports and SSL certificate expiry
- Slack or webhook alerts
- A systemd timer as an alternative to cron
- Support for Docker container checks

## License

MIT
