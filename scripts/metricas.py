#!/usr/bin/env python3
"""Resumo do tempo por ferramenta. Uso: scripts/metricas.py [dias] (padrão: 7)"""
import collections, json, os, statistics, sys, time

base = os.path.expanduser("~/Library/Application Support/MacComputerUse/metrics.jsonl")
since = time.time() - float(sys.argv[1] if len(sys.argv) > 1 else 7) * 86400
calls = collections.defaultdict(list)
for path in (base + ".1", base):
    if os.path.exists(path):
        for line in open(path):
            try:
                o = json.loads(line)
            except ValueError:
                continue
            if o["t"] >= since:
                calls[o["tool"]].append(o)
if not calls:
    sys.exit("Sem chamadas registradas no período.")
print(f"{'ferramenta':22}{'vezes':>7}{'erros':>7}{'mediana':>10}{'p90':>9}{'total':>9}")
for tool, v in sorted(calls.items(), key=lambda kv: -sum(o["ms"] for o in kv[1])):
    ms = sorted(o["ms"] for o in v)
    print(f"{tool:22}{len(v):>7}{sum(not o['ok'] for o in v):>7}{statistics.median(ms):>7.0f} ms"
          f"{ms[int(len(ms) * .9)]:>6} ms{sum(ms) / 1000:>7.1f} s")
