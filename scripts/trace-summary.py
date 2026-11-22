# Medians of rhost "trace:" lines (RHOST_TRACE=1) read from stdin.
import sys, re
rows = [re.findall(r"([a-zA-Z>-]+) ([-+]?[0-9.]+)", l.split("trace:", 1)[-1]) for l in sys.stdin]
rows = [r for r in rows if r]
if rows:
    med = lambda xs: sorted(xs)[len(xs) // 2]
    cols = [(k, med([float(r[i][1]) for r in rows if len(r) > i])) for i, (k, _) in enumerate(rows[0])]
    print("trace medians (n=%d): " % len(rows) + "  ".join("%s %.1f" % c for c in cols))
