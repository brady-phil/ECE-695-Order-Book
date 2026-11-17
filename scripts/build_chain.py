#!/usr/bin/env python3
"""Build the IVV option chain for the MicroBlaze pricer from the Databento snapshot.

Writes chain.h (for the Vitis app) and chain.csv. Defaults match the Dec 12, 2025
snapshot. Run with --help for all options.
"""
import argparse
import datetime as dt
import math
from dataclasses import dataclass

import numpy as np
import pandas as pd
from scipy.optimize import brentq


@dataclass
class Market:
    s0: float
    days: int
    T: float
    r: float
    t_div: float
    pv_div: float


def parse_args():
    """Read command-line options."""
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--defs", default="ivv_defs.csv", help="Databento definition CSV")
    p.add_argument("--cbbo", default="ivv_cbbo.csv", help="Databento cbbo-1m CSV")
    p.add_argument("--trade-date", default="2025-12-12")
    p.add_argument("--snapshot", default="2025-12-12 14:31", help="UTC minute of the quotes (9:31 ET)")
    p.add_argument("--expiry", default="2026-01-16")
    p.add_argument("--s0", type=float, default=691.44, help="IVV price at the snapshot")
    p.add_argument("--rate-bey", type=float, default=0.0375, help="1-month Treasury yield (bond-equivalent)")
    p.add_argument("--dividend", type=float, default=2.41359, help="cash dividend per share")
    p.add_argument("--ex-date", default="2025-12-16", help="ex-dividend date")
    p.add_argument("--strikes", type=int, default=16, help="number of strikes, each with a call and a put")
    p.add_argument("--steps", type=int, default=300, help="tree steps for solving implied volatility")
    p.add_argument("--check-steps", type=int, default=800, help="tree steps for the reference prices")
    p.add_argument("--out-h", default="chain.h")
    p.add_argument("--out-csv", default="chain.csv")
    return p.parse_args()


def market_params(a):
    """Time to expiry, continuous rate and present value of the dividend."""
    trade = dt.date.fromisoformat(a.trade_date)
    days = (dt.date.fromisoformat(a.expiry) - trade).days
    T = days / 365.0
    r = 2.0 * math.log(1.0 + a.rate_bey / 2.0)
    t_div = (dt.date.fromisoformat(a.ex_date) - trade).days / 365.0
    pv_div = a.dividend * math.exp(-r * t_div) if 0 < t_div < T else 0.0
    return Market(a.s0, days, T, r, t_div, pv_div)


def load_book(a):
    """Quotes at the snapshot minute for one expiry, keyed by (strike, 'C' or 'P')."""
    d = pd.read_csv(a.defs).drop_duplicates("instrument_id")
    d["exp"] = pd.to_datetime(d.expiration).dt.date.astype(str)
    q = pd.read_csv(a.cbbo)
    q = q[q.ts_recv.astype(str).str.startswith(a.snapshot)]
    if q.empty:
        raise SystemExit(f"No quotes found at {a.snapshot} UTC in {a.cbbo}")
    cols = ["instrument_id", "exp", "strike_price", "instrument_class", "raw_symbol"]
    m = q.merge(d[cols], on="instrument_id")
    m = m[m.exp == a.expiry]
    if m.empty:
        raise SystemExit(f"No quotes for expiry {a.expiry}")
    return {(float(row.strike_price), row.instrument_class): row for row in m.itertuples()}


def pick_strikes(book, s0, n):
    """The n strikes nearest s0 that have both a call and a put quoted."""
    both = {k for (k, _) in book if (k, "C") in book and (k, "P") in book}
    strikes = sorted(sorted(both, key=lambda k: abs(k - s0))[:n])
    if len(strikes) < n:
        raise SystemExit(f"Only {len(strikes)} strikes have both a call and a put quoted")
    return strikes


def quote(row):
    """Bid and ask as floats, with a missing bid as 0."""
    bid = 0.0 if math.isnan(row.bid_px_00) else float(row.bid_px_00)
    return bid, float(row.ask_px_00)


