#!/usr/bin/env python3
"""
Android LLM Cluster Manager
Orchestrator daemon con load balancing, health check e API gateway compatibile OpenAI.
"""

import asyncio
import json
import logging
import time
import random
import yaml
import aiohttp
from dataclasses import dataclass, field
from typing import Optional
from aiohttp import web

logging.basicConfig(
    level=logging.INFO,
    format='%(asctime)s [%(levelname)s] %(message)s',
    handlers=[
        logging.StreamHandler(),
        logging.FileHandler('/var/log/cluster_manager.log')
    ]
)
log = logging.getLogger(__name__)


@dataclass
class NodeStats:
    active_requests: int = 0
    total_requests: int = 0
    total_tokens: int = 0
    errors: int = 0
    last_latency_ms: float = 0.0
    avg_latency_ms: float = 0.0
    tokens_per_sec: float = 0.0
    temperature: float = 0.0
    last_seen: float = field(default_factory=time.time)
    healthy: bool = True


@dataclass
class Node:
    id: str
    host: str
    port: int
    ssh_port: int
    model: str
    ram_gb: int
    enabled: bool
    stats: NodeStats = field(default_factory=NodeStats)

    @property
    def base_url(self) -> str:
        return f"http://{self.host}:{self.port}"

    @property
    def api_url(self) -> str:
        return f"{self.base_url}/v1"


class ClusterManager:
    def __init__(self, config_path: str = "config/cluster.yaml"):
        with open(config_path) as f:
            self.config = yaml.safe_load(f)

        self.nodes: list[Node] = []
        self.strategy: str = self.config['load_balancing']['strategy']
        self.health_check_interval: int = self.config['load_balancing']['health_check_interval']
        self.timeout: int = self.config['load_balancing']['timeout']
        self._rr_index = 0
        self._session: Optional[aiohttp.ClientSession] = None

        for n in self.config['nodes']:
            if n['enabled']:
                self.nodes.append(Node(
                    id=n['id'], host=n['host'], port=n['port'],
                    ssh_port=n['ssh_port'], model=n['model'],
                    ram_gb=n['ram_gb'], enabled=n['enabled']
                ))
        log.info(f"Loaded {len(self.nodes)} nodes | strategy={self.strategy}")

    async def start(self):
        self._session = aiohttp.ClientSession(
            timeout=aiohttp.ClientTimeout(total=self.timeout)
        )
        asyncio.create_task(self._health_check_loop())
        log.info("Cluster manager started")

    async def stop(self):
        if self._session:
            await self._session.close()

    # ── Health Check ─────────────────────────────────────────────────────────

    async def _health_check_loop(self):
        while True:
            await asyncio.gather(*[self._check_node(n) for n in self.nodes])
            await asyncio.sleep(self.health_check_interval)

    async def _check_node(self, node: Node):
        try:
            t0 = time.time()
            async with self._session.get(f"{node.api_url}/models", timeout=aiohttp.ClientTimeout(total=10)) as resp:
                if resp.status == 200:
                    node.stats.healthy = True
                    node.stats.last_latency_ms = (time.time() - t0) * 1000
                    node.stats.last_seen = time.time()
                else:
                    node.stats.healthy = False
        except Exception as e:
            node.stats.healthy = False
            log.warning(f"Node {node.id} unreachable: {e}")

    # ── Load Balancing ────────────────────────────────────────────────────────

    def _healthy_nodes(self, model: Optional[str] = None) -> list[Node]:
        nodes = [n for n in self.nodes if n.stats.healthy and n.enabled]
        if model:
            filtered = [n for n in nodes if n.model == model]
            return filtered if filtered else nodes
        return nodes

    def pick_node(self, model: Optional[str] = None) -> Optional[Node]:
        candidates = self._healthy_nodes(model)
        if not candidates:
            return None

        if self.strategy == "round_robin":
            node = candidates[self._rr_index % len(candidates)]
            self._rr_index += 1
            return node

        if self.strategy == "least_loaded":
            return min(candidates, key=lambda n: n.stats.active_requests)

        if self.strategy == "random":
            return random.choice(candidates)

        return candidates[0]

    # ── Proxy Request ─────────────────────────────────────────────────────────

    async def proxy_chat(self, request_data: dict) -> dict:
        model = request_data.get("model")
        node = self.pick_node(model)
        if not node:
            raise RuntimeError("No healthy nodes available")

        node.stats.active_requests += 1
        node.stats.total_requests += 1
        t0 = time.time()

        try:
            async with self._session.post(
                f"{node.api_url}/chat/completions",
                json=request_data
            ) as resp:
                result = await resp.json()
                elapsed = (time.time() - t0) * 1000
                node.stats.last_latency_ms = elapsed
                node.stats.avg_latency_ms = (
                    node.stats.avg_latency_ms * 0.9 + elapsed * 0.1
                )
                usage = result.get("usage", {})
                tokens = usage.get("completion_tokens", 0)
                node.stats.total_tokens += tokens
                if elapsed > 0:
                    node.stats.tokens_per_sec = tokens / (elapsed / 1000)
                log.info(
                    f"[{node.id}] {tokens} tokens in {elapsed:.0f}ms "
                    f"({node.stats.tokens_per_sec:.1f} tok/s)"
                )
                return result
        except Exception as e:
            node.stats.errors += 1
            node.stats.healthy = False
            raise
        finally:
            node.stats.active_requests -= 1

    async def proxy_completions(self, request_data: dict) -> dict:
        """Legacy /v1/completions endpoint."""
        model = request_data.get("model")
        node = self.pick_node(model)
        if not node:
            raise RuntimeError("No healthy nodes available")

        node.stats.active_requests += 1
        node.stats.total_requests += 1
        t0 = time.time()
        try:
            async with self._session.post(
                f"{node.api_url}/completions",
                json=request_data
            ) as resp:
                result = await resp.json()
                elapsed = (time.time() - t0) * 1000
                node.stats.last_latency_ms = elapsed
                return result
        except Exception as e:
            node.stats.errors += 1
            node.stats.healthy = False
            raise
        finally:
            node.stats.active_requests -= 1

    # ── Status ────────────────────────────────────────────────────────────────

    def cluster_status(self) -> dict:
        return {
            "cluster": self.config['cluster']['name'],
            "strategy": self.strategy,
            "nodes": [
                {
                    "id": n.id,
                    "host": n.host,
                    "model": n.model,
                    "healthy": n.stats.healthy,
                    "active_requests": n.stats.active_requests,
                    "total_requests": n.stats.total_requests,
                    "total_tokens": n.stats.total_tokens,
                    "errors": n.stats.errors,
                    "avg_latency_ms": round(n.stats.avg_latency_ms, 1),
                    "tokens_per_sec": round(n.stats.tokens_per_sec, 1),
                    "last_seen": n.stats.last_seen,
                }
                for n in self.nodes
            ],
            "healthy_nodes": sum(1 for n in self.nodes if n.stats.healthy),
            "total_nodes": len(self.nodes),
        }

    def available_models(self) -> list[dict]:
        seen = set()
        models = []
        for n in self.nodes:
            if n.model not in seen and n.stats.healthy:
                seen.add(n.model)
                models.append({
                    "id": n.model,
                    "object": "model",
                    "created": int(time.time()),
                    "owned_by": "android-cluster",
                })
        return models


