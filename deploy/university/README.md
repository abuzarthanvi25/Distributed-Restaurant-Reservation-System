# GatherSeat — University Multi-VM Deployment Guide (Ubuntu 24.04)

This directory contains native `systemd` service templates, low-resource MySQL and RabbitMQ configurations, environment variable examples, safe database lifecycle scripts, and a cluster health-check script tailored for the university Ubuntu 24.04 KVM environments (~1 vCPU, ~1.9 GiB RAM, ~3.4 GB free disk, 0 swap).

> **Local development remains unchanged:** Keep using the root [compose.yaml](../../compose.yaml) for local Windows/macOS development and isolated integration testing. These files are strictly for constrained university VMs where Docker images and on-VM builds would exceed the 3.4 GB disk limit.

---

## 1. Directory Contents

| File | Purpose |
|---|---|
| `mysql/99-gatherseat.cnf` | Low-memory, low-disk MySQL configuration (`innodb_buffer_pool_size=256M`, `performance_schema=OFF`, `skip-log-bin`, `max_connections=60`). |
| `rabbitmq/rabbitmq.conf` | Low-memory RabbitMQ configuration (`vm_memory_high_watermark.relative=0.25`, `disk_free_limit.absolute=300MB`, `heartbeat=30`). |
| `systemd/gatherseat-web.service` | Hardened `systemd` unit for Apache Tomcat 11 + Java (`MemoryMax=550M`, reads `/etc/gatherseat/web.env`). |
| `systemd/gatherseat-worker.service` | Hardened `systemd` unit for the Erlang/OTP worker (`MemoryMax=256M`, reads `/etc/gatherseat/worker.env`). |
| `env/web.env.example` | Placeholder environment template for `gatherseat-web.service` (no real secrets). |
| `env/worker.env.example` | Placeholder environment template for `gatherseat-worker.service` (configurable host IPs and restaurant IDs). |
| `env/db-admin.env.example` | Placeholder environment template for database backup, fresh init, and upgrade scripts. |
| `scripts/backup-db.sh` | Verified gzipped `mysqldump` (`--single-transaction --routines --triggers --events`) with free-disk check, `gzip -t` + completion footer validation, and retention rotation. |
| `scripts/init-fresh-db.sh` | Fresh empty-database bootstrap (refuses if any tables already exist; requires explicit operator confirmation). |
| `scripts/upgrade-db.sh` | Existing-database migration wrapper (refuses empty DBs and `PARTIAL` states; checks local app services are stopped; creates & verifies a backup BEFORE calling `db/migrate.py`). |
| `scripts/healthcheck-cluster.sh` | Configurable cluster health verifier for web `/api/health`, one or more Erlang `/health` endpoints, and optional `db/migrate.py --status`. |
| `build-ubuntu24-erlang-release.Dockerfile` | Optional local builder to produce an Ubuntu 24.04 (`glibc 2.39`) self-contained OTP 27+ release tarball if a VM's pre-installed Erlang is `< 27`. |

---

## 2. Step 0 — Inspect Existing University VMs First (Do Not Blindly Replace Runtimes)

Java and/or Erlang may already be installed on the university environments. **Inspect every target VM first** before installing or replacing any package:

```bash
# Resource, OS, glibc, and firewall check
df -h / && free -h && nproc
lsb_release -a && ldd --version | head -n 1
ss -tulnp && sudo ufw status verbose

# Check pre-installed Java, Erlang, MySQL, RabbitMQ, and Python
command -v java && java -version || echo "java not installed"
command -v erl && erl -eval 'io:format("OTP ~s~n", [erlang:system_info(otp_release)]), halt().' -noshell || echo "erl not installed"
command -v mysqld && mysqld --version || echo "mysql not installed"
command -v rabbitmqctl && sudo rabbitmqctl version || echo "rabbitmq not installed"
python3 --version
```

### Required Runtime Versions (Verified Against Repository Source)

