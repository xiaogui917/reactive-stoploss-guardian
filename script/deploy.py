import json
import os
import sys
import time
from pathlib import Path

import requests
from eth_abi import decode as abi_decode
from eth_abi import encode as abi_encode
from eth_account import Account
from eth_utils import keccak

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "out"
DEPLOYMENTS_PATH = ROOT / "deployments.json"
CALLBACK_PROXY = "0x476F44b11F5C942c58f4c8E3d0300E5710743585"
BASE_CHAIN_ID = 84532
LASNA_CHAIN_ID = 5318007


def env_int(name, default):
    return int(os.environ.get(name, str(default)), 0)


def load_private_key():
    # Testnet-only deployer key, supplied via environment. Never commit a key.
    key = os.environ.get("PRIVATE_KEY", "").strip()
    if not key:
        raise SystemExit("Set PRIVATE_KEY to a throwaway testnet key before running.")
    return key if key.startswith("0x") else "0x" + key


def load_artifact(contract_name):
    path = OUT / f"{contract_name}.sol" / f"{contract_name}.json"
    return json.loads(path.read_text(encoding="utf-8"))


def abi_item(artifact, item_type, name=None):
    for item in artifact["abi"]:
        if item.get("type") == item_type and (name is None or item.get("name") == name):
            return item
    label = item_type if name is None else f"{item_type} {name}"
    raise ValueError(f"missing ABI item: {label}")


def encode_constructor(artifact, arguments):
    item = abi_item(artifact, "constructor")
    types = [value["type"] for value in item.get("inputs", [])]
    return abi_encode(types, arguments).hex() if types else ""


def encode_call(artifact, function_name, arguments):
    item = abi_item(artifact, "function", function_name)
    types = [value["type"] for value in item.get("inputs", [])]
    signature = f"{function_name}({','.join(types)})"
    return "0x" + (keccak(text=signature)[:4] + abi_encode(types, arguments)).hex()


class ChainClient:
    def __init__(self, name, rpc_url, chain_id, private_key):
        self.name = name
        self.rpc_url = rpc_url
        self.chain_id = chain_id
        self.private_key = private_key
        self.address = Account.from_key(private_key).address
        self.session = requests.Session()
        proxy = os.environ.get("RPC_PROXY")
        if proxy:
            self.session.proxies.update({"http": proxy, "https": proxy})
        self.request_id = 0
        self.next_nonce = None

    def rpc(self, method, params):
        last_error = None
        for attempt in range(6):
            self.request_id += 1
            try:
                response = self.session.post(
                    self.rpc_url,
                    json={"jsonrpc": "2.0", "id": self.request_id, "method": method, "params": params},
                    timeout=45,
                )
                response.raise_for_status()
                body = response.json()
                if "error" in body:
                    raise RuntimeError(f"{self.name} RPC error: {body['error']}")
                return body["result"]
            except (requests.exceptions.Timeout, requests.exceptions.ConnectionError) as error:
                last_error = error
                print(f"{self.name}: RPC {method} attempt {attempt + 1} failed, retrying: {error}", file=sys.stderr)
                time.sleep(5 * (attempt + 1))
        raise last_error

    def send(self, to, data, value=0, fallback_gas=500000):
        if self.next_nonce is None:
            self.next_nonce = int(self.rpc("eth_getTransactionCount", [self.address, "pending"]), 16)
        nonce = self.next_nonce
        transaction = {
            "chainId": self.chain_id,
            "nonce": nonce,
            "gasPrice": int(self.rpc("eth_gasPrice", []), 16),
            "value": value,
            "data": data,
        }
        estimate = {"from": self.address, "value": hex(value), "data": data}
        if to is not None:
            from web3 import Web3
            to = Web3.to_checksum_address(to)
            transaction["to"] = to
            estimate["to"] = to
        try:
            estimated = int(self.rpc("eth_estimateGas", [estimate]), 16)
            transaction["gas"] = estimated * 120 // 100
        except Exception as error:
            print(f"{self.name}: gas estimate unavailable, using {fallback_gas}: {error}", file=sys.stderr)
            transaction["gas"] = fallback_gas
        signed = Account.sign_transaction(transaction, self.private_key)
        raw = getattr(signed, "raw_transaction", None)
        if raw is None:
            raw = signed.rawTransaction
        raw_hex = raw.hex()
        if not raw_hex.startswith("0x"):
            raw_hex = "0x" + raw_hex
        tx_hash = self.rpc("eth_sendRawTransaction", [raw_hex])
        self.next_nonce = nonce + 1
        return tx_hash

    def wait_for_receipt(self, tx_hash, timeout=240):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            receipt = self.rpc("eth_getTransactionReceipt", [tx_hash])
            if receipt is not None:
                if int(receipt["status"], 16) != 1:
                    raise RuntimeError(f"{self.name} transaction reverted: {tx_hash}")
                return receipt
            time.sleep(2)
        raise TimeoutError(f"receipt timeout on {self.name}: {tx_hash}")

    def deploy(self, contract_name, arguments, value=0, fallback_gas=3000000):
        artifact = load_artifact(contract_name)
        bytecode = artifact["bytecode"]["object"]
        data = bytecode + encode_constructor(artifact, arguments)
        tx_hash = self.send(None, data, value, fallback_gas)
        receipt = self.wait_for_receipt(tx_hash)
        return receipt["contractAddress"], tx_hash

    def transact(self, contract_name, address, function_name, arguments, value=0, fallback_gas=500000):
        data = encode_call(load_artifact(contract_name), function_name, arguments)
        tx_hash = self.send(address, data, value, fallback_gas)
        receipt = self.wait_for_receipt(tx_hash)
        return tx_hash, receipt

    def call(self, contract_name, address, function_name, arguments=None):
        arguments = arguments or []
        artifact = load_artifact(contract_name)
        item = abi_item(artifact, "function", function_name)
        data = encode_call(artifact, function_name, arguments)
        result = self.rpc("eth_call", [{"to": address, "data": data}, "latest"])
        output_types = [value["type"] for value in item.get("outputs", [])]
        if not output_types:
            return None
        values = abi_decode(output_types, bytes.fromhex(result.removeprefix("0x")))
        return values[0] if len(values) == 1 else values


