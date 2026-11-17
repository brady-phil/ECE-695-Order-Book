#!/usr/bin/env python3
"""Download the Dec 12, 2025 IVV option snapshot from Databento (OPRA.PILLAR).

Setup, once (Linux/macOS):
    pip install databento
    echo 'DATABENTO_API_KEY=db-...' > secrets.env
    chmod 600 secrets.env        # required; the script refuses to run otherwise
Setup, once (Windows Command Prompt):
    py -m pip install databento
    echo DATABENTO_API_KEY=db-...> secrets.env
    icacls secrets.env /inheritance:r /grant:r "%USERNAME%:F"

Writes ivv_defs.csv and ivv_cbbo.csv (commit these) plus raw .dbn.zst backups.
Shows the cost first and downloads only after you type "y".
"""
import os
import stat
import sys
from pathlib import Path

import databento as db

SECRETS_FILE = Path(__file__).resolve().parent / "secrets.env"
COMMON = dict(dataset="OPRA.PILLAR", symbols="IVV.OPT", stype_in="parent")

# name, schema, start, end (UTC; 14:30 UTC is 9:30 a.m. ET)
REQUESTS = [
    ("ivv_defs", "definition", "2025-12-12T00:00:00+00:00", "2025-12-13T00:00:00+00:00"),
    ("ivv_cbbo", "cbbo-1m",    "2025-12-12T14:30:00+00:00", "2025-12-12T14:40:00+00:00"),
]


def check_secrets_file():
    """Exit unless secrets.env exists and, on Linux/macOS, only its owner can read it.
    Windows permissions are ACLs that Python cannot check, so they are set with icacls."""
    if not SECRETS_FILE.is_file():
        sys.exit(f"{SECRETS_FILE} not found. See the setup steps at the top of this script.")
    if os.name == "nt":
        return
    if SECRETS_FILE.stat().st_mode & (stat.S_IRWXG | stat.S_IRWXO):
        sys.exit(f"{SECRETS_FILE} can be read by other users. Run:\n    chmod 600 {SECRETS_FILE}")


def load_api_key():
    """Return the Databento key from secrets.env."""
    check_secrets_file()
    for line in SECRETS_FILE.read_text().splitlines():
        name, sep, value = line.strip().partition("=")
        if sep and name.strip() == "DATABENTO_API_KEY" and value.strip():
            return value.strip().strip("'\"")
    sys.exit(f"No DATABENTO_API_KEY=db-... line found in {SECRETS_FILE}")


def show_costs(client):
    """Print the record count and cost of each request, and return the total cost."""
    total = 0.0
    for name, schema, start, end in REQUESTS:
        cost = client.metadata.get_cost(schema=schema, start=start, end=end, **COMMON)
        count = client.metadata.get_record_count(schema=schema, start=start, end=end, **COMMON)
        total += cost
        print(f"{name:<9} {schema:<11} {count:>10,} records   ${cost:,.4f}")
    print(f"{'total':<33}           ${total:,.4f}")
    return total


def download(client):
    """Download each request to a .dbn.zst file and a readable CSV."""
    for name, schema, start, end in REQUESTS:
        store = client.timeseries.get_range(schema=schema, start=start, end=end,
                                            path=f"{name}.dbn.zst", **COMMON)
        df = store.to_df()
        df.to_csv(f"{name}.csv")
        print(f"wrote {name}.csv  ({len(df):,} rows)")


def main():
    """Show the cost, ask for confirmation, then download."""
    client = db.Historical(load_api_key())
    show_costs(client)
    if input("\nDownload? [y/N] ").strip().lower() != "y":
        print("Cancelled; nothing was charged.")
        return
    download(client)


if __name__ == "__main__":
    main()