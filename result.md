# Server-Performance Benchmark & Vergleichsbericht

Dieser Bericht vergleicht die Performance von fünf verschiedenen Server-Instanzen (Zap Dedicated Server, Zap vServer, Hetzner Cloud Dedicated, Hetzner Cloud Regular und Hetzner Dedicated Server). Zudem enthält er die Dokumentation der I/O-Optimierung auf dem Zap Dedicated Server, wodurch eine erhebliche Leistungssteigerung bei Datenbank- und Disk-Schreiboperationen erzielt wurde.

> Interaktiver Vergleich: [benchmark-vergleich.html](benchmark-vergleich.html) (Systeme auswählen, Balken-/Tabellenansicht).

---

## 1. Übersicht der Benchmark-Ergebnisse

In der folgenden Tabelle sind die wichtigsten Kennzahlen der fünf Systeme gegenübergestellt.

> **⚠ Warnung zu `barrier=0` / `nobarrier`:** Die Zap-Dedicated-Werte wurden mit deaktivierten Flush-Barrieren auf einer Consumer-NVMe ohne Power Loss Protection gemessen. Dadurch garantiert `fsync` keine Durability mehr. **Das wird nicht empfohlen**: Laut Zap ist bei den Dedicated-Servern in Eygelshoven kein automatischer, geordneter Shutdown bei Stromausfall eingerichtet. Bei den dokumentierten Ausfällen am 25.10. und 10.12. gingen betroffene Server ohne sauberes Herunterfahren offline (ca. 12 Minuten bzw. rund 4 Stunden 10 Minuten). Datenbank- oder Dateisystem-Korruption ist in diesem Szenario möglich. Die Zap-Werte unten zeigen daher nur, was ohne Durability erreichbar wäre. Eine Messung ohne `barrier=0` auf einem neuen Server steht noch aus.

*Hinweis: Der **Zap Dedicated Server** zeigt die Werte **nach** der Kernel-I/O-Optimierung (`nobarrier` / `noatime` / Power-State Latency Tuning), also **mit `barrier=0` (nicht empfohlen)**.*

| Benchmark / Metrik | Zap Dedicated (mit `barrier=0`, nicht empfohlen) | Zap vServer (4 Kerne) | Hetzner Cloud Dedicated (4 Kerne) | Hetzner Cloud Regular (8 Kerne) | Hetzner Dedicated Server (32 Kerne) | Hetzner Dedicated Server getunt (32 Kerne) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **CPU Cores** | **32 Kerne** | 4 Kerne | 4 Kerne | 8 Kerne | 32 Kerne | 32 Kerne |
| **CPU Single-Core** | **2.660,49 ev/s** | 1.298,03 ev/s | 1.666,25 ev/s | 1.649,53 ev/s | 2.174,31 ev/s | 2.161,80 ev/s |
| **CPU Multi-Core** | **40.435,52 ev/s** (15.2x) | 5.104,55 ev/s (3.93x) | 3.622,73 ev/s (2.17x) | 13.207,93 ev/s (8.01x) | 34.819,67 ev/s (16.01x) | 34.734,42 ev/s (16.07x) |
| **RAM Read Speed** | **106.817,02 MiB/s** | 36.690,16 MiB/s | 47.413,70 MiB/s | 54.399,01 MiB/s | 69.902,36 MiB/s | 63.804,64 MiB/s |
| **RAM Write Speed** | **40.853,02 MiB/s** | 19.271,95 MiB/s | 30.713,91 MiB/s | 31.456,76 MiB/s | 37.451,39 MiB/s | 37.665,33 MiB/s |
| **Net Download** | 1,64 Gbit/s | 0,96 Gbit/s | 3,50 Gbit/s | **4,03 Gbit/s** | 0,93 Gbit/s | 0,92 Gbit/s |
| **Net Upload** | 7,71 Gbit/s | 1,05 Gbit/s | **16,95 Gbit/s** | 15,20 Gbit/s | 0,95 Gbit/s | 0,95 Gbit/s |
| **Net Latency (Jitter)** | 3,900 ms (0,465 ms) | 4,689 ms (2,548 ms) | 3,794 ms (0,019 ms) | 3,735 ms (0,060 ms) | 1,368 ms (1,216 ms) | 1,367 ms (1,158 ms) |
| **Sysbench Read** | **276,24 MiB/s** | 47,34 MiB/s | 34,42 MiB/s | 34,00 MiB/s | 185,07 MiB/s | 187,45 MiB/s |
| **Sysbench Write** | **184,16 MiB/s** | 31,56 MiB/s | 22,95 MiB/s | 22,66 MiB/s | 123,38 MiB/s | 124,97 MiB/s |
| **Sysbench Latency** | **0,05 ms** | 0,42 ms | 0,20 ms | 0,20 ms | 0,07 ms | 0,07 ms |
| **FIO DB Commit (Write)** | **1.328,00 MiB/s** | 30,50 MiB/s | 42,10 MiB/s | 35,60 MiB/s | 751,00 MiB/s | 747,00 MiB/s |
| **FIO fsync Latenz** | **0,10 ms** (104,6 µs) | 5,02 ms (5.018 µs) | 3,77 ms | 4,47 ms | 0,20 ms (195,7 µs) | 0,20 ms (196,4 µs) |
| **FIO fdatasync (QD1)** | **278,00 MiB/s** (12,4 µs) | 9,34 MiB/s (383,9 µs) | 5,11 MiB/s (749,3 µs) | 5,68 MiB/s (675,4 µs) | 184,00 MiB/s (18,3 µs) | 181,00 MiB/s (18,4 µs) |
| **FIO Parallel Write (QD16)** | **1.660,00 MiB/s** (37,1 µs) | 14,80 MiB/s (3,98 ms) | 6,91 MiB/s (8,52 ms) | 6,46 MiB/s (9,11 ms) | 478,00 MiB/s (128,8 µs) | 477,00 MiB/s (129,1 µs) |