def save_summary(summary):
    DEPLOYMENTS_PATH.write_text(json.dumps(summary, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def record(summary, label, tx_hash):
    summary["txHashes"][label] = tx_hash
    save_summary(summary)
    print(f"{label}: {tx_hash}", file=sys.stderr)


def main():
    private_key = load_private_key()
    base = ChainClient("base-sepolia", os.environ.get("BASE_SEPOLIA_RPC", "https://sepolia.base.org"), BASE_CHAIN_ID, private_key)
    lasna = ChainClient("lasna", os.environ.get("LASNA_RPC", "https://lasna-rpc.rnk.dev/"), LASNA_CHAIN_ID, private_key)
    stop_price = env_int("STOP_PRICE", 100 * 10**18)
    risky_mint = env_int("RISKY_MINT", 100 * 10**18)
    risky_deposit = env_int("RISKY_DEPOSIT", 10 * 10**18)
    stable_mint = env_int("STABLE_MINT", 1000000 * 10**18)
    stable_fund = env_int("STABLE_FUND", 100000 * 10**18)
    guardian_fund = env_int("GUARDIAN_FUND_LREACT", 0)
    vault_fund = env_int("VAULT_FUND_ETH", 0)
    initial_price = env_int("INITIAL_PRICE", stop_price * 2)
    if risky_deposit > risky_mint or stable_fund > stable_mint:
        raise ValueError("deposit and stable funding must not exceed minted amounts")

    if DEPLOYMENTS_PATH.exists():
        summary = json.loads(DEPLOYMENTS_PATH.read_text(encoding="utf-8"))
        print(f"resuming from {DEPLOYMENTS_PATH}", file=sys.stderr)
    else:
        summary = {
            "addresses": {"callbackProxy": CALLBACK_PROXY},
            "chainIds": {"baseSepolia": BASE_CHAIN_ID, "lasna": LASNA_CHAIN_ID},
            "txHashes": {},
        }
        save_summary(summary)

    def done(label):
        return label in summary["txHashes"]

    if done("deployRiskyToken"):
        risky = summary["addresses"]["riskyToken"]
    else:
        risky, tx_hash = base.deploy("MockERC20", ["Risky Token", "RISKY", base.address])
        summary["addresses"]["riskyToken"] = risky
        record(summary, "deployRiskyToken", tx_hash)
    if done("deployStableToken"):
        stable = summary["addresses"]["stableToken"]
    else:
        stable, tx_hash = base.deploy("MockERC20", ["Stable Token", "STABLE", base.address])
        summary["addresses"]["stableToken"] = stable
        record(summary, "deployStableToken", tx_hash)
    if done("deployPriceFeed"):
        feed = summary["addresses"]["priceFeed"]
    else:
        feed, tx_hash = base.deploy("MockPriceFeed", [])
        summary["addresses"]["priceFeed"] = feed
        record(summary, "deployPriceFeed", tx_hash)
    if done("deployGuardian"):
        guardian = summary["addresses"]["guardian"]
    else:
        guardian, tx_hash = lasna.deploy("StopLossGuardian", [BASE_CHAIN_ID, BASE_CHAIN_ID, feed, stop_price], guardian_fund)
        summary["addresses"]["guardian"] = guardian
        record(summary, "deployGuardian", tx_hash)
    if done("deployVault"):
        vault = summary["addresses"]["vault"]
    else:
        vault, tx_hash = base.deploy(
            "StopLossVault",
            [CALLBACK_PROXY, guardian, feed, risky, stable, base.address, stop_price],
            vault_fund,
        )
        summary["addresses"]["vault"] = vault
        record(summary, "deployVault", tx_hash)

    steps = [
        ("setGuardianRecipient", lambda: lasna.transact("StopLossGuardian", guardian, "setRecipient", [vault])),
        ("mintRisky", lambda: base.transact("MockERC20", risky, "mint", [base.address, risky_mint])),
        ("mintStable", lambda: base.transact("MockERC20", stable, "mint", [base.address, stable_mint])),
        ("approveRisky", lambda: base.transact("MockERC20", risky, "approve", [vault, risky_deposit])),
        ("depositRisky", lambda: base.transact("StopLossVault", vault, "deposit", [risky_deposit])),
        ("approveStable", lambda: base.transact("MockERC20", stable, "approve", [vault, stable_fund])),
        ("fundStable", lambda: base.transact("StopLossVault", vault, "fundStable", [stable_fund])),
        ("setGuardianStopPrice", lambda: lasna.transact("StopLossGuardian", guardian, "setStopPrice", [stop_price])),
        ("setInitialPrice", lambda: base.transact("MockPriceFeed", feed, "setPrice", [initial_price])),
    ]
    for label, run_step in steps:
        if done(label):
            print(f"{label}: already done, skipping", file=sys.stderr)
            continue
        tx_hash, _ = run_step()
        record(summary, label, tx_hash)

    save_summary(summary)
    print(json.dumps(summary, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