# ── HTTP API Routes ───────────────────────────────────────────────────────────

async def handle_chat(request: web.Request) -> web.Response:
    manager: ClusterManager = request.app['manager']
    try:
        data = await request.json()
        result = await manager.proxy_chat(data)
        return web.json_response(result)
    except RuntimeError as e:
        return web.json_response({"error": {"message": str(e), "type": "service_unavailable"}}, status=503)
    except Exception as e:
        log.error(f"Chat error: {e}")
        return web.json_response({"error": {"message": str(e), "type": "internal_error"}}, status=500)


async def handle_completions(request: web.Request) -> web.Response:
    manager: ClusterManager = request.app['manager']
    try:
        data = await request.json()
        result = await manager.proxy_completions(data)
        return web.json_response(result)
    except Exception as e:
        return web.json_response({"error": str(e)}, status=500)


async def handle_models(request: web.Request) -> web.Response:
    manager: ClusterManager = request.app['manager']
    models = manager.available_models()
    return web.json_response({"object": "list", "data": models})


async def handle_status(request: web.Request) -> web.Response:
    manager: ClusterManager = request.app['manager']
    return web.json_response(manager.cluster_status())


async def handle_health(request: web.Request) -> web.Response:
    manager: ClusterManager = request.app['manager']
    healthy = any(n.stats.healthy for n in manager.nodes)
    status = 200 if healthy else 503
    return web.json_response({"status": "ok" if healthy else "degraded"}, status=status)


async def on_startup(app: web.Application):
    manager = app['manager']
    await manager.start()


async def on_cleanup(app: web.Application):
    manager = app['manager']
    await manager.stop()


def create_app(config_path: str = "config/cluster.yaml") -> web.Application:
    app = web.Application()
    app['manager'] = ClusterManager(config_path)

    app.router.add_post("/v1/chat/completions", handle_chat)
    app.router.add_post("/v1/completions", handle_completions)
    app.router.add_get("/v1/models", handle_models)
    app.router.add_get("/cluster/status", handle_status)
    app.router.add_get("/health", handle_health)

    app.on_startup.append(on_startup)
    app.on_cleanup.append(on_cleanup)
    return app


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser(description="Android LLM Cluster Manager")
    parser.add_argument("--config", default="config/cluster.yaml")
    parser.add_argument("--host", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=11434)
    args = parser.parse_args()

    app = create_app(args.config)
    log.info(f"Starting API Gateway on {args.host}:{args.port}")
    web.run_app(app, host=args.host, port=args.port)
