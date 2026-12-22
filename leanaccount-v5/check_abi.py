"""Compare the proposed ABI with both tested wallets. Run after python3 leanaccount-v5/run.py."""
from pathlib import Path
import json
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]


def canonical(value):
    if isinstance(value, dict):
        return {k: canonical(v) for k, v in value.items() if k != 'internalType'}
    if isinstance(value, list):
        return [canonical(v) for v in value]
    return value


with tempfile.TemporaryDirectory() as work:
    subprocess.run(['forge', 'build', '--offline', '--root', work, '--use', '0.8.33',
                    str(root / 'leanaccount-v5/IEthPaymentCovenants.sol')], check=True, cwd=work)
    proposal = json.loads(next(Path(work).rglob('IEthPaymentCovenants.json')).read_text())['abi']
    for n in ('24', '25'):
        for name in ('AccountV5', 'BatchV5'):
            file = root / f'cache/v5/pr{n}/out/AccountV5.sol/{name}.json'
            actual = canonical(json.loads(file.read_text())['abi'])
            for item in canonical(proposal):
                if item not in actual:
                    raise ValueError(f'{file}: mismatch for {item["name"]}')
            print(f'#{n} {name} matched {len(proposal)} ABI entries')
