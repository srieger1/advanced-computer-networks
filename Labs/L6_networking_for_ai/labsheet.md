# Lab L6 — Networking for AI: Incast, Tail-Latency, ECN, ECMP (FRR)

**Advanced Computer Networks · HS Fulda · MMNet · WiSe 2026/27**
Neu gebaut für L13/L14 (K8 „Netze für KI“). Zuordnung: Vorlesung L13/L14 (25.01.2027).

---

## Lernziele

- Den **Incast-Flaschenhals** (Many-to-One) in einer Leaf-Spine-Fabric erzeugen und messen
- **Tail-Latency** (p99) vs. Mittelwert: warum „im Schnitt“ nicht zählt, wenn ein Straggler den Training-Step blockiert
- **ECN/AQM** als Gegenmittel einsetzen und den Effekt auf Verlust und Tail-Latency belegen
- **ECMP vs. Packet Spraying** verstehen: warum ein großer AllReduce-Flow trotz zwei Pfaden nur einen nutzt
- Das **Ring-AllReduce**-Prinzip rechnerisch nachvollziehen und mit dem gemessenen Parameter-Server-Engpass verknüpfen
- Die Rolle von **IB/RoCE/UEC** und **PFC/DCQCN** in realen AI-Fabrics einordnen

## Voraussetzungen

- Linux mit Docker und **containerlab ≥ 0.56** (macOS: OrbStack-VM, siehe `Labs/README.md`)
- Images `frrouting/frr:latest` und `alpine:3.20` (BYOD-fähig, keine Registrierung)
- `iperf3` (im alpine-Image installiert), `python3` auf dem Host für die Auswertung

**Aufwand:** ca. 90–120 Minuten · Bearbeitung einzeln oder im Team

---

## Topologie

```
   w1  w2  w3  w4  AGG        w5  w6  w7  w8
    \  \   \   \  |           \  \   \   \
     leaf1 (AS 65011)          leaf2 (AS 65012)
        \  \                 /  /
         spine1           spine2          (AS 65001 / 65002)
```

- **Leaf ↔ Spine:** je zwei Pfade pro Leaf (`10.0.x.0/30` → spine1, `10.1.x.0/30` → spine2) → ECMP
- **Leaf ↔ Host:** je eigenes /24 (`172.23.24.0–172.23.32.0`), Leaf ist Default-Gateway
- **w1–w8** = GPU-Worker (senden), **agg** = Aggregator/„Parameter Server“ (empfängt, `172.23.28.10`)
- **Der Engpass ist absicht:** agg hängt mit nur EINEM Link an leaf1 — 8 gleichzeitige Sender
  treffen auf einen 10-Gbit/s-Port.

Adressplan:

| Gerät | Host-Segment | Gateway |
|---|---|---|
| w1/w2 | 172.23.24/25.0/24 | 172.23.24.1 / 172.23.25.1 (leaf1) |
| w3/w4 | 172.23.26/27.0/24 | 172.23.26.1 / 172.23.27.1 (leaf1) |
| agg | 172.23.28.10/24 | 172.23.28.1 (leaf1) |
| w5–w8 | 172.23.29–32.0/24 | 172.23.29–32.1 (leaf2) |

Start und Stopp:

```bash
cd Labs/L6_networking_for_ai
containerlab deploy  -t ai-fabric.clab.yml        # startet alle 15 Knoten
containerlab inspect -t ai-fabric.clab.yml        # Status + Management-IPs
containerlab destroy -t ai-fabric.clab.yml --cleanup
```

> [!TIP]
> **Topologie im Browser ansehen:** `containerlab graph -t ai-fabric.clab.yml`
> (Webserver unter `http://localhost:50080`).

---

## Wichtig beim Start

> [!IMPORTANT]
> Nach `containerlab deploy` **ca. 60 s warten** (BGP-Konvergenz, wie in L2).

Prüfen Sie zuerst:

```bash
docker exec clab-acn-l6-ai-fabric-leaf1 vtysh -c "show ip bgp summary"   # 2 Nachbarn
docker exec clab-acn-l6-ai-fabric-leaf1 ip route show 172.23.29.0/24     # 2 Nexthops (ECMP)
docker exec clab-acn-l6-ai-fabric-agg ping -c 3 172.23.24.11             # agg -> w1 über die Fabric
```

> [!CAUTION]
> **Nicht** `frrinit.sh restart` in einem Knoten ausführen — das beendet PID 1, Docker startet
> den Container neu und alle veth-Interfaces sind weg. Einzelne Daemons respawnen über watchfrr.

---

## Aufgabe 1 — Incast & Tail-Latency (Parameter-Server-Muster)

