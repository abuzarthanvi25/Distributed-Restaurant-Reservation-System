#!/usr/bin/env python3
"""Read-only deployment checks. Exit nonzero unless every requested check passes."""
import argparse
import json
import socket
import sys
import urllib.error
import urllib.request

DEFAULT_HOSTS = {
    "web": "10.2.1.28", "broker": "10.2.1.29", "database": "10.2.1.30",
    "worker_a": "10.2.1.31", "worker_b": "10.2.1.32",
}


def tcp_check(host, port, timeout):
    with socket.create_connection((host, port), timeout=timeout):
        return True


def worker_check(url, timeout):
    try:
        response = urllib.request.urlopen(url, timeout=timeout)
    except urllib.error.HTTPError as error:
        response = error
    with response:
        report = json.load(response)
    workers = report.get("workers", {})
    # A standby AMQP subscription is healthy even while another worker is active.
    return (report.get("status") == "UP"
            and workers.get("expected", 0) > 0
            and workers.get("ready") == workers.get("expected")
            and report.get("outbox", {}).get("ready") is True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--timeout", type=float, default=3)
    for role, host in DEFAULT_HOSTS.items():
        parser.add_argument("--" + role.replace("_", "-"), default=host)
    args = parser.parse_args()
    if args.timeout <= 0:
        parser.error("timeout must be positive")
    checks = [(role + " SSH", lambda h=host: tcp_check(h, 22, args.timeout))
              for role, host in ((r, getattr(args, r)) for r in DEFAULT_HOSTS)]
    checks += [
        ("MySQL TCP", lambda: tcp_check(args.database, 3306, args.timeout)),
        ("RabbitMQ TCP", lambda: tcp_check(args.broker, 5672, args.timeout)),
        ("Tomcat TCP", lambda: tcp_check(args.web, 8080, args.timeout)),
        ("worker A consumers and outbox", lambda: worker_check(
            f"http://{args.worker_a}:8090/health", args.timeout)),
        ("worker B consumers and outbox", lambda: worker_check(
            f"http://{args.worker_b}:8090/health", args.timeout)),
    ]
    passed = True
    for name, check in checks:
        try:
            ok = check()
            detail = "" if ok else " (readiness conditions unmet)"
        except (OSError, ValueError, TypeError) as error:
            ok, detail = False, f" ({error})"
        print(f"{'PASS' if ok else 'FAIL'} {name}{detail}")
        passed = passed and ok
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
