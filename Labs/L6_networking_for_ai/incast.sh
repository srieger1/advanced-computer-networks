#!/bin/sh
# Incast-Lauf für Lab L6: startet parallel iperf3 von N Workern zum Aggregator
# (172.23.28.10) und sammelt die JSON-Ergebnisse.
#
# WICHTIG (aus der Verifikation gelernt):
# - iperf3 ist NICHT im alpine-Basisimage — das Topology-File installiert es per
#   `apk add -q iperf3` beim Deploy.
# - Ein iperf3-Server nimmt nur EINEN Test gleichzeitig an einem Port → pro Worker
#   ein eigener Server-Port (5201–5208).
# - Der Flaschenhals muss künstlich erzeugt werden: containerlab-veths sind nicht
#   ratenlimitiert. Vor dem Lauf den Aggregator-Port formen (htb, siehe labsheet.md
#   Aufgabe 1) — tbf mit zu kleinem `burst` droppt ALLES (Stolperfalle!).
#
# Nutzung (auf dem Host, wo containerlab läuft):
#   sh incast.sh <anzahl-worker> [dauer]
#   sh incast.sh 8 10        # alle 8 Worker, 10 Sekunden
#
# Ergebnis: results/incast-w<i>.json je Worker + Zusammenfassung auf stdout.
# Auswertung braucht python3 (liest das letzte JSON-Dokument je Logfile).

set -e
N="${1:-8}"
DUR="${2:-10}"
AGG="172.23.28.10"
LAB="acn-l6-ai-fabric"
OUT="results"
mkdir -p "$OUT"

echo "==> Starte Incast: $N Worker -> $AGG (je 1 iperf3-Stream, ${DUR}s)"

# Pro Worker ein iperf3-Server auf Port 5201+i
docker exec "clab-$LAB-agg" sh -c 'pkill iperf3 2>/dev/null; sleep 1' || true
i=1
while [ "$i" -le "$N" ]; do
  docker exec "clab-$LAB-agg" iperf3 -s -D -p "$((5200 + i))"
  i=$((i + 1))
done

# Parallel von den ersten N Workern starten (docker exec -d läuft im Container weiter)
i=1
while [ "$i" -le "$N" ]; do
  docker exec -d "clab-$LAB-w$i" sh -c "rm -f /tmp/iperf.json; iperf3 -c $AGG -p $((5200 + i)) -t $DUR -J --logfile /tmp/iperf.json"
  i=$((i + 1))
done

# Warten bis alle fertig sind
sleep $((DUR + 5))

# Ergebnisse einsammeln und zusammenfassen
i=1
while [ "$i" -le "$N" ]; do
  docker cp "clab-$LAB-w$i:/tmp/iperf.json" "$OUT/incast-w$i.json" >/dev/null 2>&1 || echo "w$i: kein Ergebnis"
  i=$((i + 1))
done

if command -v python3 >/dev/null 2>&1; then
  python3 - "$OUT" "$N" <<'PYEOF'
import json, sys, pathlib
out, n = pathlib.Path(sys.argv[1]), int(sys.argv[2])
rows, total, retr = [], 0.0, 0
for i in range(1, n + 1):
    p = out / f"incast-w{i}.json"
    try:
        t = p.read_text()
        # iperf3 haengt Laeufe an dasselbe Logfile an — letztes Dokument nehmen
        s = t.rindex('\n{\n\t"start"') + 1
        d = json.loads(t[s:])
        g = d["end"]["sum_received"]["bits_per_second"] / 1e6
        r = (d["end"].get("sum_sent") or {}).get("retransmits", 0)
        rows.append(f"w{i}: {g:8.0f} Mbit/s  Retransmits: {r}")
        total += g
        retr += r
    except Exception as e:
        rows.append(f"w{i}: FEHLER ({e})")
print("\n".join(rows))
print(f"Summe: {total:.0f} Mbit/s  Retransmits gesamt: {retr}")
PYEOF
elif command -v node >/dev/null 2>&1; then
  node -e '
const fs=require("fs");const out=process.argv[1],n=parseInt(process.argv[2]);let rows=[],total=0,retr=0;
for(let i=1;i<=n;i++){try{let t=fs.readFileSync(`${out}/incast-w${i}.json`,"utf8");const s=t.lastIndexOf("\n{\n\t\"start\"")+1;const d=JSON.parse(t.slice(s));const g=d.end.sum_received.bits_per_second/1e6;const r=(d.end.sum_sent&&d.end.sum_sent.retransmits)||0;rows.push(`w${i}: ${g.toFixed(0)} Mbit/s  Retransmits: ${r}`);total+=g;retr+=r;}catch(e){rows.push(`w${i}: FEHLER (${e.message.slice(0,50)})`);}}
console.log(rows.join("\n"));console.log(`Summe: ${total.toFixed(0)} Mbit/s  Retransmits gesamt: ${retr}`);' "$OUT" "$N"
else
  echo "Weder python3 noch node gefunden — JSON-Ergebnisse liegen in $OUT/ und müssen manuell ausgewertet werden."
fi