def crr_american(S, K, sigma, T, r, pv_div, call, N):
    """American option price from an N-step CRR tree, with an escrowed cash dividend."""
    S_adj = S - pv_div
    dt_ = T / N
    u = math.exp(sigma * math.sqrt(dt_))
    d = 1.0 / u
    p = (math.exp(r * dt_) - d) / (u - d)
    disc = math.exp(-r * dt_)
    s = S_adj * u ** (2 * np.arange(N + 1) - N)
    v = np.maximum(s - K, 0.0) if call else np.maximum(K - s, 0.0)
    for i in range(N - 1, -1, -1):
        s = S_adj * u ** (2 * np.arange(i + 1) - i)
        v = disc * (p * v[1:] + (1 - p) * v[:-1])
        v = np.maximum(v, (s - K) if call else (K - s))
    return float(v[0])


def price(mk, K, sigma, call, N):
    """crr_american with the market parameters filled in."""
    return crr_american(mk.s0, K, sigma, mk.T, mk.r, mk.pv_div, call, N)


def implied_vol(mk, K, target, call, N):
    """Volatility at which the tree price equals target. Raises ValueError if none exists."""
    return brentq(lambda sig: price(mk, K, sig, call, N) - target, 0.01, 1.5)


def shared_vol(book, strikes, mk, N):
    """Average implied vol of the calls and puts at the two strikes nearest s0."""
    atm = sorted(strikes, key=lambda k: abs(k - mk.s0))[:2]
    ivs = []
    for k in atm:
        for cp in "CP":
            bid, ask = quote(book[(k, cp)])
            ivs.append(implied_vol(mk, k, (bid + ask) / 2, cp == "C", N))
    return float(np.mean(ivs)), atm, ivs


def strike_vols(book, strikes, sigma, mk, N):
    """Implied vol of the out-of-the-money option at each strike, used for its call and put."""
    vols = {}
    for k in strikes:
        cp = "C" if k >= mk.s0 else "P"
        bid, ask = quote(book[(k, cp)])
        try:
            vols[k] = implied_vol(mk, k, (bid + ask) / 2, cp == "C", N)
        except ValueError:
            vols[k] = sigma
            print(f"  note: no implied vol at strike {k:g}; it uses the shared volatility")
    return vols


def build_rows(book, strikes, sigma, vols, mk, N):
    """One row per option with its quotes and reference prices at both volatilities."""
    rows = []
    for k in strikes:
        for cp in "CP":
            row = book[(k, cp)]
            bid, ask = quote(row)
            model = price(mk, k, sigma, cp == "C", N)
            model_iv = price(mk, k, vols[k], cp == "C", N)
            rows.append(dict(strike=k, type=cp, symbol=row.raw_symbol.strip(), bid=bid, ask=ask,
                             mid=round((bid + ask) / 2, 4), iv=round(vols[k], 6),
                             model_shared=round(model, 4), inside_shared=bid <= model <= ask,
                             model_iv=round(model_iv, 4), inside_iv=bid <= model_iv <= ask))
    return rows


def write_csv(path, rows, a, mk, sigma):
    """Readable copy of the chain, with the shared parameters as comment lines."""
    with open(path, "w") as f:
        f.write(f"# IVV option chain, snapshot {a.snapshot} UTC, expiry {a.expiry}\n")
        f.write(f"# s0,{mk.s0}\n# days_to_expiry,{mk.days}\n# T,{mk.T:.8f}\n# rate_cont,{mk.r:.8f}\n")
        f.write(f"# dividend,{a.dividend}\n# t_div,{mk.t_div:.8f}\n# sigma_shared,{sigma:.6f}\n")
        pd.DataFrame(rows).to_csv(f, index=False)


def c_array(ctype, name, values, comment=""):
    """Lines for one C array initializer."""
    head = f"static const {ctype} {name}[CHAIN_N_OPTIONS] = {{"
    return [head + (f"   /* {comment} */" if comment else ""), "    " + ", ".join(values), "};"]


