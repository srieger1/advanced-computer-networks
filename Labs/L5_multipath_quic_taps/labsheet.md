# Lab L5 — Transport Services (TAPS): Protokollauswahl per Racing

**Advanced Computer Networks · HS Fulda · MMNet**
Praxis-Teil zum Paper *„An Open Source Implementation of IETF Transport Services over QUIC,
TCP and UDP“* (Hovind, Islam, Fairhurst, Welzl — ANRW '26, [DOI](https://doi.org/10.1145/3822163.3827933))
und den IETF-Specs RFC 9621–9623. Wir benutzen **CTaps**, die erste Open-Source-TAPS-Implementierung
mit QUIC ([github.com/ikhovind/CTaps](https://github.com/ikhovind/CTaps), MIT).

---

## Lernziele

- Verstehen, wie eine **Transport-unabhängige API** funktioniert: Die Anwendung sagt, *was* sie
  braucht (`TransportProperties`), nicht *womit* sie es bekommt — Protokollwahl, Konfiguration und
  Racing liegen *unterhalb* der API (Paper §1).
- Die zentralen TAPS-Objekte praktisch kennen: **Preconnection**, **Connection**, **Listener**,
  **Message** (RFC 9622).
- **Candidate Racing** im Log nachvollziehen: Kandidaten werden gesammelt, versetzt gestartet, der
  erste erfolgreiche gewinnt — TCP-Fallback analog zu Happy Eyeballs.
- Die **Feature-Unterschiede** von TCP und QUIC aus Sicht der API einordnen (Multistreaming,
  Message Boundaries, Security Parameters) — und warum dieselbe Anwendung ohne Codeänderung auf
  beiden laufen kann.
- Code-Aufwand reflektieren: TAPS-Client vs. separate TCP- und QUIC-Clients (Paper Tab. 1: ca. 27 %
  weniger Code).

## Voraussetzungen

- **Docker** (wie in allen ACN-Labs): unter Linux/WSL2 nativ, unter macOS in einer arm64-VM —
  für den Mac die OrbStack-Anleitung im [Labs-README](../README.md) folgen.
- Kein weiteres Werkzeug nötig (kein Nix, kein CMake auf dem Host — die Toolchain kommt aus dem
  Lab-Image, das Sie selbst bauen).
- **Internet für den ersten Build** — danach läuft alles offline auf Loopback.
- Git-Grundlagen, C-Grundkenntnisse (Lesen, kleine Änderungen).

**Aufwand:** ca. 60–90 Minuten · Bearbeitung in Zweiergruppen empfohlen

---

## Setup

```bash
git clone --recurse-submodules https://github.com/srieger1/taps-demo
cd taps-demo

docker build -t acn-l5-taps:2026.10 .      # Toolchain-Image (einmalig)
# hängt der Image-Build (DNS/MTU): docker build --network=host -t acn-l5-taps:2026.10 .
# alternativ das vorgebaute CI-Image:
#   docker pull ghcr.io/srieger1/acn-l5-taps:2026.10
#   docker tag ghcr.io/srieger1/acn-l5-taps:2026.10 acn-l5-taps:2026.10
docker run -it --rm --user "$(id -u):$(id -g)" -v "$PWD":/taps-demo acn-l5-taps:2026.10
```

Sie sind jetzt in einem Ubuntu-24.04-Container mit CMake/Ninja/OpenSSL; das Repo ist unter
`/taps-demo` gemountet (Änderungen dort landen auf dem Host — wichtig für Aufgabe 4). Mit
`--user` gehören alle Build-Artefakte **Ihrem** Benutzeraccount — ohne das Flag schreibt der
Container als `root` ins Mount und Löschen auf dem Host wird mühsam.
Im Container bauen Sie einmalig alles:

```bash
bash build.sh            # CTaps + Demo + Zertifikate (idempotent, Erst-Build braucht Netz)
```

Der Server lauscht auf **Port 1234** (Loopback, alles im Container). Er besteht aus **zwei
Listenern** (TCP-Socket + UDP-Socket für QUIC), weil in CTaps v0.3.0 jeder Listener an genau
*ein* Protokoll gebunden ist — ein tieferer Einblick, den Sie in Aufgabe 3 noch brauchen.

Kurzer Funktionstest:

```bash
./demo/run-1-tcp.sh
```

Erwartet: `[client] received: "ping" (selected: TCP)` und Exit-Code 0.

> [!TIP]
> Lesen Sie beim Arbeiten die Logs der CTaps-Bibliothek (INFO-Zeilen) mit — sie zeigen den
> Kandidatenbaum, das Racing und den Gewinner-Protokollstapel direkt.

---

## Aufgabe 1 — Echo über TCP: erste Berührung mit der TAPS-API

```bash
./demo/run-1-tcp.sh
```

1. Starten Sie die Station und ordnen Sie die Ausgabe den API-Konzepten zu:
   Wo sehen Sie **Preconnection** (Konfiguration), **Initiate** (Verbindungsaufbau),
   **Ready**-Callback, **Send** und **Receive**?
2. Lesen Sie `demo/echo_client.c` und `demo/echo_server.c`. Finden Sie die Stellen, an denen die
   Transport gewählt wird — und die Stellen, die *unabhängig* vom Transport sind.
3. **Frage:** Der Client setzt `preserveMsgBoundaries=AVOID`. Warum wählt CTaps daraus TCP und
   nicht QUIC? (Hinweis: Auswahl-Property, keine Requirement — was ist der Unterschied zwischen
   `REQUIRE`/`PROHIBIT` und `PREFER`/`AVOID`?)

## Aufgabe 2 — Derselbe Code über QUIC

```bash
./demo/run-2-quic.sh
```

1. Vergleichen Sie die Logs mit Station 1. Was ist gleich, was anders?
2. Der **Anwendungscode ist identisch** — geändert haben sich nur die `TransportProperties`
   (`multistreaming=REQUIRE`, `reliability=REQUIRE`) plus **Security Parameters** (ALPN, Zertifikate).
   Erklären Sie: Warum braucht QUIC die Zertifikate/ALPN, TCP aber nicht?
3. **Experiment:** Löschen Sie die Zertifikate (`rm demo/certs/*.pem`) und starten Sie Station 2
   erneut. Der Client bricht mit Exit-Code 3 und Hinweis ab — kein Hängen. Wiederherstellen mit
   `bash build.sh`.

## Aufgabe 3 — Racing mit Fallback

```bash
./demo/run-3-racing.sh
```

Hier bietet der Server **nur TCP** an, der Client racet aber QUIC gegen TCP
(`reliability=REQUIRE`, `multistreaming=PREFER`). Suchen Sie im Log nach:

```
Racing with 4 candidates
Candidate protocol is: QUIC     # Kandidaten 1–2: QUIC scheitern
Candidate protocol is: TCP
ct_connection_t attempt N succeeded with protocol TCP
Canceling all attempts except winner
```

1. Erklären Sie die Kandidatenreihenfolge: Warum werden QUIC-Kandidaten zuerst gestartet, auch
   wenn TCP am Ende gewinnt? Welche Eigenschaft des Racing-Mechanismus verhindert hier ein
   „ewiges Warten“ (versetzter Start, *staggered racing*)?
2. **Frage:** Dieser Fallback ist das Transport-Äquivalent zu welchem bekannten Web-Algorithmus?
   (Sie kennen ihn aus der Vorlesung zu IPv6-Migration.)
3. Gegenüberstellung: Starten Sie zusätzlich `./demo/run-2-quic.sh` — dort **gewinnt** QUIC.
   Was entscheidet in beiden Fällen, wer gewinnt: die API, die Anwendung oder der Zustand des Servers?

## Aufgabe 4 — Eigene TransportProperties (Freie Wahl)

Ändern Sie auf dem **Host** in `demo/echo_client.c` eine Property, bauen im Container neu
(`cmake --build build --target echo_client`) und beobachten Sie, wie sich die Protokollauswahl
ändert. Vorschläge:

1. `preserveMsgBoundaries` auf `REQUIRE` statt `AVOID` und gegen den TCP-only-Server
   (`./demo/run-1-tcp.sh`-Variante) verbinden: Welche Kandidaten bleiben übrig, was passiert?
2. Server mit `--transports=tcp+quic` starten (nimmt beide Protokolle, derselbe Port 1234 —
   warum kollidieren die Sockets nicht?) und beide Client-Modi dagegen laufen lassen.
3. Der Server-Log zeigt pro Verbindung `connection received via <Protokoll>`. Wie viele
   Codezeilen hätten Sie ändern müssen, wenn der Server stattdessen native TCP- *und* QUIC-Sockets
   selbst verwalten müsste? (Diskussionsfrage, vgl. Paper Tab. 1.)

---

## Verifikationstabelle

| Prüfpunkt | Erwartung | ✓ |
|---|---|---|
| `./demo/run-1-tcp.sh` | `[client] received: "ping" (selected: TCP)`, Exit 0 | ☐ |
| `./demo/run-2-quic.sh` | `[client] received: "ping" (selected: QUIC)`, Exit 0 | ☐ |
| `./demo/run-3-racing.sh` | Log: QUIC-Kandidaten scheitern → `succeeded with protocol TCP`, `selected: TCP`, Exit 0 | ☐ |
| Server `--transports=tcp+quic` + Client `--transport=quic` | `selected: QUIC` | ☐ |
| Server `--transports=tcp+quic` + Client `--transport=tcp` | `selected: TCP` | ☐ |
| Client ohne Zertifikate (Aufgabe 2.3) | Klare Fehlermeldung, Exit 3, kein Hängen | ☐ |
| Zweiter Server auf Port 1234 | `Address already in use`, Exit 1 | ☐ |

## Troubleshooting

| Symptom | Ursache / Fix |
|---|---|
| `Port 1234 belegt`, Server stirbt mit Exit 1 | Alter Prozess: `ss -tlnp -ulnp \| grep 1234`, dann killen |
| Client bricht mit „certificates missing“ ab (Exit 3) | `bash build.sh` nachholen (erzeugt `demo/certs/cert.pem`/`key.pem`) |
| Zertifikate neu erzeugen | `rm demo/certs/*.pem && bash build.sh` (gen-certs.sh ist idempotent) |
| Build hängt beim ersten Mal | Erst-Build braucht Netz (FetchContent: libuv, picoquic); Proxy/MTU beachten |
| Änderungen in Aufgabe 4 erscheinen nicht | Editieren Sie auf dem **Host** (gemountetes Verzeichnis) und bauen im **Container** neu |
| Image-Build schlägt fehl (WSL2/VPN, DNS/MTU) | Wie im Labs-README beschrieben: `docker build --network=host` |

## Bezug zur Vorlesung

- **Transport Services (RFC 9621/9622/9623):** die API-Schicht, die wir hier benutzen —
  Preconnection → Initiate/Listen → Ready → Send/Receive.
- **Racing & Happy Eyeballs:** Candidate Gathering/Pruning nach `REQUIRE`/`PROHIBIT`, Sortierung
  nach `PREFER`/`AVOID`, versetzter Start (RFC 8305-Analogie).
- **QUIC:** Multistreaming, TLS 1.3 integriert (Zertifikate/ALPN), Fallback-Fähigkeit gegenüber TCP.
- **Code-Reduktion:** eine TAPS-Client-Codebasis statt separater TCP- und QUIC-Clients (Paper Tab. 1).

Das Lab und die Demo-Implementierung stehen als Open Source (MIT) unter
<https://github.com/srieger1/taps-demo>.