| Component | Required Version | Reuse Existing Install? |
|---|---|---|
| **Java** | **JDK / JRE 21+** (`pom.xml`: `maven.compiler.release=21`) | **Yes.** If `java -version` already reports 21+, reuse it (set `JAVA_HOME` in `web.env` only if multiple JVMs exist). Only install `openjdk-21-jre-headless` if Java is missing or `< 21`. |
| **Apache Tomcat** | **11.0.x** (Jakarta Servlet 6.1 / WebSocket 2.2) | Ubuntu 24.04 `apt` ships `tomcat10` (incompatible). Extract official Apache Tomcat 11 tarball (~14 MB) to `/opt/tomcat11` if Tomcat 11 is not already present. |
| **Erlang/OTP** | **OTP 27+** (`gw_db.erl` / `gw_health.erl` use stdlib `json:encode/decode`, introduced in OTP 27) | **Yes if OTP >= 27.** If pre-installed `erl` is already 27+, do not replace it. If it is `< 27` (e.g., Ubuntu's default 25.3), keep the system Erlang untouched and deploy a self-contained Ubuntu 24.04 release built off-VM (see Section 8). |
| **MySQL** | **8.4 LTS** recommended (matches verified Docker/CI test suite) | If MySQL 8.4 is already installed, reuse it. Otherwise install MySQL 8.4 via official MySQL Ubuntu 24.04 APT repo. *(MySQL 8.0 supports all used SQL features as a fallback only if external repos are blocked; run full test suite before demo.)* |
| **RabbitMQ** | **4.x** recommended (or Ubuntu 24.04 `3.12+`) | Reuse existing RabbitMQ if installed. All features used (durable topic exchanges, classic durable queues, `amq.rabbitmq.reply-to`, prefetch 1, publisher confirms, `mandatory=true`) work on 3.12+ and 4.x. |
| **Python 3** | **3.10+** + `mysql-connector-python` | Needed on the DB admin host to run `db/migrate.py`. |

---

## 3. Configurable Host Placement & Networking

None of the scripts or templates hardcode a fixed VM assignment. Set `<MYSQL_HOST_IP>`, `<RABBITMQ_HOST_IP>`, and `<ERLANG_WORKER_HOST_IP>` in each host's `/etc/gatherseat/*.env` file according to the team's chosen layout.

### Recommended 2-VM Layout (Matches Project Architecture)

| Role | Example Host | Services | Estimated Steady RAM |
|---|---|---|---|
| **Web + Broker + Worker A** | `10.2.1.28` | Tomcat 11 (`:8080`), RabbitMQ (`:5672`), Erlang Worker A (`:8090`, restaurants `1,2,3`) | ~0.95–1.05 GiB / 1.9 GiB |
| **Database + Worker B** | `10.2.1.29` | MySQL 8.4 (`:3306`), Erlang Worker B (`:8090`, restaurants `4,5,6`) | ~0.65–0.75 GiB / 1.9 GiB |
| *(Optional)* **Test / Demo Runner** | `10.2.1.30` | Python test suite (`tests/`) — keeps load tests off VM1/VM2 | Low (on-demand) |

> **Alternative 3-VM layout:** If the team later decides to isolate RabbitMQ on a third VM (`10.2.1.30`), simply point `GATHERSEAT_AMQP_HOST` in `web.env` and both `worker.env` files to `10.2.1.30`.

### Required Network Ports (OpenVPN Private Subnet Only)

| Service | Port | Bind / Reachability |
|---|---|---|
| Tomcat 11 (`gatherseat-web`) | `8080/tcp` | HTTP + WebSocket (`/ws/events`) reachable from browsers over OpenVPN |
| RabbitMQ AMQP | `5672/tcp` | Reachable from web host and all Erlang worker hosts |
| RabbitMQ Management *(optional)* | `15672/tcp` | Only if `rabbitmq_management` is enabled for inspection |
| Erlang Worker Health | `8090/tcp` | Polled by web host `/api/health` and `healthcheck-cluster.sh` |
| MySQL | `3306/tcp` | Bound to MySQL host's private VPN IP; reachable from web host, Erlang worker hosts, and DB admin host |
| Erlang `epmd` | `4369/tcp` | Keep local-only unless Erlang distribution clustering is explicitly configured |

---

## 4. Resource-Saving Host Configuration (1.9 GiB RAM, 3.4 GB Disk, 0 Swap)

1. **Cap systemd journald disk usage on every VM:**
   ```bash
   sudo mkdir -p /etc/systemd/journald.conf.d
   printf '[Journal]\nSystemMaxUse=100M\n' | sudo tee /etc/systemd/journald.conf.d/99-gatherseat.conf
   sudo systemctl restart systemd-journald
   ```
2. **Always clean APT caches immediately after any install:**
   ```bash
   sudo apt-get clean && sudo rm -rf /var/lib/apt/lists/*
   ```
3. **Never build Maven or Erlang releases on the 3.4 GB VMs.** Build `ROOT.war` and the Erlang release tarball locally and copy only the finished artifacts via `scp`.
4. **Apply the provided service configs:**
   - MySQL host: copy `deploy/university/mysql/99-gatherseat.cnf` → `/etc/mysql/mysql.conf.d/99-gatherseat.cnf`, update `bind-address` to the MySQL VM's private VPN IP, then restart `mysql`.
   - RabbitMQ host: copy `deploy/university/rabbitmq/rabbitmq.conf` → `/etc/rabbitmq/rabbitmq.conf`, restart `rabbitmq-server`, and create the `gatherseat` AMQP user:
     ```bash
     sudo rabbitmqctl add_user gatherseat '<STRONG_AMQP_PASSWORD>'
     sudo rabbitmqctl set_permissions -p / gatherseat '.*' '.*' '.*'
     ```

---

## 5. Safe Database Initialization vs. Existing Database Upgrades

Create `/etc/gatherseat/db-admin.env` from `deploy/university/env/db-admin.env.example` (`chmod 600`, owned by `root`).

### Create Least-Privilege MySQL Application User (MySQL Host)

Grant only the hosts that need access (replace `<WEB_OR_WORKER_IP>` with your actual VM IP(s)):

```sql
CREATE DATABASE IF NOT EXISTS gatherseat CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;
CREATE USER IF NOT EXISTS 'gatherseat'@'127.0.0.1' IDENTIFIED BY '<STRONG_APP_PASSWORD>';
CREATE USER IF NOT EXISTS 'gatherseat'@'<WEB_OR_WORKER_IP>' IDENTIFIED BY '<STRONG_APP_PASSWORD>';
GRANT SELECT, INSERT, UPDATE, DELETE, EXECUTE ON gatherseat.* TO 'gatherseat'@'127.0.0.1';
GRANT SELECT, INSERT, UPDATE, DELETE, EXECUTE ON gatherseat.* TO 'gatherseat'@'<WEB_OR_WORKER_IP>';
FLUSH PRIVILEGES;
```

### A. Fresh Empty Database Only

Always preview with `--dry-run` first:

```bash
./deploy/university/scripts/init-fresh-db.sh --env-file /etc/gatherseat/db-admin.env --with-demo-seed --dry-run
./deploy/university/scripts/init-fresh-db.sh --env-file /etc/gatherseat/db-admin.env --with-demo-seed
```

- **Safety:** `init-fresh-db.sh` queries `information_schema.TABLES` and **refuses (exit 2)** if the database already contains any table.
- Loads `gatherseat_schema.sql` → `booking_commands.sql` → `sample_data.sql` → `005_group_outbox.sql` → `007_floor_plan.sql` → `008_table_choice.sql` → `record_baseline_migrations.sql` (plus repeatable non-destructive `seed_demo_restaurants.sql` when `--with-demo-seed` is passed), then verifies `001`–`008` via `db/migrate.py --status`.

### B. Upgrading an Existing Populated Database

1. Stop `gatherseat-web` and `gatherseat-worker` on **all** hosts first so no open DB connections block DDL with `Waiting for table metadata lock`.
2. Preview first:
   ```bash
   ./deploy/university/scripts/upgrade-db.sh --env-file /etc/gatherseat/db-admin.env --dry-run
   ```
3. Run the controlled upgrade (creates and verifies a gzipped backup BEFORE calling `db/migrate.py --apply`):
   ```bash
   ./deploy/university/scripts/upgrade-db.sh --env-file /etc/gatherseat/db-admin.env
   ```
   - If the database predates `schema_migrations`, `upgrade-db.sh` will refuse and instruct you to run `--baseline-only` first.
   - If a `PARTIAL` migration is detected, `upgrade-db.sh` refuses immediately (exit 2) — never bypass it.

### C. Manual Backup & Rollback

Take an on-demand verified backup anytime:

```bash
./deploy/university/scripts/backup-db.sh --env-file /etc/gatherseat/db-admin.env
```

To roll back after a failed DDL migration (MySQL DDL commits implicitly and cannot `ROLLBACK`):
1. Stop `gatherseat-web` and `gatherseat-worker` on all hosts.
2. Restore the verified backup archive created before the upgrade:
   ```bash
   gzip -t /var/backups/gatherseat/<backup_file>.sql.gz
   gunzip -c /var/backups/gatherseat/<backup_file>.sql.gz | mysql -u root -p gatherseat
   python3 db/migrate.py --status
   ```
3. Restart services and verify health.

---

## 6. Installing Systemd Services & Application Artifacts

### Web Host (`gatherseat-web.service`)
1. Build `ROOT.war` locally (off-VM):
   ```bash
   mvn -f src/gatherseat-web/pom.xml -B clean package -DskipTests
   ```
2. Copy `src/gatherseat-web/target/gatherseat-web-1.0-SNAPSHOT.war` to `/opt/tomcat11/webapps/ROOT.war` (owned by `tomcat:tomcat`, with default Tomcat webapps removed).
3. Copy `deploy/university/env/web.env.example` → `/etc/gatherseat/web.env` (`chown tomcat:tomcat`, `chmod 600`) and fill in host IPs and passwords.
4. Install `deploy/university/systemd/gatherseat-web.service` → `/etc/systemd/system/gatherseat-web.service`, then:
   ```bash
   sudo systemctl daemon-reload
   sudo systemctl enable --now gatherseat-web
   sudo journalctl -u gatherseat-web -n 50 --no-pager
   ```

### Erlang Worker Host(s) (`gatherseat-worker.service`)
1. Deploy the compiled OTP 27+ release into `/opt/gatherseat-worker` (owned by `gatherseat:gatherseat`), ensuring `config/vm.args` has LF line endings.
2. Copy `deploy/university/env/worker.env.example` → `/etc/gatherseat/worker.env` (`chown gatherseat:gatherseat`, `chmod 600`) and configure `GATHERSEAT_DB_HOST`, `GATHERSEAT_AMQP_HOST`, `GATHERSEAT_RESTAURANT_IDS`, and passwords.
3. Install `deploy/university/systemd/gatherseat-worker.service` → `/etc/systemd/system/gatherseat-worker.service`, then:
   ```bash
   sudo mkdir -p /var/lib/gatherseat-worker && sudo chown gatherseat:gatherseat /var/lib/gatherseat-worker
   sudo systemctl daemon-reload
   sudo systemctl enable --now gatherseat-worker
   sudo journalctl -u gatherseat-worker -n 50 --no-pager
   ```

---

## 7. Cluster Verification

Run `healthcheck-cluster.sh` with your actual host URLs (works for 1, 2, or more workers):

```bash
./deploy/university/scripts/healthcheck-cluster.sh \
  --web-url http://<WEB_HOST_IP>:8080/api/health \
  --worker-urls http://<WORKER_A_IP>:8090/health,http://<WORKER_B_IP>:8090/health \
  --check-db --env-file /etc/gatherseat/db-admin.env
```

---

## 8. Optional: Building an Ubuntu 24.04-Compatible Erlang Release Off-VM

Use this **only if** the university VMs do not already have Erlang/OTP 27+ installed (e.g., if `erl` reports OTP 25.3 from Ubuntu's default repo).

> **Why not reuse `src/erlang/Dockerfile`?** `src/erlang/Dockerfile` builds on `erlang:29` (Debian Trixie, glibc 2.41), whereas Ubuntu 24.04 ships glibc 2.39. Building on `ubuntu:24.04` avoids runtime `GLIBC_2.40/2.41` loader errors while leaving `src/erlang/Dockerfile` untouched.

Run on your **local developer machine** (not on a university VM):

```bash
docker build -f deploy/university/build-ubuntu24-erlang-release.Dockerfile \
  -t gatherseat-worker-ubuntu24-builder src/erlang
docker create --name gs-rel-extract gatherseat-worker-ubuntu24-builder
docker cp gs-rel-extract:/out/gatherseat_worker-ubuntu24.tar.gz ./gatherseat_worker-ubuntu24.tar.gz
docker rm gs-rel-extract
```

Then copy `gatherseat_worker-ubuntu24.tar.gz` to each worker VM and extract into `/opt/gatherseat-worker` (runtime libraries needed on Ubuntu 24.04: `libssl3t64 libncurses6 libtinfo6 libstdc++6 libsctp1 ca-certificates`).

---

## 9. Teammate Coordination Notes

- **Mohamed (Erlang):**
  - Current `gw_consumer.erl` does not set `x-single-active-consumer`. Until Mohamed adds active/standby failover, assign **disjoint** `GATHERSEAT_RESTAURANT_IDS` per worker (e.g., Worker A = `1,2,3`, Worker B = `4,5,6`).
  - Once waiting-list handlers and multi-event `gw_outbox` support are merged, rebuild and redeploy the worker release tarball.
- **Abuzar (Java):**
  - Current `ErlangHealthClient.java` polls a single `GATHERSEAT_ERLANG_HEALTH_URL`. For two workers, `/api/health` checks the configured primary worker while `healthcheck-cluster.sh` checks every worker endpoint directly.
  - Once WebSocket event delivery and waiting-list UI/servlets are merged, rebuild `ROOT.war` and restart `gatherseat-web`.