def header_params(a, mk, sigma, n_opt):
    """Opening lines of chain.h: guard, option count and shared parameters."""
    return [
        "/* chain.h - generated by build_chain.py, do not edit by hand.",
        f" * IVV options, snapshot {a.snapshot} UTC (Databento OPRA cbbo-1m), expiry {a.expiry}.",
        " * Prices use an American CRR tree with an escrowed cash dividend and one shared volatility.",
        " */",
        "#ifndef CHAIN_H",
        "#define CHAIN_H",
        "",
        f"#define CHAIN_N_OPTIONS {n_opt}",
        "",
        f"static const float CHAIN_S0       = {mk.s0:.6f}f;   /* IVV price at the snapshot */",
        f"static const float CHAIN_T        = {mk.T:.8f}f;   /* years to expiry ({mk.days} days / 365) */",
        f"static const float CHAIN_RATE     = {mk.r:.8f}f;   /* continuous risk-free rate */",
        f"static const float CHAIN_SIGMA    = {sigma:.6f}f;   /* shared (at-the-money) volatility */",
        f"static const float CHAIN_DIVIDEND = {a.dividend:.6f}f;   /* cash dividend per share */",
        f"static const float CHAIN_T_DIV    = {mk.t_div:.8f}f;   /* years to the ex-dividend date */",
        "",
    ]


def write_header(path, rows, a, mk, sigma):
    """chain.h with the chain as float arrays, since the MicroBlaze FPU is single precision."""
    col = lambda key, fmt: [format(r[key], fmt) + "f" for r in rows]
    lines = header_params(a, mk, sigma, len(rows))
    lines += ["/* One entry per option, sorted by strike, call before put. */"]
    lines += c_array("float", "CHAIN_STRIKE", col("strike", ".2f"))
    lines += c_array("unsigned char", "CHAIN_IS_CALL", ["1" if r["type"] == "C" else "0" for r in rows])
    lines += ["/* Per-strike implied volatility from the out-of-the-money option at each strike (same value",
              "   for the call and the put). Using these instead of CHAIN_SIGMA reproduces the volatility skew. */"]
    lines += c_array("float", "CHAIN_SIGMA_OPT", col("iv", ".6f")) + [""]
    lines += ["/* Market quotes at the snapshot (a bid of 0 means no bid) and the PC model price. */"]
    lines += c_array("float", "CHAIN_BID", col("bid", ".2f"))
    lines += c_array("float", "CHAIN_ASK", col("ask", ".2f"))
    lines += [f"/* PC reference prices: double precision, {a.check_steps}-step tree. */"]
    lines += c_array("float", "CHAIN_REF_SHARED", col("model_shared", ".4f"), "with CHAIN_SIGMA")
    lines += c_array("float", "CHAIN_REF_OPT", col("model_iv", ".4f"), "with CHAIN_SIGMA_OPT")
    lines += ["", "#endif /* CHAIN_H */", ""]
    with open(path, "w") as f:
        f.write("\n".join(lines))


def report(a, mk, sigma, atm, ivs, vols, rows):
    """Print a short summary of the chain and how well it fits the quotes."""
    n = len(rows)
    print(f"expiry {a.expiry} ({mk.days} days), S0 {mk.s0}, r {mk.r:.5f}, PV(div) {mk.pv_div:.4f}")
    print(f"shared volatility {sigma:.4f} from strikes {atm} (IVs {', '.join(f'{v:.4f}' for v in ivs)})")
    print(f"{sum(r['inside_shared'] for r in rows)}/{n} prices inside the bid/ask with the shared volatility")
    print(f"{sum(r['inside_iv'] for r in rows)}/{n} prices inside the bid/ask with the per-strike volatilities "
          f"({min(vols.values()):.4f} to {max(vols.values()):.4f})")
    print(f"wrote {a.out_h} and {a.out_csv}")


def main():
    """Load the snapshot, fit the volatilities, and write chain.h and chain.csv."""
    a = parse_args()
    mk = market_params(a)
    book = load_book(a)
    strikes = pick_strikes(book, a.s0, a.strikes)
    sigma, atm, ivs = shared_vol(book, strikes, mk, a.steps)
    vols = strike_vols(book, strikes, sigma, mk, a.steps)
    rows = build_rows(book, strikes, sigma, vols, mk, a.check_steps)
    write_csv(a.out_csv, rows, a, mk, sigma)
    write_header(a.out_h, rows, a, mk, sigma)
    report(a, mk, sigma, atm, ivs, vols, rows)


if __name__ == "__main__":
    main()