---

## 2. Vorher-Nachher-Vergleich: Zap Dedicated Server

Vor der Optimierung bremste die verbaute Consumer-NVMe (**Crucial P5 Plus 2TB**, Modell `CT2000P510SSD8`) synchrone Schreibvorgänge extrem aus. Da der SSD die Hardware-basierte **Power Loss Protection (PLP)** fehlt, musste bei jedem `fsync` der Cache vollständig in die Flash-Zellen geleert werden, was zu Latenzen von über **26 ms** führte. Zudem verursachten NVMe-Power-Saving-States Aufwach-Latenzen.

Durch das Deaktivieren der Flush-Barrieren im Dateisystem (`nobarrier`) und Deaktivieren der NVMe-Energiesparmodi greift nun der schnelle SSD-RAM-Cache lückenlos und ohne Latenzspitzen:

| Metrik | Vorher (Standard) | Nachher (`nobarrier` + Tuning) | Leistungssteigerung |
| :--- | :---: | :---: | :---: |
| **Sysbench Read** | 9,78 MiB/s | **276,24 MiB/s** | **~28x schneller** |
| **Sysbench Write** | 6,52 MiB/s | **184,16 MiB/s** | **~28x schneller** |
| **Sysbench Latenz** | 0,69 ms | **0,05 ms** | **13x geringere Latenz** |
| **FIO DB Commit (Write)** | 6,17 MiB/s | **1.328,00 MiB/s** | **~215x schneller** |
| **FIO fsync-Latenz** | 26.123,66 µs (~26,1 ms) | **104,59 µs (~0,10 ms)** | **250x geringere Latenz** |
| **FIO fdatasync (QD1)** | 5,27 MiB/s | **278,00 MiB/s** | **~52x schneller** |
| **FIO Parallel Write (QD16)** | 5,35 MiB/s | **1.660,00 MiB/s** | **~310x schneller** |

### 2b. Gegenprobe: Hetzner Dedicated Server (ungetunt vs. getunt)

Zum Vergleich wurde `io-optimize.sh` auch auf dem Hetzner Dedicated Server ausgeführt (ohne `--unsafe-nobarrier`, also ohne `barrier=0`):

| Metrik | Ungetunt | Getunt | Differenz |
| :--- | :---: | :---: | :---: |
| **Sysbench Read** | 185,07 MiB/s | 187,45 MiB/s | +1,3 % |
| **Sysbench Write** | 123,38 MiB/s | 124,97 MiB/s | +1,3 % |
| **FIO DB Commit (Write)** | 751 MiB/s | 747 MiB/s | −0,5 % |
| **FIO fsync-Latenz** | 195,7 µs | 196,4 µs | +0,4 % |
| **FIO fdatasync (QD1)** | 184 MiB/s | 181 MiB/s | −1,6 % |
| **FIO Parallel Write (QD16)** | 478 MiB/s | 477 MiB/s | −0,2 % |

