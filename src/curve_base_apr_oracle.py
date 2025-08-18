"""Curve Base APR Oracle Prototype

Goal
-----
Prototype a Curve LP base APR oracle in Python before implementing an on-chain
version. We estimate the *base* APR that comes purely from the organic
increase of a pool's virtual price (i.e. trading fees retained in the pool),
ignoring any external incentive emissions (CRV, gauges, etc.).

Principle
---------
Curve pools expose `get_virtual_price()`, returning an ever (mostly)
non‑decreasing value scaled by 1e18 that tracks the invariant per LP token.
If virtual price at times t0 and t1 is V0 and V1, the simple annualized base
APR over that interval is:

    APR = (V1 / V0 - 1) * (SECONDS_PER_YEAR / (t1 - t0))

This approximates the fee yield assuming linear extrapolation of the observed
growth rate. (A continuously compounded variant uses log returns.)

Data Model
----------
We keep an append‑only JSON Lines file per pool address:

    data/curve_vp_<pool address lowercase>.jsonl

Each line: {"ts": <unix>, "vp": <float virtual price normalized to real units>, "raw": <int raw 1e18>}

We can then compute APR over a trailing window or from an explicit start
timestamp. A future Solidity oracle can mimic this by storing sparse
checkpoints (e.g. once per hour) and computing growth rates on demand.

CLI Usage Examples
------------------
Snapshot current virtual price (pool address required):
  python -m src.curve_base_apr_oracle snapshot --pool 0x<pool>

Compute APR over last 24h (needs prior snapshots):
  python -m src.curve_base_apr_oracle apr --pool 0x<pool> --window 86400

Run a daemon snapshotter every 10 minutes (skips if last snapshot < 9 min old):
  python -m src.curve_base_apr_oracle daemon --pool 0x<pool> --interval 600 --min-interval 540

Inspect stored history stats:
  python -m src.curve_base_apr_oracle stats --pool 0x<pool>

Synthetic demo (no RPC) to validate math:
  python -m src.curve_base_apr_oracle demo-synthetic

Environment
-----------
RPC_URL must be set (.env supported via python-dotenv). Only standard
dependencies already present in requirements.txt are used (web3, click).

Limitations / TODO
------------------
- No pruning/compaction (file may grow). In practice snapshot hourly to keep
  size small ( ~24 * 365 = 8,760 lines/year ).
- No outlier filtering (reorg anomalies / temporary decreases). We log but do
  not discard negative moves.
- No multi-process locking on the JSONL file (simple single-writer model).
- Virtual price scaling assumes 1e18 (true for standard Curve pools).

"""
from __future__ import annotations

import json
import math
import os
import time
from dataclasses import dataclass, replace
from pathlib import Path
from typing import List, Optional, Tuple, Iterable, Dict, Any

import click
from dotenv import load_dotenv
from web3 import Web3

SECONDS_PER_YEAR = 365 * 24 * 60 * 60

ROOT = Path(__file__).resolve().parent.parent
DATA_DIR = ROOT / "data"
ABIS_DIR = ROOT / "abis"


VP_ABI = [
    {
        "name": "get_virtual_price",
        "type": "function",
        "stateMutability": "view",
        "inputs": [],
        "outputs": [{"name": "", "type": "uint256"}],
    }
]


def get_web3() -> Web3:
    rpc = os.getenv("RPC_URL")
    if not rpc:
        raise SystemExit("Missing RPC_URL env variable")
    # Sanitize (handle accidental \r from CRLF or surrounding quotes)
    clean = rpc.strip().strip('"').strip("'").replace("\r", "").replace("\n", "")
    if clean != rpc:
        # Basic stderr print via print; acceptable for now
        print("[warn] Cleaned RPC_URL (removed whitespace/CR/LF)")
    return Web3(Web3.HTTPProvider(clean))


