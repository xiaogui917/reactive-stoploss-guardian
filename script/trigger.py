import json
import os
import time

from eth_utils import keccak

from deploy import BASE_CHAIN_ID, LASNA_CHAIN_ID, ROOT, ChainClient, env_int, load_private_key

STOP_LOSS_EXECUTED_TOPIC = "0x" + keccak(text="StopLossExecuted(uint256,uint256,uint256,uint256)").hex()
STOP_LOSS_TRIGGERED_TOPIC = "0x" + keccak(text="StopLossTriggered(uint256,uint256)").hex()


def emit_update(update):
    print(json.dumps(update, sort_keys=True), flush=True)


def main():
    deployment = json.loads((ROOT / "deployments.json").read_text(encoding="utf-8"))
    addresses = deployment["addresses"]
    private_key = load_private_key()
    base = ChainClient("base-sepolia", os.environ.get("BASE_SEPOLIA_RPC", "https://sepolia.base.org"), BASE_CHAIN_ID, private_key)
    lasna = ChainClient("lasna", os.environ.get("LASNA_RPC", "https://lasna-rpc.rnk.dev/"), LASNA_CHAIN_ID, private_key)
    stop_price = lasna.call("StopLossGuardian", addresses["guardian"], "stopPrice")
    default_trigger = stop_price - 1 if stop_price > 0 else 0
    trigger_price = env_int("TRIGGER_PRICE", default_trigger)
    if trigger_price > stop_price:
        raise ValueError(f"TRIGGER_PRICE must be at or below stopPrice {stop_price}")

    origin_tx, origin_receipt = base.transact("MockPriceFeed", addresses["priceFeed"], "setPrice", [trigger_price])
    emit_update({"originTxHash": origin_tx, "triggerPrice": str(trigger_price), "stopPrice": str(stop_price)})

    deadline = time.monotonic() + 600
    guardian_reported = False
    callback_hashes = set()
    next_block = int(origin_receipt["blockNumber"], 16)
    while time.monotonic() < deadline:
        guardian_triggered = lasna.call("StopLossGuardian", addresses["guardian"], "triggered")
        last_price = lasna.call("StopLossGuardian", addresses["guardian"], "lastPrice")
        if guardian_triggered and not guardian_reported:
            guardian_reported = True
            reactive_tx = None
            try:
                logs = lasna.rpc("eth_getLogs", [{
                    "address": addresses["guardian"],
                    "topics": [STOP_LOSS_TRIGGERED_TOPIC],
                    "fromBlock": "earliest",
                    "toBlock": "latest",
                }])
                if logs:
                    reactive_tx = logs[-1]["transactionHash"]
            except Exception as error:
                emit_update({"reactiveTxLookupError": str(error)[:200]})
            emit_update({
                "reactiveState": {
                    "chainId": LASNA_CHAIN_ID,
                    "guardian": addresses["guardian"],
                    "triggered": True,
                    "lastPrice": str(last_price),
                    "reactiveTxHash": reactive_tx,
                    "reactscanHint": "Look up the guardian address in Reactscan to inspect its reactive transaction",
                }
            })

        latest_block = int(base.rpc("eth_blockNumber", []), 16)
        if latest_block >= next_block:
            logs = base.rpc("eth_getLogs", [{
                "address": addresses["vault"],
                "topics": [STOP_LOSS_EXECUTED_TOPIC],
                "fromBlock": hex(next_block),
                "toBlock": hex(latest_block),
            }])
            for log in logs:
                tx_hash = log["transactionHash"]
                if tx_hash not in callback_hashes:
                    callback_hashes.add(tx_hash)
                    emit_update({"callbackTxHash": tx_hash, "blockNumber": int(log["blockNumber"], 16)})
            next_block = latest_block + 1

        vault_triggered = base.call("StopLossVault", addresses["vault"], "triggered")
        if guardian_triggered and vault_triggered:
            emit_update({
                "complete": True,
                "originTxHash": origin_tx,
                "callbackTxHashes": sorted(callback_hashes),
                "guardianLastPrice": str(last_price),
            })
            return
        time.sleep(5)

    emit_update({"complete": False, "error": "timed out after 600 seconds", "originTxHash": origin_tx})
    raise SystemExit(1)


if __name__ == "__main__":
    main()