> [!IMPORTANT]
> **Schritt 0 — den Flaschenhals erst erzeugen:** containerlab-veths sind **nicht**
> ratenlimitiert — ohne Shaping teilen sich 8 Sender die 10-Gbit/s-Klasse des veth und es
> gibt kaum Verlust. Den Aggregator-Port (leaf1 eth7) auf 1 Gbit/s formen:
>
> ```bash
> docker exec clab-acn-l6-ai-fabric-leaf1 tc qdisc add dev eth7 root handle 1: htb default 10
> docker exec clab-acn-l6-ai-fabric-leaf1 tc class add dev eth7 parent 1: classid 1:10 htb rate 1gbit ceil 1gbit
> ```
>
> > [!CAUTION]
> > **Nicht `tbf` mit kleinem `burst` verwenden:** bei `rate 1gbit burst 100kbit` ist der
> > Token-Bucket zu klein (Faustregel: `burst ≥ rate/HZ`, bei 250 Hz ≈ 4 Mbit) — tbf droppt
> > dann **jedes** Paket und der Test zeigt 0 Mbit/s. `htb` ist hier die robuste Wahl.

Der Aggregator bekommt pro Worker einen iperf3-Server auf Port 5201–5208 (ein iperf3-Server
nimmt nur einen Test gleichzeitig an — daher ein Port pro Worker; `incast.sh` macht das alles):

1. Incast-Lauf mit allen 8 Workern (Hilfsskript startet Server + Clients, sammelt JSON):
   ```bash
   sh incast.sh 8 10        # 8 Worker, 10 Sekunden
   ```
2. Wiederholen mit **4** und **2** Workern: `sh incast.sh 4 10`, `sh incast.sh 2 10`

**Gemessene Referenzwerte (Verifikation 2026-11-22):**

| Konstellation | Summe | Bereich je Worker | Retransmits |
|---|---|---|---|
| 8 Worker, 1 Gbit/s | 1006 Mbit/s | 64–293 Mbit/s | 137 |
| 2 Worker, 1 Gbit/s | 960 Mbit/s | 473–487 Mbit/s | 0 |
| 8 Worker, ohne Shaping | ~25 000 Mbit/s | — | ~5800 (veth-Puffer) |

**Beobachtung:** Bei 8 Workern verteilt sich die Summe der Goodputs auf ~1 Gbit/s (der
geformte Aggregator-Port), aber die **individuellen Streams** unterscheiden sich stark — die
ersten sichern sich die Queue, die letzten verlieren Pakete und bremsen (TCP-Retransmits).
Bei 2 Workern bleibt alles gleichmäßig.

> [!TIP]
> **Pufferverlust sichtbar machen:** Auf leaf1 die Queue-Statistics des Aggregator-Ports lesen:
> `docker exec clab-acn-l6-ai-fabric-leaf1 tc -s qdisc show dev eth7` — bei 8 Workern steigen
> `dropped` und `backlog` deutlich.

**Frage:** Welche Quelle hat die Varianz — die Leaf-Spine-Links (die können per ECMP verteilen)
oder der Aggregator-Port (nur ein Link)? Begründen Sie mit der Beobachtung aus 2.

---

## Aufgabe 2 — Tail-Latency: der Straggler-Effekt

Ein Training-Step ist fertig, wenn der **langsamste** Worker geliefert hat. Messen Sie, wie
lange der langsamste Stream braucht (p99 statt Mittelwert):

1. Aus der JSON-Ergebnisse von Aufgabe 1 (`results/incast-w*.json`) das `sum_received`
   von jedem Worker extrahieren und die **Spanne** (schnellster vs. langsamster) bestimmen.
2. Alternativ direkt mit `iperf3 -O 2 --json` das `receiver_tcp_retransmits` je Worker
   vergleichen — wer retransmittiert, wird der Straggler.

**Frage:** Der Training-Step dauert so lange wie der langsamste Stream. Um wie viel Prozent
verlängert sich der Step gegenüber dem schnellsten Worker? Wie übersetzt sich das auf eine
Training-Step-Zeit von 100 ms in einem echten 256-GPU-Cluster?

---

## Aufgabe 3 — ECN/AQM als Gegenmittel (DCQCN-Story mit TCP)

> [!NOTE]
> Das echte DCQCN läuft über RoCEv2 (PFC + ECN + BGP-artige Rate-Anpassung). Hier demonstrieren
> wir das **Prinzip** mit TCP + ECN — die Beobachtung (Markierungen statt Drops → Sender drosseln
> früher → weniger Loss/Tail-Latency) überträgt sich direkt.

