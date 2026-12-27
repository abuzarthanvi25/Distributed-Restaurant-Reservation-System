"""Explicit environment profiles (`local` vs. `university`) for GatherSeat distributed testing.

Keeps local Docker development settings untouched while adding a dedicated university profile
for the 5 deployed Ubuntu servers (10.2.1.28-32). Requires explicit profile selection and
isolates credentials by profile so tests cannot accidentally hit the wrong database or broker.
Never stores passwords in source code or exposes them in logs/reports.
"""

from dataclasses import dataclass, field
import os
from typing import Dict, List, Optional

VALID_PROFILES = ("local", "university")
UNIVERSITY_DEFAULT_MAX_CONCURRENCY = 2
UNIVERSITY_DEFAULT_DB_TUNNEL_PORT = 13306
UNIVERSITY_DEFAULT_AMQP_TUNNEL_PORT = 25672
RESERVED_LOCAL_DB_PORTS = (3306, 3307)
RESERVED_LOCAL_AMQP_PORTS = (5672, 15672)


def _parse_ints(raw: str, default: List[int]) -> List[int]:
    if not raw:
        return list(default)
    return [int(x.strip()) for x in raw.split(",") if x.strip()]


@dataclass
class ClusterConfig:
    profile: str
    web_base_url: str
    db_host: str
    db_port: int
    db_name: str
    db_user: str
    db_password: str = field(default="", repr=False)
    db_password_env_var: str = "GATHERSEAT_DB_PASSWORD"
    db_ssh_tunnel: bool = False
    db_tunnel_origin: Optional[str] = None
    db_readonly: bool = False
    amqp_host: str = "127.0.0.1"
    amqp_port: int = 5672
    amqp_vhost: str = "/"
    amqp_user: str = "gatherseat"
    amqp_password: str = field(default="", repr=False)
    amqp_password_env_var: str = "GATHERSEAT_AMQP_PASSWORD"
    amqp_ssh_tunnel: bool = False
    amqp_tunnel_origin: Optional[str] = None
    allow_deadline_backdate: bool = False
    node_a_host: str = "127.0.0.1"
    node_a_health_url: str = "http://127.0.0.1:8090/health"
    node_a_restaurants: List[int] = field(default_factory=lambda: [1, 2, 3])
    node_b_host: str = "127.0.0.1"
    node_b_health_url: str = "http://127.0.0.1:8090/health"
    node_b_restaurants: List[int] = field(default_factory=lambda: [4, 5, 6])
    ssh_user: str = "ubuntu"
    http_timeout_sec: float = 15.0
    stress_tiers: List[int] = field(default_factory=lambda: [2])
    concurrent_table_racers: int = 2
    group_competitors: int = 2
    allow_large_stress: bool = False
    allow_fault_injection: bool = False
    manual_faults: bool = True

    @classmethod
    def for_profile(cls, profile: Optional[str]) -> "ClusterConfig":
        """Build a profile-specific configuration. Raises ValueError if profile is missing or invalid."""
        chosen = (profile or os.getenv("GATHERSEAT_TEST_PROFILE", "")).strip().lower()
        if chosen not in VALID_PROFILES:
            raise ValueError(
                "Explicit profile required: pass --profile local or --profile university "
                "(or set GATHERSEAT_TEST_PROFILE=local|university)."
            )

        if chosen == "local":
            node_host = os.getenv("GATHERSEAT_LOCAL_ERLANG_HOST", "127.0.0.1")
            health_port = os.getenv("GATHERSEAT_HEALTH_HOST_PORT", "8090")
            web_port = os.getenv("GATHERSEAT_WEB_HOST_PORT", "8080")
            cfg = cls(
                profile="local",
                web_base_url=os.getenv("GATHERSEAT_LOCAL_WEB_URL", f"http://127.0.0.1:{web_port}").rstrip("/"),
                db_host=os.getenv("GATHERSEAT_LOCAL_DB_HOST", "127.0.0.1"),
                db_port=int(os.getenv("GATHERSEAT_LOCAL_DB_PORT", os.getenv("GATHERSEAT_MYSQL_HOST_PORT", "3307"))),
                db_name=os.getenv("GATHERSEAT_LOCAL_DB_NAME", "gatherseat"),
                db_user=os.getenv("GATHERSEAT_LOCAL_DB_USER", "gatherseat"),
                db_password=os.getenv("GATHERSEAT_DB_PASSWORD", ""),
                db_password_env_var="GATHERSEAT_DB_PASSWORD",
                amqp_host=os.getenv("GATHERSEAT_LOCAL_AMQP_HOST", "127.0.0.1"),
                amqp_port=int(os.getenv("GATHERSEAT_LOCAL_AMQP_PORT", os.getenv("GATHERSEAT_AMQP_HOST_PORT", "5672"))),
                amqp_vhost=os.getenv("GATHERSEAT_LOCAL_AMQP_VHOST", "/"),
                amqp_user=os.getenv("GATHERSEAT_LOCAL_AMQP_USER", "gatherseat"),
                amqp_password=os.getenv("GATHERSEAT_AMQP_PASSWORD", ""),
                amqp_password_env_var="GATHERSEAT_AMQP_PASSWORD",
                node_a_host=node_host,
                node_a_health_url=f"http://{node_host}:{health_port}/health",
                node_a_restaurants=[1, 2, 3],
                node_b_host=node_host,
                node_b_health_url=f"http://{node_host}:{health_port}/health",
                node_b_restaurants=[4, 5, 6],
                http_timeout_sec=float(os.getenv("GATHERSEAT_HTTP_TIMEOUT_SEC", "15")),
                stress_tiers=_parse_ints(os.getenv("GATHERSEAT_LOCAL_STRESS_TIERS", ""), [10, 25, 50, 100]),
                concurrent_table_racers=10,
                group_competitors=5,
                allow_large_stress=True,
                allow_fault_injection=False,
                manual_faults=True,
            )
            cfg.validate_profile_isolation()
            return cfg

        # University 5-server profile: isolated env vars + safe 2-request starting concurrency
        node_a_host = os.getenv("GATHERSEAT_UNIPI_NODE_A_HOST", "10.2.1.31")
        node_b_host = os.getenv("GATHERSEAT_UNIPI_NODE_B_HOST", "10.2.1.32")
        cfg = cls(
            profile="university",
            web_base_url=os.getenv("GATHERSEAT_UNIPI_WEB_URL", "http://10.2.1.30:8080").rstrip("/"),
            db_host=os.getenv("GATHERSEAT_UNIPI_DB_HOST", "10.2.1.29"),
            db_port=int(os.getenv("GATHERSEAT_UNIPI_DB_PORT", "3306")),
            db_name=os.getenv("GATHERSEAT_UNIPI_DB_NAME", "gatherseat"),
            db_user=os.getenv("GATHERSEAT_UNIPI_DB_USER", "gatherseat_app"),
            db_password=os.getenv("GATHERSEAT_UNIPI_DB_PASSWORD", ""),
            db_password_env_var="GATHERSEAT_UNIPI_DB_PASSWORD",
            amqp_host=os.getenv("GATHERSEAT_UNIPI_AMQP_HOST", "10.2.1.28"),
            amqp_port=int(os.getenv("GATHERSEAT_UNIPI_AMQP_PORT", "5672")),
            amqp_vhost=os.getenv("GATHERSEAT_UNIPI_AMQP_VHOST", "gatherseat"),
            amqp_user=os.getenv("GATHERSEAT_UNIPI_AMQP_USER", "gatherseat_app"),
            amqp_password=os.getenv("GATHERSEAT_UNIPI_AMQP_PASSWORD", ""),
            amqp_password_env_var="GATHERSEAT_UNIPI_AMQP_PASSWORD",
            node_a_host=node_a_host,
            node_a_health_url=os.getenv("GATHERSEAT_UNIPI_NODE_A_HEALTH_URL", f"http://{node_a_host}:8090/health"),
            node_a_restaurants=_parse_ints(os.getenv("GATHERSEAT_UNIPI_NODE_A_RESTAURANTS", ""), [1, 2, 3]),
            node_b_host=node_b_host,
            node_b_health_url=os.getenv("GATHERSEAT_UNIPI_NODE_B_HEALTH_URL", f"http://{node_b_host}:8090/health"),
            node_b_restaurants=_parse_ints(os.getenv("GATHERSEAT_UNIPI_NODE_B_RESTAURANTS", ""), [4, 5, 6]),
            ssh_user=os.getenv("GATHERSEAT_UNIPI_SSH_USER", "root"),
            http_timeout_sec=float(os.getenv("GATHERSEAT_HTTP_TIMEOUT_SEC", "15")),
            # Starts safely with only 2 concurrent booking requests; larger tiers require --allow-large-stress
            stress_tiers=[UNIVERSITY_DEFAULT_MAX_CONCURRENCY],
            concurrent_table_racers=UNIVERSITY_DEFAULT_MAX_CONCURRENCY,
            group_competitors=UNIVERSITY_DEFAULT_MAX_CONCURRENCY,
            allow_large_stress=False,
            allow_fault_injection=False,
            manual_faults=True,
        )
        cfg.validate_profile_isolation()
        return cfg

    def enable_db_ssh_tunnel(self, local_port: Optional[int] = None) -> None:
        """Route university MySQL connections through an explicit local SSH tunnel (default 127.0.0.1:13306)."""
        if self.profile != "university":
            raise ValueError(
                "--db-ssh-tunnel is only valid with --profile university "
                "(local Docker already connects directly to 127.0.0.1:3307)."
            )
        port = (
            local_port
            if local_port is not None
            else int(os.getenv("GATHERSEAT_UNIPI_DB_TUNNEL_PORT", str(UNIVERSITY_DEFAULT_DB_TUNNEL_PORT)))
        )
        if port in RESERVED_LOCAL_DB_PORTS:
            raise ValueError(
                f"SSH tunnel port {port} is reserved for local/Docker MySQL {list(RESERVED_LOCAL_DB_PORTS)}; "
                f"use a dedicated forwarded port such as {UNIVERSITY_DEFAULT_DB_TUNNEL_PORT}."
            )
        if not (1024 <= port <= 65535):
            raise ValueError(f"SSH tunnel port must be between 1024 and 65535, got {port}.")
        if not self.db_ssh_tunnel:
            self.db_tunnel_origin = f"{self.db_host}:{self.db_port}"
        self.db_ssh_tunnel = True
        self.db_host = "127.0.0.1"
        self.db_port = port
        self.validate_profile_isolation()

    def enable_amqp_ssh_tunnel(self, local_port: Optional[int] = None) -> None:
        """Route university RabbitMQ connections through an explicit local SSH tunnel (default 127.0.0.1:25672)."""
        if self.profile != "university":
            raise ValueError(
                "--amqp-ssh-tunnel is only valid with --profile university "
                "(local Docker already connects directly to 127.0.0.1:5672)."
            )
        port = (
            local_port
            if local_port is not None
            else int(os.getenv("GATHERSEAT_UNIPI_AMQP_TUNNEL_PORT", str(UNIVERSITY_DEFAULT_AMQP_TUNNEL_PORT)))
        )
        if port in RESERVED_LOCAL_AMQP_PORTS:
            raise ValueError(
                f"AMQP SSH tunnel port {port} is reserved for local/Docker RabbitMQ {list(RESERVED_LOCAL_AMQP_PORTS)}; "
                f"use a dedicated forwarded port such as {UNIVERSITY_DEFAULT_AMQP_TUNNEL_PORT}."
            )
        if not (1024 <= port <= 65535):
            raise ValueError(f"AMQP SSH tunnel port must be between 1024 and 65535, got {port}.")
        if not self.amqp_ssh_tunnel:
            self.amqp_tunnel_origin = f"{self.amqp_host}:{self.amqp_port}"
        self.amqp_ssh_tunnel = True
        self.amqp_host = "127.0.0.1"
        self.amqp_port = port
        self.validate_profile_isolation()

    def enable_db_readonly(self, user: Optional[str] = None) -> None:
        """Use a dedicated least-privilege read-only DB account and enforce read-only test execution."""
        self.db_readonly = True
        if self.profile == "university":
            self.db_user = (user or os.getenv("GATHERSEAT_UNIPI_DB_RO_USER", "gatherseat_ro")).strip()
            self.db_password_env_var = "GATHERSEAT_UNIPI_DB_RO_PASSWORD"
            self.db_password = os.getenv("GATHERSEAT_UNIPI_DB_RO_PASSWORD", "")
        else:
            if user:
                self.db_user = user.strip()
            elif os.getenv("GATHERSEAT_LOCAL_DB_RO_USER"):
                self.db_user = os.getenv("GATHERSEAT_LOCAL_DB_RO_USER", "").strip()
            if os.getenv("GATHERSEAT_LOCAL_DB_RO_PASSWORD"):
                self.db_password_env_var = "GATHERSEAT_LOCAL_DB_RO_PASSWORD"
                self.db_password = os.getenv("GATHERSEAT_LOCAL_DB_RO_PASSWORD", "")

    def validate_profile_isolation(self) -> None:
        """Prevent accidental cross-environment targeting between local loopback and 10.2.1.x university hosts."""
        if self.profile == "local":
            if self.db_ssh_tunnel:
                raise ValueError("--db-ssh-tunnel cannot be enabled on --profile local.")
            if self.amqp_ssh_tunnel:
                raise ValueError("--amqp-ssh-tunnel cannot be enabled on --profile local.")
            for t in (self.db_host, self.amqp_host, self.web_base_url, self.node_a_host, self.node_b_host):
                if "10.2.1." in t:
                    raise ValueError(
                        f"Profile mismatch: --profile local cannot target university host '{t}'. "
                        "Use --profile university explicitly."
                    )
        elif self.profile == "university":
            for t in (self.web_base_url, self.node_a_host, self.node_b_host):
                if "127.0.0.1" in t or "localhost" in t:
                    raise ValueError(
                        f"Profile mismatch: --profile university cannot target local loopback '{t}'. "
                        "Use --profile local explicitly."
                    )
            if self.db_ssh_tunnel:
                if self.db_host != "127.0.0.1":
                    raise ValueError(
                        f"SSH-tunnel mode requires db_host='127.0.0.1' (IPv4 TCP tunnel), got '{self.db_host}'."
                    )
                if self.db_port in RESERVED_LOCAL_DB_PORTS:
                    raise ValueError(
                        f"SSH-tunnel mode refuses local/Docker MySQL port {self.db_port}; "
                        f"use a dedicated forwarded port such as {UNIVERSITY_DEFAULT_DB_TUNNEL_PORT}."
                    )
            else:
                if "127.0.0.1" in self.db_host or "localhost" in self.db_host:
                    raise ValueError(
                        f"Profile mismatch: --profile university cannot target local loopback '{self.db_host}' "
                        "without explicit --db-ssh-tunnel. Use --profile local or pass --db-ssh-tunnel."
                    )
            if self.amqp_ssh_tunnel:
                if self.amqp_host != "127.0.0.1":
                    raise ValueError(
                        f"AMQP SSH-tunnel mode requires amqp_host='127.0.0.1', got '{self.amqp_host}'."
                    )
                if self.amqp_port in RESERVED_LOCAL_AMQP_PORTS:
                    raise ValueError(
                        f"AMQP SSH-tunnel mode refuses local/Docker RabbitMQ port {self.amqp_port}; "
                        f"use a dedicated forwarded port such as {UNIVERSITY_DEFAULT_AMQP_TUNNEL_PORT}."
                    )
            else:
                if "127.0.0.1" in self.amqp_host or "localhost" in self.amqp_host:
                    raise ValueError(
                        f"Profile mismatch: --profile university cannot target local loopback '{self.amqp_host}' "
                        "without explicit --amqp-ssh-tunnel. Use --profile local or pass --amqp-ssh-tunnel."
                    )

    def validate_stress_approval(self) -> None:
        """Require explicit --allow-large-stress before exceeding 2 concurrent requests on university servers."""
        if self.profile == "university" and not self.allow_large_stress:
            too_large = [n for n in self.stress_tiers if n > UNIVERSITY_DEFAULT_MAX_CONCURRENCY]
            if too_large:
                raise PermissionError(
                    f"University profile defaults to at most {UNIVERSITY_DEFAULT_MAX_CONCURRENCY} concurrent "
                    f"booking requests; tiers {too_large} require explicit --allow-large-stress approval."
                )

    def safe_summary(self) -> Dict[str, object]:
        """Return a credential-free configuration summary safe for logs and professor reports."""
        summary: Dict[str, object] = {
            "profile": self.profile,
            "web_base_url": self.web_base_url,
            "db_connection_mode": "ssh-tunnel" if self.db_ssh_tunnel else "direct",
            "db_target": f"{self.db_user}@{self.db_host}:{self.db_port}/{self.db_name}",
            "db_readonly_mode": self.db_readonly,
            "db_password_env_var": self.db_password_env_var,
            "db_password_configured": bool(self.db_password),
            "amqp_connection_mode": "ssh-tunnel" if self.amqp_ssh_tunnel else "direct",
            "amqp_target": f"{self.amqp_user}@{self.amqp_host}:{self.amqp_port} (vhost={self.amqp_vhost})",
            "amqp_password_env_var": self.amqp_password_env_var,
            "amqp_password_configured": bool(self.amqp_password),
            "allow_deadline_backdate": self.allow_deadline_backdate,
            "node_a": {
                "health_url": self.node_a_health_url,
                "restaurants": list(self.node_a_restaurants),
            },
            "node_b": {
                "health_url": self.node_b_health_url,
                "restaurants": list(self.node_b_restaurants),
            },
            "stress_tiers": list(self.stress_tiers),
            "concurrent_table_racers": self.concurrent_table_racers,
            "large_stress_approved": self.allow_large_stress,
            "fault_injection_approved": self.allow_fault_injection,
            "fault_mode": "manual-operator-prompts" if self.manual_faults else "ssh-automated",
        }
        if self.db_ssh_tunnel and self.db_tunnel_origin:
            summary["db_tunnel_origin"] = self.db_tunnel_origin
        if self.amqp_ssh_tunnel and self.amqp_tunnel_origin:
            summary["amqp_tunnel_origin"] = self.amqp_tunnel_origin
        return summary
