#!/usr/bin/env python3
"""Turn `tmux capture-pane -e -p` output into HTML spans (xterm-256 and truecolor SGR).
   ansi2html.py empty.ansi pasted.ansi > term.json   ->  {"empty": "...", "pasted": "..."}"""
import html, json, re, sys

def palette(n):
    base = ["#000000", "#cd3131", "#0dbc79", "#e5e510", "#2472c8", "#bc3fbc", "#11a8cd", "#e5e5e5",
            "#666666", "#f14c4c", "#23d18b", "#f5f543", "#3b8eea", "#d670d6", "#29b8db", "#ffffff"]
    if n < 16: return base[n]
    if n < 232:
        n -= 16
        r, g, b = n // 36, n // 6 % 6, n % 6
        c = lambda v: 0 if v == 0 else 55 + v * 40
        return "#%02x%02x%02x" % (c(r), c(g), c(b))
    v = 8 + (n - 232) * 10
    return "#%02x%02x%02x" % (v, v, v)

def convert(text):
    out, st = [], {}
    def style():
        s = []
        fg, bg = st.get("fg"), st.get("bg")
        if st.get("inv"): fg, bg = (bg or "var(--bg)"), (fg or "var(--fg)")
        if fg: s.append("color:" + fg)
        if bg: s.append("background:" + bg)
        if st.get("b"): s.append("font-weight:700")
        if st.get("d"): s.append("opacity:.6")
        if st.get("i"): s.append("font-style:italic")
        return ";".join(s)
    for part in re.split(r"(\x1b\[[0-9;]*m)", text):
        m = re.fullmatch(r"\x1b\[([0-9;]*)m", part)
        if not m:
            if part:
                s = style()
                t = html.escape(part)
                out.append(f'<span style="{s}">{t}</span>' if s else t)
            continue
        codes = [int(c) if c else 0 for c in m.group(1).split(";")]
        i = 0
        while i < len(codes):
            c = codes[i]
            if c == 0: st = {}
            elif c == 1: st["b"] = 1
            elif c == 2: st["d"] = 1
            elif c == 3: st["i"] = 1
            elif c == 7: st["inv"] = 1
            elif c == 22: st.pop("b", None); st.pop("d", None)
            elif c == 23: st.pop("i", None)
            elif c == 27: st.pop("inv", None)
            elif 30 <= c <= 37: st["fg"] = palette(c - 30)
            elif 90 <= c <= 97: st["fg"] = palette(c - 90 + 8)
            elif 40 <= c <= 47: st["bg"] = palette(c - 40)
            elif 100 <= c <= 107: st["bg"] = palette(c - 100 + 8)
            elif c == 39: st.pop("fg", None)
            elif c == 49: st.pop("bg", None)
            elif c in (38, 48):
                key = "fg" if c == 38 else "bg"
                if codes[i + 1] == 5: st[key] = palette(codes[i + 2]); i += 2
                elif codes[i + 1] == 2: st[key] = "#%02x%02x%02x" % tuple(codes[i + 2:i + 5]); i += 4
            i += 1
    return "".join(out)

print(json.dumps({"empty": convert(open(sys.argv[1]).read()), "pasted": convert(open(sys.argv[2]).read())}))
