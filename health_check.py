#!/usr/bin/env python3
"""
health_check.py — Monitor continuo dei nodi del cluster Android LLM
Uso: python3 health_check.py [--config config/cluster.yaml] [--once] [--temps]
"""

import sys
import time
import yaml
import argparse
import subprocess
import requests
from datetime import datetime

try:
    from colorama import Fore, Style, init
    init()
except ImportError:
    class Fore:
        GREEN = RED = YELLOW = CYAN = WHITE = RESET = ""
    class Style:
        BRIGHT = RESET_ALL = ""

def load_config(path: str) -> dict:
    with open(path) as f:
        return yaml.safe_load(f)

def check_node_http(host: str, port: int, timeout: int = 8) -> dict:
    url = f"http://{host}:{port}/v1/models"
    t0 = time.time()
    try:
        r = requests.get(url, timeout=timeout)
        latency = (time.time() - t0) * 1000
        if r.status_code == 200:
            return {"status": "healthy", "latency_ms": round(latency, 1), "models": r.json()}
        return {"status": "error", "code": r.status_code}
    except requests.exceptions.ConnectRefused:
        return {"status": "refused"}
    except requests.exceptions.Timeout:
        return {"status": "timeout"}
    except Exception as e:
        return {"status": "unreachable", "error": str(e)}

def get_node_temperature(host: str, ssh_port: int) -> str:
    """Legge temperatura batteria via SSH (proxy per temperatura dispositivo)."""
    try:
        result = subprocess.run(
            ["ssh", "-p", str(ssh_port), "-o", "ConnectTimeout=5",
             "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=no",
             f"user@{host}",
             "termux-battery-status 2>/dev/null | python3 -c \"import sys,json; d=json.load(sys.stdin); print(d.get('temperature', '?'))\""],
            capture_output=True, text=True, timeout=8
        )
        temp = result.stdout.strip()
        return f"{temp}°C" if temp and temp != "?" else "N/A"
    except Exception:
        return "N/A"

def get_node_load(host: str, ssh_port: int) -> str:
    """Legge CPU load e RAM disponibile via SSH."""
    try:
        result = subprocess.run(
            ["ssh", "-p", str(ssh_port), "-o", "ConnectTimeout=5",
             "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=no",
             f"user@{host}",
             "echo $(grep -m1 'cpu ' /proc/stat | awk '{usage=($2+$4)*100/($2+$4+$5)} END {printf \"%.1f\", usage}')% $(free -m | awk '/^Mem:/{printf \"%dMB free\", $7}')"],
            capture_output=True, text=True, timeout=8
        )
        return result.stdout.strip() or "N/A"
    except Exception:
        return "N/A"

def test_inference(host: str, port: int) -> dict:
    """Test rapido di inferenza."""
    url = f"http://{host}:{port}/v1/chat/completions"
    t0 = time.time()
    try:
        r = requests.post(url, json={
            "model": "test",
            "messages": [{"role": "user", "content": "Reply with only the number 42."}],
            "max_tokens": 10
        }, timeout=30)
        elapsed = time.time() - t0
        if r.status_code == 200:
            data = r.json()
            tokens = data.get("usage", {}).get("completion_tokens", 0)
            return {
                "ok": True,
                "elapsed_s": round(elapsed, 1),
                "tokens": tokens,
                "tok_per_s": round(tokens / elapsed, 1) if elapsed > 0 else 0
            }
        return {"ok": False, "status": r.status_code}
    except Exception as e:
        return {"ok": False, "error": str(e)}

def status_color(status: str) -> str:
    if status == "healthy":
        return f"{Fore.GREEN}✓ healthy{Style.RESET_ALL}"
    elif status in ("timeout", "refused"):
        return f"{Fore.YELLOW}⚠ {status}{Style.RESET_ALL}"
    else:
        return f"{Fore.RED}✗ {status}{Style.RESET_ALL}"

def print_cluster_status(config: dict, show_temps: bool = False, run_inference: bool = False):
    now = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    print(f"\n{Style.BRIGHT}{'═'*65}{Style.RESET_ALL}")
    print(f"{Style.BRIGHT}  Android LLM Cluster Status  —  {now}{Style.RESET_ALL}")
    print(f"{Style.BRIGHT}{'═'*65}{Style.RESET_ALL}")

    healthy_count = 0
    total_count = 0

    for node in config['nodes']:
        if not node['enabled']:
            continue
        total_count += 1
        nid = node['id']
        host = node['host']
        port = node['port']
        ssh_port = node['ssh_port']
        model = node['model']

        result = check_node_http(host, port)
        is_healthy = result['status'] == 'healthy'
        if is_healthy:
            healthy_count += 1

        print(f"\n  {Style.BRIGHT}{nid}{Style.RESET_ALL} ({host}:{port})")
        print(f"    Model:   {Fore.CYAN}{model}{Style.RESET_ALL}")
        print(f"    Status:  {status_color(result['status'])}", end="")

        if is_healthy:
            print(f"  {Fore.WHITE}| latency: {result.get('latency_ms', '?')} ms{Style.RESET_ALL}")
        else:
            print(f"  {Fore.RED}| {result.get('error', '')}{Style.RESET_ALL}")

        if is_healthy and show_temps:
            temp = get_node_temperature(host, ssh_port)
            load = get_node_load(host, ssh_port)
            print(f"    Temp:    {temp}  |  Load: {load}")

        if is_healthy and run_inference:
            print(f"    Inference test: ", end="", flush=True)
            inf = test_inference(host, port)
            if inf.get("ok"):
                print(f"{Fore.GREEN}{inf['tok_per_s']} tok/s{Style.RESET_ALL} ({inf['elapsed_s']}s)")
            else:
                print(f"{Fore.RED}FAILED — {inf.get('error', inf.get('status', '?'))}{Style.RESET_ALL}")

    print(f"\n{Style.BRIGHT}{'─'*65}{Style.RESET_ALL}")
    color = Fore.GREEN if healthy_count == total_count else (Fore.YELLOW if healthy_count > 0 else Fore.RED)
    print(f"  Cluster: {color}{healthy_count}/{total_count} nodes healthy{Style.RESET_ALL}")
    print(f"{Style.BRIGHT}{'═'*65}{Style.RESET_ALL}\n")

    return healthy_count, total_count

def main():
    parser = argparse.ArgumentParser(description="Android LLM Cluster Health Monitor")
    parser.add_argument("--config", default="config/cluster.yaml")
    parser.add_argument("--once", action="store_true", help="Run once and exit")
    parser.add_argument("--temps", action="store_true", help="Also fetch temperatures via SSH")
    parser.add_argument("--inference", action="store_true", help="Run inference benchmark")
    parser.add_argument("--interval", type=int, default=30, help="Check interval in seconds")
    args = parser.parse_args()

    try:
        config = load_config(args.config)
    except FileNotFoundError:
        print(f"Config not found: {args.config}")
        sys.exit(1)

    if args.once:
        healthy, total = print_cluster_status(config, args.temps, args.inference)
        sys.exit(0 if healthy > 0 else 1)

    print(f"Monitoring cluster every {args.interval}s. Press Ctrl+C to stop.")
    try:
        while True:
            print_cluster_status(config, args.temps, args.inference)
            time.sleep(args.interval)
    except KeyboardInterrupt:
        print("\nMonitor stopped.")

if __name__ == "__main__":
    main()
