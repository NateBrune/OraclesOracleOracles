# Curve Base APR Oracle (Ring Buffer)

Lightweight on-chain oracle storing Curve pool virtual price snapshots in a fixed-size ring buffer. Supports APR queries over arbitrary lookback windows (linear interpolation) while enforcing a span invariant: `(capacity - 1) * minInterval >= maxLookback`.

## Key Parameters
- capacity: number of retained observations (8..8192)
- minInterval (default 1800s): minimum time between stored snapshots (silent skip if called earlier)
- maxLookback: maximum window allowed in queries (enforced at deploy / param updates)
- tolerateDecreaseBps (default 5 bps): permissible virtual price downward move (anti manipulation / reorg noise)

## Repository Layout
- `contracts/CurveBaseAprOracleRing.sol` – core oracle
- `test/CurveBaseAprOracleRing.t.sol` – unit tests (synthetic)
- `test/CurveBaseAprOracleRingFork.t.sol` – mainnet fork integration tests (real pool)
- `script/DeployCurveBaseAprOracleRing.s.sol` – deployment script (Base or any EVM L2)

## Deployment (Base Mainnet)
Set required environment variables (example using Bash):
```bash
export BASE_RPC_URL="https://base-mainnet.g.alchemy.com/v2/<key>"
export PRIVATE_KEY=0x<hex_private_key>
export CURVE_LP_ADDRESS=0x<curve_pool_on_base>
export CAPACITY=64
export MAX_LOOKBACK=86400   # 1 day
```
Span check: ensure `(CAPACITY-1)*1800 >= MAX_LOOKBACK` if you use the default minInterval (1800). For a 1 day (86400s) lookback you need `capacity >= 49` ( (86400 / 1800)=48 intervals +1 ). 64 is fine.

Dry run (simulate against fork):
```bash
forge script script/DeployCurveBaseAprOracleRing.s.sol:DeployCurveBaseAprOracleRing \
  --fork-url $BASE_RPC_URL -vvvv
```
Broadcast (send tx):
```bash
forge script script/DeployCurveBaseAprOracleRing.s.sol:DeployCurveBaseAprOracleRing \
  --rpc-url $BASE_RPC_URL --broadcast -vvvv
```
(Optional) With verification (after setting `export BASESCAN_API_KEY=...`):
```bash
forge script script/DeployCurveBaseAprOracleRing.s.sol:DeployCurveBaseAprOracleRing \
  --rpc-url $BASE_RPC_URL --broadcast --verify -vvvv
```
The `foundry.toml` includes an `[etherscan]` entry `base = "${BASESCAN_API_KEY}"` so Foundry pulls the key from your env automatically.

## Post-Deployment Param Update
You can adjust parameters (tighten lookback, change minInterval, tolerance) via `setParams(newMinInterval, newMaxLookback, newToleranceBps)` as long as span holds with the *new* minInterval.

Example (cast):
```bash
cast send <oracle> "setParams(uint256,uint256,uint256)" 1200 72000 5 --rpc-url $BASE_RPC_URL --private-key $PRIVATE_KEY
```

## Keeper Loop (Pseudo)
1. Call `snapshot()` every `minInterval` seconds.
2. If called too early it returns current VP and does not store (silent skip) – no revert.
3. Monitor gas / success; optionally alert if snapshots missed > 2 intervals.

## Capacity Planning
Formula: `capacityNeeded = ceil(lookback / minInterval) + 1`.
Use the on-chain helper `capacityNeeded(lookback, interval)` for planning.

## Security Notes
- Downward VP tolerance small (5 bps) – adjust cautiously.
- Forward-looking queries disallowed: require `secondsAgo <= block.timestamp` and within `maxLookback`.
- Backward scan is O(n); consider keeping capacity modest (<256) until optimized (future: binary search).

## Tests
Run all tests:
```bash
forge test -vv
```
Fork tests require `RPC_URL` pointing to an Ethereum mainnet node (for the referenced Curve pool) – already used in `.env`.

## Roadmap
- Binary search index for consult
- Events for skipped snapshots
- Fuzz/invariant tests
- Gas optimization & benchmarks

---
MIT License.
