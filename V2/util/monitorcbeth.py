import os
from web3 import Web3
from dotenv import load_dotenv

load_dotenv()
RPC_URL = os.getenv("BASE_RPC_URL")
CONTRACT_ADDRESS = os.getenv("VALUE_INDEX_ADDRESS")
ASSET_SYMBOL = os.getenv("ASSET_SYMBOL", "cbETH")
BASE_SYMBOL = os.getenv("BASE_SYMBOL", "WETH")

ABI = [
    {
        "inputs": [],
        "name": "currentIndex",
        "outputs": [{"internalType": "uint256", "name": "indexWad", "type": "uint256"}],
        "stateMutability": "view",
        "type": "function"
    },
    {
        "inputs": [{"internalType": "uint256", "name": "secondsAgo", "type": "uint256"}],
        "name": "consult",
        "outputs": [{"internalType": "uint256", "name": "", "type": "uint256"}],
        "stateMutability": "view",
        "type": "function"
    },
    {
        "inputs": [],
        "name": "oldest",
        "outputs": [
            {"internalType": "uint256", "name": "ts", "type": "uint256"},
            {"internalType": "uint256", "name": "value", "type": "uint256"}
        ],
        "stateMutability": "view",
        "type": "function"
    }
]

def main():
    if not RPC_URL or not CONTRACT_ADDRESS:
        print("Missing BASE_RPC_URL or VALUE_INDEX_ADDRESS in .env")
        return
    w3 = Web3(Web3.HTTPProvider(RPC_URL))
    contract = w3.eth.contract(address=Web3.to_checksum_address(CONTRACT_ADDRESS), abi=ABI)

    current_index = contract.functions.currentIndex().call()
    peg = current_index / 1e18
    print(f"Current {ASSET_SYMBOL}/{BASE_SYMBOL} peg: {peg:.6f}")

    # Get oldest available timestamp
    oldest_ts, _ = contract.functions.oldest().call()
    now = w3.eth.get_block('latest').timestamp
    max_seconds_ago = now - oldest_ts if oldest_ts else 0

    # Try 1 day, else fallback to max available
    seconds_ago = 86400
    if max_seconds_ago < seconds_ago:
        seconds_ago = max_seconds_ago
        print(f"Not enough history for 1d, using {seconds_ago//3600:.2f} hours ago.")

    if seconds_ago > 0:
        try:
            historical_index = contract.functions.consult(seconds_ago).call()
            historical_peg = historical_index / 1e18
            deviation = ((peg - historical_peg) / historical_peg) * 100 if historical_peg else 0
            print(f"Peg {seconds_ago//3600:.2f} hours ago: {historical_peg:.6f}")
            print(f"Deviation: {deviation:.4f}%")
        except Exception as e:
            print(f"Could not fetch historical peg: {e}")
    else:
        print("Not enough history for historical peg.")

if __name__ == "__main__":
    main()