1. **Baseline ohne ECN:** noch einmal `sh incast.sh 8 10` (Ergebnis aus Aufgabe 1).
2. **ECN aktivieren:** RED+ECN als Kind-qdisc unter der htb-Klasse auf leaf1 eth7 (das
   `bandwidth`-Argument ist wichtig — ohne es rechnet RED mit 10 Mbit und markiert nie):
   ```bash
   docker exec clab-acn-l6-ai-fabric-leaf1 tc qdisc add dev eth7 parent 1:10 handle 20: red \
     bandwidth 1gbit limit 400000 min 30000 max 90000 avpkt 1000 probability 0.02 ecn
   docker exec clab-acn-l6-ai-fabric-leaf1 tc qdisc show dev eth7   # red-Kind unter htb sichtbar
   ```
3. Sender-seitig ECN aktivieren:
   ```bash
   for w in 1 2 3 4 5 6 7 8; do
     docker exec clab-acn-l6-ai-fabric-w$w sysctl -w net.ipv4.tcp_ecn=1
   done
   ```
4. **Erneut** `sh incast.sh 8 10` und vergleichen:
   - Goodput-Summe (sollte gleichbleibend ~1 Gbit/s sein — die Pipe bleibt voll)
   - **Retransmits/Verlust** (sollte sinken — ECN-Markierung statt Drop)
   - **Varianz der Streams** (sollte sinken — weniger Tail-Latency)

> [!NOTE]
> Die RED-Parameter (min/max/probability) sind empfindlich: zu großzügige Schwellen markieren
> nie, zu harte droppen trotzdem. Erwartbar ist ein **sichtbarer, aber nicht dramatischer**
> Effekt — das ist didaktisch gewollt: DCQCN in RoCEv2 funktioniert erst zusammen mit PFC und
> ist aggressiver abgestimmt als TCP+RED. Falls sich kaum Unterschied zeigt: `probability`
> erhöhen (z. B. 0.1) und `max` senken (z. B. 60000) und erneut messen.

**Beobachtung:** ECN wandelt Paketverlust in explizite Rückmeldungen um; TCP (bzw. DCTCP/DCQCN)
drosselt dann proaktiv, bevor der Puffer überläuft. Das ist genau der Mechanismus, den
DCQCN in RoCEv2-Fabrics nutzt, weil RoCE-Verluste nicht über TCP-Retransmits repariert werden.

**Frage:** Warum funktioniert dieser Ansatz in RoCEv2-Fabrics nur zusammen mit **PFC** (Priority
Flow Control) — und was ist die Gefahr von PFC (Head-of-Line-Blocking, „Pause-Sturm“)?

---

## Aufgabe 4 — ECMP vs. Packet Spraying

Ein großer AllReduce-Flow würde per **5-Tupel-Hash** auf genau EINEN Leaf-Spine-Pfad
gehash-ed — auch wenn ein zweiter Pfad leer ist. Das ist das klassische „Hash-Miss“-Problem.

1. Ein einzelner, lang laufender Stream von w5 → agg starten:
   ```bash
   docker exec clab-acn-l6-ai-fabric-w5 sh -c 'iperf3 -c 172.23.28.10 -t 60 -J -o /tmp/one.json'
   ```
2. Auf leaf2 prüfen, welchen Nexthop dieser Flow nutzt:
   ```bash
   docker exec clab-acn-l6-ai-fabric-leaf2 sh -c \
     'ip route get 172.23.28.10 from 172.23.29.11'
   ```
   → es wird immer derselbe Nexthop ausgewählt (Hash konsistent pro Flow).
3. **Lastverteilung mischen:** zweiten Stream von w6 → agg starten und beobachten, dass
   dieser auf dem anderen Pfad landet (anderes 5-Tupel → anderer Hash). Einzelne große
   Flows nutzen **nie** beide Pfade gleichzeitig.
4. **Packet Spraying** (per-Flow-Balancing über mehrere Pfade) gibt es im Linux-Kernel über
   `fib_multipath_hash_policy 3` (inner L4) oder via MPTCP — im echten AI-Netz machen das
   UEC/Ethernet-Fabrics mit „flowlet“- bzw. „packet spraying“-Modi.

**Frage:** Warum ist Packet Spraying für AI-Collectives mit sehr großen Flows entscheidend,
während es in klassischen Enterprise-Netzen oft verpönt ist (Paket-Umordnung, TCP-Performance)?

---

## Aufgabe 5 — Ring-AllReduce-Simulation (Python, ohne Container)

```bash
python3 ring_allreduce.py --nodes 8 --size 1.0 --bw 10
python3 ring_allreduce.py --nodes 256 --size 1.0 --bw 10
```