@dataclass
class VPSnapshot:
    ts: int
    vp: float  # normalized (raw / 1e18)
    raw: int
    cum_vp: float  # cumulative integral approximation (sum of previous vp * dt), units: vp * seconds

    def to_json(self) -> str:
        return json.dumps({"ts": self.ts, "vp": self.vp, "raw": self.raw, "cum_vp": self.cum_vp}, separators=(",", ":"))


class CurveBaseAPROracle:
    """In-memory helpers around the JSONL snapshot file for one pool."""

    def __init__(self, pool: str, data_dir: Path = DATA_DIR):
        if not Web3.is_address(pool):
            raise ValueError("Invalid pool address")
        self.pool = Web3.to_checksum_address(pool)
        self.data_dir = data_dir
        self.data_dir.mkdir(parents=True, exist_ok=True)
        self.file_path = self.data_dir / f"curve_vp_{self.pool.lower()}.jsonl"

    # ---------- Persistence ----------
    def append_snapshot(self, snap: VPSnapshot) -> None:
        with self.file_path.open("a", encoding="utf-8") as f:
            f.write(snap.to_json() + "\n")

    def load_history(self, limit: Optional[int] = None) -> List[VPSnapshot]:
        if not self.file_path.exists():
            return []
        snaps: List[VPSnapshot] = []
        with self.file_path.open("r", encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    j = json.loads(line)
                    snaps.append(VPSnapshot(ts=int(j["ts"]), vp=float(j["vp"]), raw=int(j.get("raw", 0)), cum_vp=float(j.get("cum_vp", 0.0))))
                except Exception:
                    continue
        # Ensure chronological order (ascending ts) even if file appended out of order
        snaps.sort(key=lambda s: s.ts)
        # Recompute cumulative integral deterministically
        if snaps:
            cum = 0.0
            fixed: List[VPSnapshot] = []
            fixed.append(replace(snaps[0], cum_vp=0.0))
            for i in range(1, len(snaps)):
                prev = fixed[-1]
                cur = snaps[i]
                dt = max(0, cur.ts - prev.ts)
                cum += prev.vp * dt
                fixed.append(replace(cur, cum_vp=cum))
            snaps = fixed
        if limit is not None and len(snaps) > limit:
            snaps = snaps[-limit:]
        return snaps
        return snaps

    # ---------- Data acquisition ----------
    def snapshot_now(self, w3: Web3) -> VPSnapshot:
        contract = w3.eth.contract(address=self.pool, abi=VP_ABI)
        try:
            raw = int(contract.functions.get_virtual_price().call())
        except Exception as e:  # noqa: BLE001
            msg = str(e)
            if "401" in msg or "Unauthorized" in msg:
                raise RuntimeError(
                    "RPC call unauthorized (401). Likely causes: invalid/expired Infura key, trailing carriage return in .env (Windows CRLF). "
                    "Fix suggestions: 1) Open .env and ensure the RPC_URL line ends exactly at the key (no hidden ^M), 2) run: sed -i -e 's/\r$//' .env, 3) remove surrounding quotes, 4) export RPC_URL again."
                ) from e
            raise
        vp = raw / 1e18
        now = int(time.time())
        history_last = self.load_history(limit=1)
        if history_last:
            prev = history_last[-1]
            dt = max(0, now - prev.ts)
            cum_vp = prev.cum_vp + prev.vp * dt
        else:
            cum_vp = 0.0
        snap = VPSnapshot(ts=now, vp=vp, raw=raw, cum_vp=cum_vp)
        self.append_snapshot(snap)
        return snap

    # ---------- Computation ----------
    def compute_apr(
        self,
        window_seconds: Optional[int] = None,
        start_ts: Optional[int] = None,
        method: str = "simple",
        history: Optional[List[VPSnapshot]] = None,
    ) -> Optional[Dict[str, Any]]:
        """Compute base APR over a window or since a start timestamp.

        Returns a richer metrics dict:
          interval_return        : Simple return over interval (ratio-1)
          linear_apr             : interval_return * (year/dt)  (no intra-year compounding)
          continuous_rate        : ln(ratio)/dt  (per-second instantaneous rate)
          continuous_apr         : exp(continuous_rate*year)-1 (continuous compounding)
          apr (back-compat)      :
             - for method==simple -> linear_apr
             - for method==log    -> continuous_apr (previous behavior produced very large numbers)

        NOTE: Historically we returned 'apr' as linear when method=simple and a compounded value when method=log which was confusing. Keeping backward compatibility but exposing both forms explicitly.
        """
        if history is None:
            history = self.load_history()
        if not history:
            return None
        now = int(time.time())
        if start_ts is not None:
            snaps = [s for s in history if s.ts >= start_ts]
        elif window_seconds is not None:
            cutoff = now - window_seconds
            snaps = [s for s in history if s.ts >= cutoff]
        else:
            snaps = history
        if len(snaps) < 2:
            return None
        first, last = snaps[0], snaps[-1]
        dt = last.ts - first.ts
        if dt <= 0 or first.vp <= 0:
            return None
        ratio = last.vp / first.vp
        interval_return = ratio - 1.0
        linear_apr = interval_return * (SECONDS_PER_YEAR / dt)
        continuous_rate = math.log(ratio) / dt  # per-second instantaneous
        continuous_apr = math.exp(continuous_rate * SECONDS_PER_YEAR) - 1.0
        # Back-compat 'apr' field semantics
        if method == "simple":
            display_apr = linear_apr
        else:  # 'log'
            display_apr = continuous_apr
        # Time-weighted average virtual price over interval via cumulative integral
        # integral approx is (cum_vp_last - cum_vp_first) + first.vp * 0 ? Already included; cum_vp tracks sum(prev.vp*dt) excluding current interval.
        if last.cum_vp >= first.cum_vp:
            twap_num = last.cum_vp - first.cum_vp
            twap = twap_num / dt if dt > 0 else None
        else:
            twap = None
        return {
            "pool": self.pool,
            "t_start": first.ts,
            "t_end": last.ts,
            "seconds": dt,
            "vp_start": first.vp,
            "vp_end": last.vp,
            "ratio": ratio,
            "method": method,
            "apr": display_apr,
            "interval_return": interval_return,
            "linear_apr": linear_apr,
            "continuous_rate_per_sec": continuous_rate,
            "continuous_apr": continuous_apr,
            "raw_growth": last.vp - first.vp,
            "twap_vp": twap,
        }

    def stats(self, history: Optional[List[VPSnapshot]] = None) -> Dict[str, Any]:
        if history is None:
            history = self.load_history()
        if not history:
            return {"count": 0}
        vps = [s.vp for s in history]
        return {
            "count": len(history),
            "first_ts": history[0].ts,
            "last_ts": history[-1].ts,
            "first_vp": history[0].vp,
            "last_vp": history[-1].vp,
            "total_growth": history[-1].vp - history[0].vp,
            "min_vp": min(vps),
            "max_vp": max(vps),
        }


# ---------------- CLI ----------------


def _validate_pool(ctx, param, value):  # noqa: D401
    if value is None:
        raise click.BadParameter("--pool is required")
    cleaned = value.strip().strip('"').strip("'").replace("\r", "").replace("\n", "")
    if cleaned != value:
        value = cleaned
    if not Web3.is_address(value):
        raise click.BadParameter(f"Invalid Ethereum address (after cleaning): {value}")
    return value


@click.group(help="Curve base APR oracle prototype (virtual price growth).")
def cli():  # pragma: no cover
    load_dotenv()


@cli.command()
@click.option("--pool", callback=_validate_pool, required=True, help="Curve pool address (contract exposing get_virtual_price)")
@click.option("--min-interval", type=int, default=0, help="Skip snapshot if last snapshot newer than this many seconds")
def snapshot(pool: str, min_interval: int):
    """Take a snapshot of current virtual price."""
    w3 = get_web3()
    oracle = CurveBaseAPROracle(pool)
    history = oracle.load_history(limit=1)
    if history and min_interval > 0 and (int(time.time()) - history[-1].ts) < min_interval:
        click.echo("Skipping snapshot (min-interval not met)")
        return
    snap = oracle.snapshot_now(w3)
    click.echo(json.dumps({"snapshot": snap.__dict__}, indent=2))


@cli.command()
@click.option("--pool", callback=_validate_pool, required=True)
@click.option("--window", type=int, default=86400, help="Trailing window seconds (default 1d). Ignored if --start-ts provided")
@click.option("--start-ts", type=int, default=None, help="Explicit start timestamp (overrides --window)")
@click.option("--method", type=click.Choice(["simple", "log"]), default="simple", help="Return calculation method")
def apr(pool: str, window: int, start_ts: Optional[int], method: str):
    """Compute APR over a trailing window or since a start timestamp."""
    oracle = CurveBaseAPROracle(pool)
    res = oracle.compute_apr(window_seconds=None if start_ts else window, start_ts=start_ts, method=method)
    if not res:
        click.echo(json.dumps({"error": "Insufficient data"}, indent=2))
        return
    click.echo(json.dumps(res, indent=2))


@cli.command()
@click.option("--pool", callback=_validate_pool, required=True)
def stats(pool: str):
    """Show basic snapshot file statistics."""
    oracle = CurveBaseAPROracle(pool)
    click.echo(json.dumps(oracle.stats(), indent=2))


@cli.command("daemon")
@click.option("--pool", callback=_validate_pool, required=True)
@click.option("--interval", type=int, default=900, help="Snapshot interval seconds (default 15m)")
@click.option("--min-interval", type=int, default=None, help="Enforced minimum elapsed seconds before adding a new snapshot (default interval*0.7)")
def daemon_cmd(pool: str, interval: int, min_interval: Optional[int]):  # pragma: no cover (long‑running)
    """Run a simple loop snapshotting every --interval seconds."""
    w3 = get_web3()
    oracle = CurveBaseAPROracle(pool)
    if not min_interval:
        min_interval = int(interval * 0.7)
    click.echo(json.dumps({"status": "started", "pool": pool, "interval": interval, "min_interval": min_interval}))
    try:
        while True:
            start = time.time()
            history = oracle.load_history(limit=1)
            if history and (start - history[-1].ts) < min_interval:
                pass  # skip
            else:
                try:
                    snap = oracle.snapshot_now(w3)
                    click.echo(json.dumps({"snapshot": snap.__dict__}))
                except Exception as e:  # noqa: BLE001
                    click.echo(json.dumps({"error": str(e)}))
            elapsed = time.time() - start
            sleep_for = max(1.0, interval - elapsed)
            time.sleep(sleep_for)
    except KeyboardInterrupt:
        click.echo("Exiting daemon")


@cli.command("backfill")
@click.option("--pool", callback=_validate_pool, required=True)
@click.option("--hours", type=int, default=24, help="How many past hours to sample (default 24)")
@click.option("--step", type=int, default=1800, help="Sampling step seconds (default 1800 = 30m)")
@click.option("--block-time", type=float, default=None, help="Override avg block time seconds (auto-estimated if omitted)")
@click.option("--limit", type=int, default=None, help="Optional cap on number of samples")
def backfill(pool: str, hours: int, step: int, block_time: Optional[float], limit: Optional[int]):
    """Backfill historical snapshots by reading get_virtual_price at prior blocks.

    This approximates historical points without needing a daemon to have run
    continuously. We: (1) estimate block time if not provided; (2) compute
    target timestamps; (3) map each timestamp to an approximate block number
    (latest_block - (now-ts)/block_time); (4) query virtual price at that
    block; (5) append in chronological order skipping existing timestamps.
    """
    w3 = get_web3()
    oracle = CurveBaseAPROracle(pool)
    now = int(time.time())
    latest_block = w3.eth.block_number
    # Estimate block time
    if block_time is None:
        try:
            ref_block = max(0, latest_block - 500)
            b_latest = w3.eth.get_block(latest_block)
            b_ref = w3.eth.get_block(ref_block)
            block_time = (b_latest.timestamp - b_ref.timestamp) / (latest_block - ref_block) if latest_block != ref_block else 12.0
        except Exception:
            block_time = 12.0
    window_seconds = hours * 3600
    start_ts = now - window_seconds
    # Build target timestamps (exclude very recent last few seconds if step large)
    targets = list(range(start_ts, now + 1, step))
    if targets and targets[-1] != now:
        targets.append(now)
    if limit is not None and len(targets) > limit:
        targets = targets[-limit:]
    # Load existing history to avoid duplicates (within half step tolerance)
    history = oracle.load_history()
    existing_by_bucket = {}
    tol = step // 2 if step > 10 else 10
    for s in history:
        existing_by_bucket[int(s.ts / max(1, tol))] = True
    contract = w3.eth.contract(address=Web3.to_checksum_address(pool), abi=VP_ABI)
    samples: List[VPSnapshot] = []
    for ts in targets:
        bucket = int(ts / max(1, tol))
        if bucket in existing_by_bucket:
            continue
        # Approximate block number
        blocks_ago = int((now - ts) / block_time)
        block_num = latest_block - blocks_ago
        if block_num < 0:
            continue
        try:
            raw = int(contract.functions.get_virtual_price().call(block_identifier=block_num))
            vp = raw / 1e18
            # Cum_vp will be recomputed on load; store placeholder 0 for now
            snap = VPSnapshot(ts=ts, vp=vp, raw=raw, cum_vp=0.0)
            samples.append(snap)
        except Exception as e:  # noqa: BLE001
            # skip failing historical calls
            continue
    # Append samples in chronological order
    appended = 0
    for s in samples:
        oracle.append_snapshot(s)
        appended += 1
    # Return summary
    res = oracle.compute_apr(window_seconds=window_seconds, method="simple") if appended else None
    click.echo(json.dumps({
        "status": "ok",
        "appended": appended,
        "requested": len(targets),
        "block_time": block_time,
        "latest_block": latest_block,
        "apr_simple_window": res}, indent=2))


@cli.command("repair")
@click.option("--pool", callback=_validate_pool, required=True)
def repair(pool: str):
    """Rewrite snapshot file sorted by timestamp with recomputed cumulative integral."""
    oracle = CurveBaseAPROracle(pool)
    snaps = oracle.load_history()  # already sorts & recomputes
    if not snaps:
        click.echo(json.dumps({"status": "empty"}))
        return
    # Rewrite file
    with oracle.file_path.open("w", encoding="utf-8") as f:
        for s in snaps:
            f.write(s.to_json() + "\n")
    click.echo(json.dumps({"status": "repaired", "count": len(snaps), "first_ts": snaps[0].ts, "last_ts": snaps[-1].ts}))


@cli.command("demo-synthetic")
@click.option("--points", type=int, default=25, help="Number of synthetic points")
@click.option("--growth-per-hour", type=float, default=0.0005, help="Deterministic hourly growth fraction (0.0005 ~ 0.05%)")
def demo_synth(points: int, growth_per_hour: float):
    """Generate synthetic monotonic virtual price series and compute APR (no RPC)."""
    base_vp = 1.0000
    snaps: List[VPSnapshot] = []
    ts0 = int(time.time()) - points * 3600
    for i in range(points):
        vp = base_vp * ((1 + growth_per_hour) ** i)
        cum = snaps[-1].cum_vp if snaps else 0.0
        if snaps:
            dt = 3600
            cum += snaps[-1].vp * dt
        snaps.append(VPSnapshot(ts=ts0 + i * 3600, vp=vp, raw=int(vp * 1e18), cum_vp=cum))
    oracle = CurveBaseAPROracle("0x0000000000000000000000000000000000000000")
    # monkey patch file path to avoid writing
    oracle.file_path = Path(os.devnull)
    res_simple = oracle.compute_apr(history=snaps, method="simple")
    res_log = oracle.compute_apr(history=snaps, method="log")
    click.echo(json.dumps({"synthetic_simple": res_simple, "synthetic_log": res_log}, indent=2))


if __name__ == "__main__":  # pragma: no cover
    cli()
