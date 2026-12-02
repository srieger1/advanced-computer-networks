#!/usr/bin/env python3
"""Ring-AllReduce-Simulation für Lab L6 (Networking for AI).

Vergleicht drei Kommunikationsmuster für ein verteiltes Training (Größe des
Gradient-Buffers S, n GPUs, Bandbreite B pro Link):

  1. Parameter-Server (Baum-Stern):   alle senden an einen Root, Root verteilt zurück
  2. Ring-AllReduce:                  n-1 Schritte im Ring, jeder sendet/empfängt S/n
  3. Hierarchisch (nur Plausibilität): Intra-Group + Inter-Group (hier: 2 Gruppen)

Ausgabe: Kommunikationszeit und Kommunikationsvolumen pro Link, normiert.

Bezug zur Vorlesung (L13/L14): Während der Parameter-Server am Root-Link zum
Flaschenhals wird (Skalierung ~ O(n·S/B) — genau der Incast aus dem Lab-Teil 1),
skaliert der Ring mit ~ O(2·S/B) unabhängig von n. Das erklärt, warum moderne
AI-Fabrics (NCCL, NVIDIA Collective Communications Library) AllReduce als
Ring/Tree über die Rail-optimierte Topologie fahren.
"""

import argparse


def fmt(t):
    return f"{t:8.2f}"


def main():
    p = argparse.ArgumentParser(description=__doc__,
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--nodes", type=int, default=8, help="Anzahl GPUs/Worker (default 8)")
    p.add_argument("--size", type=float, default=1.0,
                   help="Gradient-Buffer S in GB (default 1.0)")
    p.add_argument("--bw", type=float, default=10.0,
                   help="Bandbreite pro Link in Gbit/s (default 10)")
    args = p.parse_args()

    n = args.nodes
    S = args.size          # GB
    B = args.bw / 8.0      # Gbit/s -> GB/s

    # 1) Parameter-Server (Stern): jeder Worker sendet S an Root, Root sendet S zurück an alle
    #    Engpass: der Root-Link — der Root muss n × S empfangen und n × S senden.
    ps_time = (2 * n * S) / B
    ps_link = 2 * n * S          # Volumen über den Root-Link (in GB)

    # 2) Ring-AllReduce: n-1 Schritte; pro Schritt sendet jeder Node S/n und empfängt S/n.
    #    Zeit: 2*(n-1)/n * S / B  (reduce-scatter + allgather)
    ring_time = (2 * (n - 1) / n * S) / B
    ring_link = 2 * (n - 1) / n * S   # Volumen pro Link

    # 3) Hierarchisch (2 Gruppen à n/2): Intra-Group-Ring, dann Inter-Group über 2 "Rail"-Links
    g = max(2, n // 2)
    intra = (2 * (g - 1) / g * S) / B
    inter = (2 * S) / B / 2      # 2 Spine-/Rail-Links teilen sich den Inter-Group-Transfer
    hier_time = intra + inter

    print(f"n = {n} GPUs, S = {S} GB, B = {args.bw} Gbit/s pro Link")
    print()
    print(f"{'Muster':<22}{'Zeit [s]':>10}{'Volumen Root-Link [GB]':>26}")
    print(f"{'Parameter-Server':<22}{fmt(ps_time):>10}{ps_link:>26.2f}")
    print(f"{'Ring-AllReduce':<22}{fmt(ring_time):>10}{ring_link:>26.2f}")
    print(f"{'Hierarchisch (2 Gruppen)':<22}{fmt(hier_time):>10}{2 * S:>26.2f}")
    print()
    print(f"Speedup Ring vs. Parameter-Server: {ps_time / ring_time:.2f}x")
    print(f"Skalierung Parameter-Server: O(n) — Zeit wächst mit jedem GPU")
    print(f"Skalierung Ring:              O(1) — unabhängig von n (bis 2·S/B)")
    print()
    print("Bezug zum Lab: Szenario 1 (Incast auf den Aggregator) zeigt exakt den")
    print("Parameter-Server-Engpass: 8 Sender x 10 Gbit/s auf einen 10-Gbit/s-Port.")
    print("Der Ring-AllReduce verteilt das Volumen gleichmäßig über alle Links —")
    print("dafür braucht die Fabric ECMP + Packet Spraying (Szenario 3).")


if __name__ == "__main__":
    main()
