"""Observe only the temporary Windows QA application. No addresses are stored."""
import argparse
import ipaddress
import json
import os
import time
from pathlib import Path

import psutil


def start():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--stock", action="store_true", help="Observe the separate, unmodified network control")
    cli.add_argument("--pid", type=int, help="Restrict the observation to one QA process")
    args = cli.parse_args()
    expected = ipaddress.ip_address(os.environ["ZELUNA_QA_ADDR"])
    folder = "zeluna-verify-opt" if args.stock else "zeluna-direct-qa"
    main = Path(__file__).resolve().parents[1] / "build" / folder / "build" / "windows"
    limit = time.monotonic() + 300
    process = None
    while not process and time.monotonic() < limit:
        for candidate in psutil.process_iter(["name"]):
            if args.pid is not None and args.pid != candidate.pid:
                continue
            if (candidate.info.get("name") or "").lower() != "zeluna.exe":
                continue
            try:
                if main in Path(candidate.exe()).resolve().parents:
                    process = candidate
                    break
            except (psutil.NoSuchProcess, psutil.AccessDenied):
                continue
        if not process:
            if args.pid is not None:
                raise SystemExit("Expected QA process is absent or not a local observer")
            time.sleep(0.4)
    if not process:
        raise SystemExit("QA process not found")
    stats = dict(samples=0, direct=0, other=0, loopback=0, max_parallel=0, errors=0)
    seen = set()
    started = last = time.monotonic()
    sampled_at = 0
    stats.update(min_free_mib=None, peak_player_mib=0, peak_sample_gap_ms=0,
                 synthetic=0, external_loopback=0, stock=args.stock)
    # Machine pressure can affect frame capture and clock scheduling.
    # Collect only aggregate counts and the isolated player's working set.
    previous = started

    def show(stage, **details):
        print(json.dumps(dict(stage=stage, ms=round(1000*(time.monotonic()-started)), **stats, **details)), flush=True)

    show("observing")
    while process.is_running():
        try:
            now = time.monotonic()
            stats["peak_sample_gap_ms"] = max(stats["peak_sample_gap_ms"], round((now - previous) * 1000))
            previous = now
            if now - sampled_at >= 1:
                sampled_at = now
                free = psutil.virtual_memory().available // (1 << 20)
                player = process.memory_info().rss // (1 << 20)
                stats["free_mib"] = free
                stats["min_free_mib"] = free if stats["min_free_mib"] is None else min(stats["min_free_mib"], free)
                stats["peak_player_mib"] = max(stats["peak_player_mib"], player)
            active = 0
            connections = process.net_connections(kind="tcp")
            listeners = {c.laddr.port for c in connections if c.status == psutil.CONN_LISTEN}
            pairs = {(c.laddr, c.raddr) for c in connections if c.raddr}
            for conn in connections:
                if not conn.raddr or conn.status != psutil.CONN_ESTABLISHED:
                    continue
                loop = ipaddress.ip_address(conn.raddr.ip).is_loopback
                if not loop:
                    active += 1
                fingerprint = (conn.laddr, conn.raddr)
                if fingerprint not in seen:
                    seen.add(fingerprint)
                    if loop:
                        stats["loopback"] += 1
                        # Native decoder -> its own loopback relay is normal.
                        # Flag connections to any other local service, including
                        # a proxy. Do not record ports, process names or hosts.
                        if conn.raddr.port not in listeners and conn.laddr.port not in listeners and (
                            conn.raddr, conn.laddr
                        ) not in pairs:
                            stats["external_loopback"] += 1
                    elif ipaddress.ip_address(conn.laddr.ip) == expected and ipaddress.ip_address(conn.raddr.ip).is_global:
                        stats["direct"] += 1
                    else:
                        stats["other"] += 1
                        peer = ipaddress.ip_address(conn.raddr.ip)
                        if peer in ipaddress.ip_network("198.18.0.0/15"):
                            stats["synthetic"] += 1
                        show(
                            "other_path",
                            family=peer.version,
                            expected_local=ipaddress.ip_address(conn.laddr.ip) == expected,
                            global_peer=peer.is_global,
                            peer_synthetic=peer in ipaddress.ip_network("198.18.0.0/15"),
                            service={443: "https", 80: "http"}.get(conn.raddr.port, "other"),
                        )
            stats["max_parallel"] = max(active, stats["max_parallel"])
            stats["samples"] += 1
        except psutil.NoSuchProcess:
            break
        except (psutil.Error, OSError):
            if not process.is_running():
                break
            stats["errors"] += 1
        if time.monotonic()-last >= 15:
            last = time.monotonic()
            show("sample")
        time.sleep(0.075 if args.pid is not None else 0.16)
    show("finished")
    if args.stock:
        return 0 if stats["samples"] and not stats["errors"] else 1
    return 0 if stats["direct"] and not (
        stats["other"] or stats["external_loopback"] or stats["errors"]
    ) else 1


if __name__ == "__main__":
    raise SystemExit(start())
