"""Run Stack's isolated HD account tests with the published Core binaries.

Install bip-utils==2.12.1 for independent vectors and put the Core binaries and
flutter on PATH, then run python3 scripts/tests/hd_accounts_regtest.py bitcoin
or python3 scripts/tests/hd_accounts_regtest.py litecoin.
All generation uses public test material and a temporary loopback-only regtest
chain. No wallet, seed, daemon or RPC configuration is taken from the user.
"""

import argparse
import hashlib
import json
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile

import bip_utils as bip


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("coin", choices=["bitcoin", "litecoin"])
    coin = parser.parse_args().coin
    cli = shutil.which(f"{coin}-cli")
    daemon = shutil.which(f"{coin}d")
    if not cli or not daemon:
        parser.error(f"Missing {coin} Core executables")
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    with tempfile.TemporaryDirectory(dir=".dart_tool") as directory:
        root = Path(directory).resolve()
        options = ["-regtest", f"-datadir={root}", f"-rpcport={port}"]
        process = subprocess.Popen([
            daemon, *options, "-server", "-dnsseed=0", "-listen=0",
            "-connect=0", "-rpcbind=127.0.0.1", "-rpcallowip=127.0.0.1",
            "-disablewallet", "-printtoconsole=0",
        ])
        try:
            def rpc(method, *args):
                call = subprocess.run(
                    [cli, *options, "-rpcwait", "-stdin", method],
                    input="\n".join(map(str, args)), capture_output=True,
                    text=True, timeout=30, check=True,
                )
                return json.loads(call.stdout)

            info = rpc("getblockchaininfo")
            if info["chain"] != "regtest" or info["blocks"] != 0:
                raise RuntimeError("Expected an unused regtest node")
            fixture = create_fixture(coin, rpc)
            fixture.update(cli=cli, data=str(root), port=port)
            record = root / "outpoint.json"
            record.write_text(json.dumps(fixture))
            subprocess.run([
                "flutter", "test", "--no-pub", "--reporter", "expanded",
                f"--dart-define={coin.upper()}_HD_REGTEST={record}",
                ("test/wallets/hd_accounts_test.dart" if coin == "bitcoin"
                 else "test/wallets/litecoin_accounts_test.dart"),
            ], check=True, capture_output=True)
            print(f"{coin} Core verified independent branch scripts and accepted "
                  "the signed payments without broadcast.")
        finally:
            process.terminate()
            process.wait(timeout=30)


def create_fixture(coin, rpc):
    def script(purpose, account, chain, index):
        cls = getattr(bip, f"Bip{purpose}")
        network = getattr(getattr(bip, f"Bip{purpose}Coins"), coin.upper())
        key = (cls.FromSeed(bytes(range(32)), network).Purpose().Coin()
               .Account(account).Change(bip.Bip44Changes(chain))
               .AddressIndex(index).PublicKey())
        pub = key.RawCompressed().ToBytes().hex()
        descriptor = {
            44: f"pkh({pub})", 49: f"sh(wpkh({pub}))",
            84: f"wpkh({pub})", 86: f"tr({pub})",
        }[purpose]
        info = rpc("getdescriptorinfo", descriptor)
        address = rpc("deriveaddresses", info["descriptor"])[0]
        return address, rpc("validateaddress", address)["scriptPubKey"]

    hashes = {}
    default = 86 if coin == "bitcoin" else 84
    for purpose in [p for p in [44, 49, 84, 86] if p <= default]:
        for path in [(0, 0, 0), (1, 0, 0), (1, 1, 7)]:
            _, value = script(purpose, *path)
            key = ":".join(map(str, (purpose, *path)))
            hashes[key] = hashlib.sha256(bytes.fromhex(value)).digest()[::-1].hex()
    vectors = Path("test/support") / f"{coin}_hd_vectors.json"
    if hashes != json.loads(vectors.read_text()):
        raise RuntimeError("Independent script hashes do not match")

    address, value = script(default, 1, 0, 0)
    block = rpc("generatetoaddress", 1, address)[0]
    tx = rpc("getblock", block, 2)["tx"][0]
    out = next(o for o in tx["vout"] if o["scriptPubKey"]["hex"] == value)
    sink, _ = script(default, 3, 1, 33)
    rpc("generatetoaddress", 110, sink)
    return dict(height=1, txid=tx["txid"], vout=out["n"],
                value=round(out["value"] * 100_000_000))


if __name__ == "__main__":
    main()
