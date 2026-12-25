#!/bin/bash
# Poprawka do instalacji changedetection: twarde limity pamięci i procesora, Chrome bez karty graficznej.
# Usługi startują dopiero wtedy, gdy limity są ustawione i sprawdzone. Uruchamiać jako root.
set -Eeuo pipefail
SYS=/etc/systemd/system
STRONA_TESTOWA=${STRONA_TESTOWA:-https://example.com/}
USLUGI="cd-straznik.timer cd-chrome.timer changedetection.service cd-przegladarka.service"

stop() { systemctl disable --now $USLUGI >/dev/null 2>&1 || true; }
blad() { trap - ERR; stop; echo; echo "BŁĄD: $*"; echo "Wszystko zostawiłem wyłączone. Wklej mi cały ten tekst."; exit 1; }
trap 'blad "poprawka stanęła w linii $LINENO."' ERR

[ "$(id -u)" = 0 ] || { echo "Uruchom jako root."; exit 1; }
[ -f $SYS/cd-przegladarka.service ] || { echo "Nie ma tu instalacji changedetection z Chrome. Nic nie zmieniłem."; exit 1; }

echo "== 1/4 Zatrzymuję changedetection i Chrome"
stop

echo "== 2/4 Ślady po zawieszeniu"
for B in -1 0; do
  journalctl -k -b $B --no-pager 2>/dev/null \
    | grep -iE 'out of memory|oom-kill|i915.*(hang|reset|error)|gpu hang|soft lockup|hung task|blocked for more|i/o error|critical temp|overheat|throttl' \
    | tail -8 | cut -c1-200 || true
done
free -m | sed -n '1,3p'

echo "== 3/4 Limity"
mkdir -p $SYS/cd-przegladarka.service.d $SYS/changedetection.service.d
rm -f $SYS/cd-przegladarka.service.d/gpu.conf
cat > $SYS/cd-przegladarka.service.d/limity.conf <<'EOF'
[Service]
# Po przekroczeniu pamięci ginie karta albo Chrome, nigdy reszta komputera
MemoryMax=1400M
MemorySwapMax=128M
OOMPolicy=continue
OOMScoreAdjust=500
CPUQuota=200%
CPUWeight=20
IOWeight=20
Nice=10
TasksMax=1000
RestartSec=20
# Bez dostępu do karty graficznej
DevicePolicy=closed
EOF
cat > $SYS/changedetection.service.d/limity.conf <<'EOF'
[Service]
MemoryMax=700M
MemorySwapMax=128M
OOMScoreAdjust=300
CPUQuota=100%
CPUWeight=30
IOWeight=20
Nice=5
TasksMax=500
EOF
systemctl daemon-reload

# Czy ten system naprawdę pilnuje limitu: proces próbuje wziąć 300 MB przy limicie 100 MB i musi zginąć
if systemd-run --quiet --wait --collect -p MemoryMax=100M -p MemorySwapMax=0 \
     python3 -c "x = bytearray(300 * 1024 * 1024); x[::4096] = b'1' * len(x[::4096])" >/dev/null 2>&1; then
  blad "system nie pilnuje limitu pamięci."
fi
echo "Limit pamięci działa."

echo "== 4/4 Uruchamiam Chrome, potem changedetection"
systemctl enable --now cd-przegladarka.service >/dev/null 2>&1
[ "$(cat /sys/fs/cgroup/system.slice/cd-przegladarka.service/memory.max)" = 1468006400 ] || blad "limit Chrome się nie ustawił."
for _ in $(seq 60); do curl -fs --noproxy '*' -o /dev/null http://127.0.0.1:9222/json/version && break; sleep 1; done
( cd /var/lib/changedetection && runuser -u cdio -- env HOME=/var/lib/changedetection \
    /opt/changedetection/venv/bin/python /opt/changedetection/sprawdz.py "$STRONA_TESTOWA" ) || blad "Chrome nie przeszedł testu."
systemctl enable --now changedetection.service >/dev/null 2>&1
[ "$(cat /sys/fs/cgroup/system.slice/changedetection.service/memory.max)" = 734003200 ] || blad "limit changedetection się nie ustawił."
systemctl enable --now cd-straznik.timer cd-chrome.timer >/dev/null 2>&1
sleep 15
free -m | sed -n '1,3p'
echo
echo "GOTOWE. Chrome ma najwyżej 1400 MB, changedetection 700 MB, karta graficzna jest wyłączona."