Alle Abweichungen liegen im Messrauschen. Auf diesem System (niedrige `fsync`-Latenz bereits im Standard-Setup) bringen Power-State-Tuning, Scheduler und `noatime` nichts Messbares. Der große Sprung auf dem Zap Dedicated stammt damit praktisch vollständig von `barrier=0` (Consumer-NVMe ohne PLP).

---

## 3. Durchgeführte Optimierungsschritte (Zap Dedicated)

> **Hinweis:** Schritt 3 (`barrier=0`) wird nicht empfohlen, siehe Warnung oben. Die Schritte 1, 2 und `noatime` sind unkritisch.

1. **NVMe Power-Saving Deaktivierung (GRUB Boot-Parameter):**
   Um Aufwach-Latenzen (Micro-Stuttering) des NVMe-Controllers bei kurzen Schreibbefehlen zu verhindern, wurden die Power-Saving C-States der NVMe vollständig deaktiviert. In `/etc/default/grub`:
   ```bash
   GRUB_CMDLINE_LINUX_DEFAULT="quiet nvme_core.default_ps_max_latency_us=0"
   ```
   Anschließend wurde die Boot-Konfiguration neu generiert:
   ```bash
   update-grub
   ```

2. **I/O-Scheduler Umstellung:**
   Für das NVMe-Laufwerk `/dev/nvme0n1` wurde der Scheduler auf `none` umgestellt, um unnötigen Kernel-Queue-Overhead zu vermeiden. Dauerhaft eingerichtet über `/etc/udev/rules.d/60-nvme-scheduler.rules`:
   ```bash
   ACTION=="add|change", KERNEL=="nvme[0-n]*", ATTR{queue/scheduler}="none"
   ```

3. **Dateisystem-Anpassung (`/etc/fstab`):**
   Ergänzung der Mount-Optionen um `noatime` und `barrier=0` (`nobarrier`):
   ```text
   UUID=a8e61c3a-638e-4916-b107-92d6d543efec / ext4 errors=remount-ro,noatime,barrier=0 0 1
   ```

4. **Neuladen der Konfiguration:**
   ```bash
   systemctl daemon-reload
   mount -o remount /
   ```

---

## 4. Fazit & Einordnung der Systeme

* **Zap Dedicated Server:** Bei CPU und RAM das stärkste System (32 Kerne). Die I/O-Spitzenwerte (1.328 MiB/s DB-Commit, 0,10 ms `fsync`) entstehen aber nur mit `barrier=0`, das wegen fehlendem geordnetem Shutdown bei Stromausfall bei Zap **nicht empfohlen** wird. Ohne `barrier=0` liegt er bei der Disk-I/O weit darunter (vorher: 26 ms `fsync`, 6 MiB/s DB-Commit). Eine neue Messung ohne `barrier=0` steht aus.
* **Zap vServer (4 Kerne):** Belegt im Gesamtfeld den letzten Platz bei CPU-, RAM- und I/O-Leistung. Mit 1.298 Single-Core-Events/s, 5,02 ms `fsync`-Latenz und einer synchronen 1-Gbit/s-Netzanbindung eignet er sich primär für leichte Hilfsdienste, Entwicklungsumgebungen oder als Backup-Node.
* **Hetzner Dedicated Server (32 Kerne):** Zweitbestes System im Feld, gemessen ohne und mit I/O-Tuning (siehe Abschnitt 2b): Das Tuning brachte hier keinen messbaren Effekt. Bei CPU (34.820 ev/s Multi-Core), RAM (69.902 MiB/s Read) und I/O (751 MiB/s DB-Commit, 0,20 ms fsync, 478 MiB/s bei QD16) liegt er klar vor allen Cloud-VMs und knapp hinter dem *optimierten* Zap Dedicated. Wichtig: Der Zap-Wert beruht auf `barrier=0` und ist nicht mit echter fsync-Durability vergleichbar, der Hetzner-Wert dagegen schon (sofern keine Barrieren deaktiviert sind). Schwächer ist nur die Netzanbindung (~0,95 Gbit/s Up/Down), dafür mit der niedrigsten Latenz (1,37 ms), allerdings bei höherem Jitter (1,2 ms).
* **Hetzner Cloud-VMs:** Bieten ein solides Mittelfeld. Hetzner punktet vor allem durch die überlegene Netzwerkanbindung (15–17 Gbit/s Upload), bleibt bei der Disk-I/O (`fsync` 3,8–4,5 ms) aber weit hinter den Dedicated-Servern.
