# Stop-Loss Guardian — Reactive Omni Buildathon

**Track: Set It and Forget It.** A fully on-chain, cross-chain stop-loss: set a
price threshold once, and a Reactive contract watches the price feed for you.
When the price crosses the stop, the position is closed automatically — no
keeper bot, no off-chain server, no one awake at 3 a.m.

Built for the Reactive Omni Buildathon on the Lasna testnet + Base Sepolia.

## How it works

```
Base Sepolia (84532)              Lasna (5318007)                 Base Sepolia (84532)
+------------------+              +-----------------------+       +------------------+
| MockPriceFeed    | PriceUpdated | StopLossGuardian      |       | StopLossVault    |
| setPrice(price)  | -----------> | react(log)            |       | risky position   |
+------------------+              | price <= stopPrice    |       | stable liquidity |
                                  +-----------+-----------+       +---------+--------+
                                              | requestCallbackV_1_0        ^
                                              v                             |
                                  Reactive system contract                  |
                                  0x8888...8888                             |
                                              |                             |
                                              v                             |
                                  Callback proxy 0x476F...3585 -------------+
                                  executeStopLoss(guardian, price)
                                                              |
                                  Owner receives stable tokens, position cleared
```

1. The owner deposits a risky test token into `StopLossVault` and sets a stop
   price (100.00 in the demo).
2. `StopLossGuardian` on Lasna subscribes to the feed's
   `PriceUpdated(uint256,uint256)` event at construction time.
3. When a price update at or below the stop price arrives, `react()` latches
   the trigger (exactly-once) and calls
   `SYSTEM.requestCallbackV_1_0(...)` targeting the vault.
4. The callback proxy delivers `executeStopLoss(guardian, price)` on Base
   Sepolia. The vault authenticates both the callback sender and the guardian
   identity, pays the owner stable tokens, clears the position, and emits
   `StopLossExecuted`.

Safety properties covered by tests: threshold above/below behavior,
exactly-once callback, payload decoding, non-system caller rejection, wrong
topic/opCode rejection, dual vault authentication, repeat/empty-position
no-ops, insufficient-liquidity handling, and an end-to-end balance check.

## Contracts

| File | Chain | Role |
| --- | --- | --- |
| `src/StopLossGuardian.sol` | Lasna | Subscribes to price events, checks the threshold, latches, requests the callback |
| `src/StopLossVault.sol` | Base Sepolia | Holds the risky position + stable liquidity; pays out on an authenticated callback |
| `src/MockPriceFeed.sol` | Base Sepolia | Owner-set 18-decimal price feed emitting `PriceUpdated` |
| `src/MockERC20.sol` | Base Sepolia | Minimal mintable ERC20 used as RISKY and STABLE test tokens |

The callback payload is `executeStopLoss(address(0), price)`; the callback
proxy overwrites the first address argument with the guardian's address, and
the vault verifies it via `onlyCallbackSender(reactive_)`.

## Live deployment (testnets)

| Contract | Address |
| --- | --- |
| StopLossGuardian (Lasna) | `0x541ef33c4803eee9694a2b9e282eafbf807bca2e` |
| StopLossVault (Base Sepolia) | `0x5834798f61f909a0c396ce805edfafbd00f66c29` |
| MockPriceFeed (Base Sepolia) | `0xc5897331dff244a80671e4b9aee44c4679cb85f1` |
| RISKY token (Base Sepolia) | `0x08df6f51b66faa4a7cbb165623fbef64da1cc62d` |
| STABLE token (Base Sepolia) | `0x99cd8a5792fab098ca7e2b9aa8ca8e599bedf230` |
| Callback proxy (Base Sepolia) | `0x476F44b11F5C942c58f4c8E3d0300E5710743585` |

Full deployment record: [`deployments.json`](deployments.json).

## End-to-end proof (one real run)

Stop price: **100.00**. Trigger price: **99.999…** (just below the stop).
Payout: **160 STABLE** to the owner; vault position cleared to 0,
`triggered == true` on-chain.

1. **Origin** — price update on Base Sepolia:
   [`0x87c796a5…652b3`](https://sepolia.basescan.org/tx/0x87c796a5d31513407ada837e6200ba07f5d70ecfc426499ffb204712dba652b3)
2. **Reactive** — `react()` execution on Lasna (block 9763814):
   [`0xce33aa99…962ad`](https://lasna.reactscan.net/tx/0xce33aa992be21114eb4d5f961294950aca4ced033b59881896b52073def962ad)
3. **Callback** — `StopLossExecuted` + STABLE transfer on Base Sepolia (block 66405336):
   [`0x317a27ac…27f30`](https://sepolia.basescan.org/tx/0x317a27acbb8dac74b4877f7edd9d9bdf0024037084c61a8f9e9d6170d4b27f30)

## Demo video

`demo/stop-loss-guardian-demo.mp4` in this repository (under 3 minutes):
deployment addresses → price trigger → Lasna reactive tx → Base Sepolia
callback → `StopLossExecuted` event and final vault state, all read live from
the chains above.

## Build & test

Requires Foundry. Install the Reactive library dependency, then build:

```bash
forge install Reactive-Network/reactive-lib
forge build
forge test -vv
```

Expected: **18 passed, 0 failed.**

## Reproduce the deployment

You need a throwaway testnet key funded with Base Sepolia ETH and Lasna
lREACT (swap Sepolia ETH 1:100 via the faucet contract
`0x2afaFD298b23b62760711756088F75B7409f5967` on Base Sepolia).

```bash
export PRIVATE_KEY=0x...            # throwaway testnet key only
export BASE_SEPOLIA_RPC=https://sepolia.base.org
export LASNA_RPC=https://lasna-rpc.rnk.dev/
pip install eth-account eth-abi eth-utils requests
python3 script/deploy.py            # deploys + wires everything, writes deployments.json
python3 script/trigger.py           # drops the price below the stop and prints the 3 tx hashes
```

## Why "set it and forget it"

The owner does exactly two things: deposit and set the stop price. From then
on, monitoring and execution happen entirely on-chain through Reactive
Network's event subscriptions and callbacks — the guardian contract itself is
the keeper. That is the whole point of reactive contracts: automation that
lives where the assets live.

## License

MIT. Testnet demo code — not audited, do not use with real funds.