**Beobachtung:** Der Parameter-Server skaliert **O(n)** — die Zeit wächst mit jeder GPU.
Der Ring-AllReduce skaliert **O(1)** (bis auf das konstante 2·S/B). Der Speedup wächst
mit der Cluster-Größe.

**Frage:** Mit welchem Nachteil „bezahlt“ der Ring seinen Speedup? (Hinweis: wie viele
Kommunikations-Schritte braucht er, und was passiert, wenn einer der n Links/Latenzen
schlechter ist — Straggler im Ring?)

---

## Aufgabe 6 — Diskussion: IB, RoCE, UEC, Rail-Optimized

Ohne Messung, als Lernzielkontrolle (Bezug: Vorlesung L13/L14):

- **InfiniBand vs. RoCEv2 vs. UEC (Ultra Ethernet):** was gewinnt UEC gegenüber RoCEv2?
  (Stichworte: lossless-optional, Multi-Packet-Spraying, Standard-Ethernet-Switches)
- **PFC vs. DCQCN:** was ist der Unterschied, und warum braucht DCQCN PFC als „Hint“?
- **Rail-optimized Topologie:** warum verbindet sie „GPU i auf Rail j“ bevorzugt — und was
  spart das gegenüber dem klassischen Leaf-Spine (Stichworte: ein Rail = eine Spine-Gruppe,
  AllReduce bleibt „in der Rail“).

---

## Verifikationstabelle

| # | Erwartung | Wie prüfen |
|---|---|---|
| 1 | BGP steht, ECMP aktiv (2 Nexthops) | `show ip bgp summary`, `ip route show 172.23.29.0/24` |
| 2 | agg erreicht alle Worker | `ping` von agg zu w1 und w5 |
| 3 | Incast 8 Worker (1 Gbit/s): Summe ~1000 Mbit/s, große Varianz (verifiziert: 64–293), Retransmits > 0 | `sh incast.sh 8 10` |
| 4 | Incast 2 Worker: fair (~480 je), 0 Retransmits (verifiziert: 473/487) | `sh incast.sh 2 10` |
| 5 | Mit ECN: weniger Retransmits, weniger Varianz | Vergleich der JSON-Ergebnisse vor/nach |
| 6 | Ein Flow = ein Pfad (ECMP-Hash) | `ip route get … from …` auf leaf2 |
| 7 | Ring-AllReduce skaliert O(1), Parameter-Server O(n) | `python3 ring_allreduce.py --nodes 8/256` |

---

## Troubleshooting

| Symptom | Ursache | Lösung |
|---|---|---|
| `ping` von agg zu w5 schlägt fehl | BGP noch nicht konvergiert | 60 s warten; `show ip bgp summary` auf leaf1 |
| Nur 1 Nexthop statt 2 | eBGP-Multipath braucht gleiche Nachbar-AS | Beide Spines in AS 65001 (wie konfiguriert); `show running-config` prüfen |
| `iperf3: command not found` | alpine-Basisimage hat kein iperf3 | installiert das Topology-File per `apk add -q iperf3` — bei manuellen Containern nachziehen |
| `unable to connect to server` | Server-Port falsch oder Server beschäftigt | pro Worker ein eigener Port (5201+i); `netstat -ltn` auf agg prüfen |
| 0 Mbit/s trotz connect | tbf mit zu kleinem `burst` droppt alles | htb statt tbf verwenden (siehe Aufgabe 1) |
| Werte weit über 1 Gbit/s | Aggregator-Port nicht geformt | htb-Shaping aus Aufgabe 1, Schritt 0 anwenden |
| Worker-Route fehlt/Fehler bei `ip route add default` | mgmt-Default-Route kollidiert | Topology-File nutzt `172.23.0.0/16`-Route (nicht `default`) |
| Nur 1 Nexthop statt 2 | NHT-Race nach Deploy | `pkill bgpd` auf dem Leaf (watchfrr respawnt) |
| `sh incast.sh` findet keine Ergebnisse | iperf3 noch nicht fertig | 5 s Wartezeit nach `DUR` im Skript, ggf. erhöhen |

---

## Bezug zur Vorlesung

- **L13 (Netze für KI: Training):** Incast/AllReduce-Muster, Rail-optimized Topologie, IB/RoCE/UEC
- **L14 (Congestion & Ausblick):** Tail-Latency/Straggler, ECN/AQM/DCQCN, PFC, Packet Spraying
- **Peterson/Davie 7E:** §5.3 (Congestion Control), §5.2 (Reliable Byte Stream), K8-Slides
