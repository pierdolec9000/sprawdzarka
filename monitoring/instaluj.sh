#!/bin/bash
# Grafana + VictoriaMetrics: statystyki tego komputera (temperatura, procesor, RAM, dysk, sieć).
# Debian 13, bez Dockera, uruchamiać jako root. Można uruchomić ponownie: dane i hasło zostają.
#   bash instaluj.sh        instaluje
#   bash instaluj.sh usun   usuwa wszystko razem z danymi
set -Eeuo pipefail

VM_WERSJA=v1.159.0
VM_SHA256=0c618112363f0e9e98969f344e3d8f478a523a8e040eb87c386d9d722806127f
USLUGI="grafana-server.service victoria-metrics.service prometheus-node-exporter.service"
KONF=/etc/grafana-wyse.env
LOG=/root/grafana-instalacja.log
export DEBIAN_FRONTEND=noninteractive

[ "$(id -u)" = 0 ] || { echo "Uruchom jako root."; exit 1; }

if [ "${1:-}" = usun ]; then
  systemctl disable --now $USLUGI >/dev/null 2>&1 || true
  apt-get purge -y grafana prometheus-node-exporter
  rm -rf /etc/systemd/system/grafana-server.service.d /etc/systemd/system/prometheus-node-exporter.service.d
  rm -rf /var/lib/private/victoria-metrics /var/lib/victoria-metrics
  rm -rf /var/lib/grafana /var/log/grafana /etc/grafana /usr/share/grafana
  rm -f /etc/systemd/system/victoria-metrics.service /usr/local/bin/victoria-metrics /etc/victoria-metrics.yml
  rm -f /etc/grafana-wyse.env /etc/dpkg/dpkg.cfg.d/grafana-wyse /root/grafana-instalacja.log
  rm -f /etc/apt/sources.list.d/grafana.list /etc/apt/keyrings/grafana.asc
  systemctl daemon-reload
  echo "Usunięte razem z danymi."
  exit 0
fi

krok() { echo; echo "== $*"; }
blad() {
  trap - ERR
  systemctl disable --now $USLUGI >/dev/null 2>&1 || true
  echo; echo "BŁĄD: $*"
  echo "Grafanę i zbieranie danych zostawiłem wyłączone. Wklej mi wynik: tail -40 $LOG"
  exit 1
}
trap 'blad "instalacja stanęła w linii $LINENO."' ERR

[ "$(dpkg --print-architecture)" = amd64 ] || { echo "Ten skrypt jest tylko dla procesorów amd64."; exit 1; }
: > "$LOG"
WOLNE=$(df -Pm / | awk 'NR==2{print $4}')
if [ ! -f $KONF ]; then
  [ "$WOLNE" -ge 2500 ] || { echo "Za mało miejsca: wolne $WOLNE MB, potrzeba 2500 MB. Nic nie zmieniłem."; exit 1; }
  for P in 3000 8428 9100; do
    if [ -n "$(ss -Hltn "sport = :$P")" ]; then echo "Port $P jest już zajęty. Nic nie zmieniłem."; exit 1; fi
  done
fi

krok "1/4 Limity pamięci (zanim cokolwiek wystartuje)"
mkdir -p /etc/systemd/system/{grafana-server,prometheus-node-exporter}.service.d
cat > /etc/systemd/system/grafana-server.service.d/wyse.conf <<'EOF'
[Service]
EnvironmentFile=/etc/grafana-wyse.env
MemoryMax=450M
MemorySwapMax=64M
OOMScoreAdjust=300
CPUQuota=100%
CPUWeight=30
IOWeight=20
Nice=5
TasksMax=300
EOF
cat > /etc/systemd/system/prometheus-node-exporter.service.d/wyse.conf <<'EOF'
[Service]
# Tylko dla tego komputera, niewidoczne w sieci
ExecStart=
ExecStart=/usr/bin/prometheus-node-exporter --web.listen-address=127.0.0.1:9100 --collector.disable-defaults --collector.cpu --collector.meminfo --collector.diskstats --collector.filesystem --collector.netdev --collector.hwmon --collector.thermal_zone --collector.loadavg --collector.stat --collector.time
MemoryMax=80M
MemorySwapMax=16M
CPUQuota=30%
TasksMax=50
EOF
cat > /etc/systemd/system/victoria-metrics.service <<'EOF'
[Unit]
Description=VictoriaMetrics (historia statystyk komputera)
After=network.target

[Service]
DynamicUser=yes
StateDirectory=victoria-metrics
ExecStart=/usr/local/bin/victoria-metrics -storageDataPath=/var/lib/victoria-metrics -httpListenAddr=127.0.0.1:8428 -retentionPeriod=180d -promscrape.config=/etc/victoria-metrics.yml -memory.allowedBytes=100MB -storage.minFreeDiskSpaceBytes=1GB -search.maxPointsSubqueryPerTimeseries=600000
Restart=always
RestartSec=10
MemoryMax=250M
MemorySwapMax=32M
OOMScoreAdjust=200
CPUQuota=100%
CPUWeight=30
IOWeight=20
Nice=5
TasksMax=200
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes

[Install]
WantedBy=multi-user.target
EOF
cat > /etc/victoria-metrics.yml <<'EOF'
global:
  scrape_interval: 15s
scrape_configs:
  - job_name: wyse
    static_configs:
      - targets: ["127.0.0.1:9100"]
EOF
# Grafana niesie wtyczki do kilkunastu baz danych. Zostaje jedna (i canvas, którego Grafana szuka przy starcie), resztę pomijamy (ok. 550 MB).
cat > /etc/dpkg/dpkg.cfg.d/grafana-wyse <<'EOF'
path-exclude=/usr/share/grafana/data/plugins-bundled/*
path-include=/usr/share/grafana/data/plugins-bundled/prometheus
path-include=/usr/share/grafana/data/plugins-bundled/prometheus/*
path-include=/usr/share/grafana/data/plugins-bundled/canvas
path-include=/usr/share/grafana/data/plugins-bundled/canvas/*
EOF
if [ ! -f $KONF ]; then
  HASLO=$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')
  ( umask 077; cat > $KONF <<EOF
GF_SECURITY_ADMIN_PASSWORD=$HASLO
GF_USERS_DEFAULT_THEME=dark
GF_USERS_DEFAULT_LANGUAGE=pl-PL
GF_USERS_HOME_PAGE=/d/wyse
GF_PLUGINS_PREINSTALL_DISABLED=true
GF_ANALYTICS_REPORTING_ENABLED=false
GF_ANALYTICS_CHECK_FOR_UPDATES=false
GF_ANALYTICS_CHECK_FOR_PLUGIN_UPDATES=false
GF_NEWS_NEWS_FEED_ENABLED=false
GF_UNIFIED_ALERTING_ENABLED=false
GOMEMLIMIT=350MiB
EOF
  )
fi
systemctl daemon-reload

krok "2/4 Pobieram programy (kilka minut, Grafana jest duża)"
apt-get update >>"$LOG" 2>&1
apt-get install -y --no-install-recommends ca-certificates curl prometheus-node-exporter >>"$LOG" 2>&1
mkdir -p /etc/apt/keyrings
curl -fsSL https://apt.grafana.com/gpg-full.key -o /etc/apt/keyrings/grafana.asc 2>>"$LOG"
chmod 644 /etc/apt/keyrings/grafana.asc
echo "deb [signed-by=/etc/apt/keyrings/grafana.asc] https://apt.grafana.com stable main" > /etc/apt/sources.list.d/grafana.list
apt-get update >>"$LOG" 2>&1
apt-get install -y --no-install-recommends grafana >>"$LOG" 2>&1
apt-get clean
POBRANE=$(mktemp -d /tmp/victoria.XXXXXX)
curl -fsSL -o "$POBRANE/vm.tgz" "https://github.com/VictoriaMetrics/VictoriaMetrics/releases/download/$VM_WERSJA/victoria-metrics-linux-amd64-$VM_WERSJA.tar.gz" 2>>"$LOG"
echo "$VM_SHA256  $POBRANE/vm.tgz" | sha256sum -c >>"$LOG" 2>&1 || blad "pobrany plik VictoriaMetrics ma złą sumę kontrolną."
tar -xzf "$POBRANE/vm.tgz" -C "$POBRANE" victoria-metrics-prod
install -m 755 "$POBRANE/victoria-metrics-prod" /usr/local/bin/victoria-metrics
rm -f "$POBRANE/vm.tgz" "$POBRANE/victoria-metrics-prod"
rmdir "$POBRANE"

krok "3/4 Ekran ze statystykami"
mkdir -p /etc/grafana/provisioning/{datasources,dashboards} /etc/grafana/wyse
cat > /etc/grafana/provisioning/datasources/wyse.yaml <<'EOF'
apiVersion: 1
datasources:
  - name: Wyse
    uid: wyse-vm
    type: prometheus
    access: proxy
    url: http://127.0.0.1:8428
    isDefault: true
    jsonData:
      timeInterval: 15s
      httpMethod: POST
EOF
cat > /etc/grafana/provisioning/dashboards/wyse.yaml <<'EOF'
apiVersion: 1
providers:
  - name: wyse
    allowUiUpdates: true
    options:
      path: /etc/grafana/wyse
EOF
cat > /etc/grafana/wyse/wyse.json <<'EOF'
{"uid": "wyse", "title": "Dell Wyse", "schemaVersion": 39, "editable": true, "refresh": "30s", "time": {"from": "now-24h", "to": "now"}, "timezone": "browser", "tags": [],"panels":[
{"id":1,"gridPos":{"x":0,"y":0,"w":24,"h":1},"type":"row","title":"Teraz","collapsed":false,"panels":[]},
{"id":2,"gridPos":{"x":0,"y":1,"w":4,"h":4},"type":"stat","title":"Temp.","description":"","datasource":{"type":"prometheus","uid":"wyse-vm"},"targets":[{"refId":"A","datasource":{"type":"prometheus","uid":"wyse-vm"},"expr":"max(max_over_time(node_hwmon_temp_celsius{chip=~\"platform_coretemp.*\"}[2m])) or max(max_over_time(node_thermal_zone_temp{type=~\"x86_pkg_temp|acpitz\"}[2m]))","instant":true,"range":false}],"fieldConfig":{"defaults":{"unit":"celsius","decimals":0,"noValue":"brak","color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":[{"color":"text","value":null},{"color":"#fbb315","value":80},{"color":"#dc3c3d","value":95}]}},"overrides":[]},"options":{"colorMode":"value","graphMode":"none","justifyMode":"center","textMode":"value","reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":false}}},
{"id":3,"gridPos":{"x":4,"y":1,"w":4,"h":4},"type":"stat","title":"Procesor","description":"","datasource":{"type":"prometheus","uid":"wyse-vm"},"targets":[{"refId":"A","datasource":{"type":"prometheus","uid":"wyse-vm"},"expr":"100 * (1 - avg(rate(node_cpu_seconds_total{mode=\"idle\"}[1m])))","instant":true,"range":false}],"fieldConfig":{"defaults":{"unit":"percent","decimals":0,"noValue":"brak","color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":[{"color":"text","value":null},{"color":"#fbb315","value":85},{"color":"#dc3c3d","value":95}]}},"overrides":[]},"options":{"colorMode":"value","graphMode":"none","justifyMode":"center","textMode":"value","reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":false}}},
{"id":4,"gridPos":{"x":8,"y":1,"w":4,"h":4},"type":"stat","title":"RAM","description":"","datasource":{"type":"prometheus","uid":"wyse-vm"},"targets":[{"refId":"A","datasource":{"type":"prometheus","uid":"wyse-vm"},"expr":"100 * (1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes)","instant":true,"range":false}],"fieldConfig":{"defaults":{"unit":"percent","decimals":0,"noValue":"brak","color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":[{"color":"text","value":null},{"color":"#fbb315","value":85},{"color":"#dc3c3d","value":95}]}},"overrides":[]},"options":{"colorMode":"value","graphMode":"none","justifyMode":"center","textMode":"value","reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":false}}},
{"id":5,"gridPos":{"x":12,"y":1,"w":4,"h":4},"type":"stat","title":"Swap","description":"","datasource":{"type":"prometheus","uid":"wyse-vm"},"targets":[{"refId":"A","datasource":{"type":"prometheus","uid":"wyse-vm"},"expr":"node_memory_SwapTotal_bytes - node_memory_SwapFree_bytes","instant":true,"range":false}],"fieldConfig":{"defaults":{"unit":"bytes","decimals":0,"noValue":"brak","color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":[{"color":"text","value":null}]}},"overrides":[]},"options":{"colorMode":"value","graphMode":"none","justifyMode":"center","textMode":"value","reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":false}}},
{"id":6,"gridPos":{"x":16,"y":1,"w":4,"h":4},"type":"stat","title":"Wolny dysk","description":"","datasource":{"type":"prometheus","uid":"wyse-vm"},"targets":[{"refId":"A","datasource":{"type":"prometheus","uid":"wyse-vm"},"expr":"node_filesystem_avail_bytes{mountpoint=\"/\",fstype!=\"rootfs\"}","instant":true,"range":false}],"fieldConfig":{"defaults":{"unit":"bytes","decimals":1,"noValue":"brak","color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":[{"color":"text","value":null}]}},"overrides":[]},"options":{"colorMode":"value","graphMode":"none","justifyMode":"center","textMode":"value","reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":false}}},
{"id":7,"gridPos":{"x":20,"y":1,"w":4,"h":4},"type":"stat","title":"Działa od","description":"","datasource":{"type":"prometheus","uid":"wyse-vm"},"targets":[{"refId":"A","datasource":{"type":"prometheus","uid":"wyse-vm"},"expr":"time() - node_boot_time_seconds","instant":true,"range":false}],"fieldConfig":{"defaults":{"unit":"dtdurations","decimals":0,"noValue":"brak","color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":[{"color":"text","value":null}]}},"overrides":[]},"options":{"colorMode":"value","graphMode":"none","justifyMode":"center","textMode":"value","reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":false}}},
{"id":8,"gridPos":{"x":0,"y":5,"w":24,"h":1},"type":"row","title":"Szczyty w wybranym okresie (zmieniasz go w prawym górnym rogu)","collapsed":false,"panels":[]},
{"id":9,"gridPos":{"x":0,"y":6,"w":4,"h":4},"type":"stat","title":"Temp.","description":"","datasource":{"type":"prometheus","uid":"wyse-vm"},"targets":[{"refId":"A","datasource":{"type":"prometheus","uid":"wyse-vm"},"expr":"max(max_over_time(node_hwmon_temp_celsius{chip=~\"platform_coretemp.*\"}[$__range])) or max(max_over_time(node_thermal_zone_temp{type=~\"x86_pkg_temp|acpitz\"}[$__range]))","instant":true,"range":false}],"fieldConfig":{"defaults":{"unit":"celsius","decimals":0,"noValue":"brak","color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":[{"color":"text","value":null},{"color":"#fbb315","value":80},{"color":"#dc3c3d","value":95}]}},"overrides":[]},"options":{"colorMode":"value","graphMode":"none","justifyMode":"center","textMode":"value","reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":false}}},
{"id":10,"gridPos":{"x":4,"y":6,"w":4,"h":4},"type":"stat","title":"Procesor","description":"","datasource":{"type":"prometheus","uid":"wyse-vm"},"targets":[{"refId":"A","datasource":{"type":"prometheus","uid":"wyse-vm"},"expr":"max((max_over_time((100 * (1 - avg(rate(node_cpu_seconds_total{mode=\"idle\"}[1m]))))[$__range:30s]), 100 * (1 - avg(rate(node_cpu_seconds_total{mode=\"idle\"}[1m])))))","instant":true,"range":false}],"fieldConfig":{"defaults":{"unit":"percent","decimals":0,"noValue":"brak","color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":[{"color":"text","value":null},{"color":"#fbb315","value":85},{"color":"#dc3c3d","value":95}]}},"overrides":[]},"options":{"colorMode":"value","graphMode":"none","justifyMode":"center","textMode":"value","reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":false}}},
{"id":11,"gridPos":{"x":8,"y":6,"w":4,"h":4},"type":"stat","title":"RAM","description":"","datasource":{"type":"prometheus","uid":"wyse-vm"},"targets":[{"refId":"A","datasource":{"type":"prometheus","uid":"wyse-vm"},"expr":"100 * (1 - min_over_time(node_memory_MemAvailable_bytes[$__range]) / node_memory_MemTotal_bytes)","instant":true,"range":false}],"fieldConfig":{"defaults":{"unit":"percent","decimals":0,"noValue":"brak","color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":[{"color":"text","value":null},{"color":"#fbb315","value":85},{"color":"#dc3c3d","value":95}]}},"overrides":[]},"options":{"colorMode":"value","graphMode":"none","justifyMode":"center","textMode":"value","reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":false}}},
{"id":12,"gridPos":{"x":12,"y":6,"w":4,"h":4},"type":"stat","title":"Swap","description":"","datasource":{"type":"prometheus","uid":"wyse-vm"},"targets":[{"refId":"A","datasource":{"type":"prometheus","uid":"wyse-vm"},"expr":"node_memory_SwapTotal_bytes - min_over_time(node_memory_SwapFree_bytes[$__range])","instant":true,"range":false}],"fieldConfig":{"defaults":{"unit":"bytes","decimals":0,"noValue":"brak","color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":[{"color":"text","value":null}]}},"overrides":[]},"options":{"colorMode":"value","graphMode":"none","justifyMode":"center","textMode":"value","reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":false}}},
{"id":13,"gridPos":{"x":16,"y":6,"w":4,"h":4},"type":"stat","title":"Pobieranie","description":"","datasource":{"type":"prometheus","uid":"wyse-vm"},"targets":[{"refId":"A","datasource":{"type":"prometheus","uid":"wyse-vm"},"expr":"max((max_over_time((8 * sum(rate(node_network_receive_bytes_total{device!~\"lo|docker.*|veth.*|br-.*|tailscale.*|tun.*|wg.*\"}[1m])))[$__range:30s]), 8 * sum(rate(node_network_receive_bytes_total{device!~\"lo|docker.*|veth.*|br-.*|tailscale.*|tun.*|wg.*\"}[1m]))))","instant":true,"range":false}],"fieldConfig":{"defaults":{"unit":"bps","decimals":1,"noValue":"brak","color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":[{"color":"text","value":null}]}},"overrides":[]},"options":{"colorMode":"value","graphMode":"none","justifyMode":"center","textMode":"value","reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":false}}},
{"id":14,"gridPos":{"x":20,"y":6,"w":4,"h":4},"type":"stat","title":"Wysyłanie","description":"","datasource":{"type":"prometheus","uid":"wyse-vm"},"targets":[{"refId":"A","datasource":{"type":"prometheus","uid":"wyse-vm"},"expr":"max((max_over_time((8 * sum(rate(node_network_transmit_bytes_total{device!~\"lo|docker.*|veth.*|br-.*|tailscale.*|tun.*|wg.*\"}[1m])))[$__range:30s]), 8 * sum(rate(node_network_transmit_bytes_total{device!~\"lo|docker.*|veth.*|br-.*|tailscale.*|tun.*|wg.*\"}[1m]))))","instant":true,"range":false}],"fieldConfig":{"defaults":{"unit":"bps","decimals":1,"noValue":"brak","color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":[{"color":"text","value":null}]}},"overrides":[]},"options":{"colorMode":"value","graphMode":"none","justifyMode":"center","textMode":"value","reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":false}}},
{"id":15,"gridPos":{"x":0,"y":10,"w":24,"h":1},"type":"row","title":"Wykresy","collapsed":false,"panels":[]},
{"id":16,"gridPos":{"x":0,"y":11,"w":12,"h":8},"type":"timeseries","title":"Procesor","datasource":{"type":"prometheus","uid":"wyse-vm"},"targets":[{"refId":"A","datasource":{"type":"prometheus","uid":"wyse-vm"},"expr":"max_over_time((100 * (1 - avg(rate(node_cpu_seconds_total{mode=\"idle\"}[1m]))))[$__rate_interval:30s])","legendFormat":"Szczyt","range":true},{"refId":"B","datasource":{"type":"prometheus","uid":"wyse-vm"},"expr":"100 * (1 - avg(rate(node_cpu_seconds_total{mode=\"idle\"}[$__rate_interval])))","legendFormat":"Średnio","range":true}],"fieldConfig":{"defaults":{"unit":"percent","min":0,"color":{"mode":"palette-classic"},"custom":{"drawStyle":"line","lineWidth":2,"fillOpacity":0,"showPoints":"never","spanNulls":120000,"axisSoftMax":100},"decimals":0},"overrides":[{"matcher":{"id":"byName","options":"Szczyt"},"properties":[{"id":"color","value":{"mode":"fixed","fixedColor":"#e76624"}}]},{"matcher":{"id":"byName","options":"Średnio"},"properties":[{"id":"color","value":{"mode":"fixed","fixedColor":"#338ced"}}]}]},"options":{"legend":{"displayMode":"table","placement":"bottom","calcs":["lastNotNull","mean","max"]},"tooltip":{"mode":"multi","sort":"none"}}},
{"id":17,"gridPos":{"x":12,"y":11,"w":12,"h":8},"type":"timeseries","title":"Temperatura procesora","datasource":{"type":"prometheus","uid":"wyse-vm"},"targets":[{"refId":"A","datasource":{"type":"prometheus","uid":"wyse-vm"},"expr":"max(max_over_time(node_hwmon_temp_celsius{chip=~\"platform_coretemp.*\"}[$__rate_interval])) or max(max_over_time(node_thermal_zone_temp{type=~\"x86_pkg_temp|acpitz\"}[$__rate_interval]))","legendFormat":"Temperatura","range":true}],"fieldConfig":{"defaults":{"unit":"celsius","min":0,"color":{"mode":"palette-classic"},"custom":{"drawStyle":"line","lineWidth":2,"fillOpacity":8,"showPoints":"never","spanNulls":120000,"axisSoftMax":90},"decimals":0},"overrides":[{"matcher":{"id":"byName","options":"Temperatura"},"properties":[{"id":"color","value":{"mode":"fixed","fixedColor":"#338ced"}}]}]},"options":{"legend":{"displayMode":"table","placement":"bottom","calcs":["lastNotNull","mean","max"]},"tooltip":{"mode":"multi","sort":"none"}}},
{"id":18,"gridPos":{"x":0,"y":19,"w":12,"h":8},"type":"timeseries","title":"Pamięć","datasource":{"type":"prometheus","uid":"wyse-vm"},"targets":[{"refId":"A","datasource":{"type":"prometheus","uid":"wyse-vm"},"expr":"node_memory_MemTotal_bytes - min_over_time(node_memory_MemAvailable_bytes[$__rate_interval])","legendFormat":"RAM","range":true},{"refId":"B","datasource":{"type":"prometheus","uid":"wyse-vm"},"expr":"node_memory_SwapTotal_bytes - min_over_time(node_memory_SwapFree_bytes[$__rate_interval])","legendFormat":"Swap","range":true}],"fieldConfig":{"defaults":{"unit":"bytes","min":0,"color":{"mode":"palette-classic"},"custom":{"drawStyle":"line","lineWidth":2,"fillOpacity":0,"showPoints":"never","spanNulls":120000,"axisSoftMax":null}},"overrides":[{"matcher":{"id":"byName","options":"RAM"},"properties":[{"id":"color","value":{"mode":"fixed","fixedColor":"#338ced"}}]},{"matcher":{"id":"byName","options":"Swap"},"properties":[{"id":"color","value":{"mode":"fixed","fixedColor":"#e76624"}}]}]},"options":{"legend":{"displayMode":"table","placement":"bottom","calcs":["lastNotNull","mean","max"]},"tooltip":{"mode":"multi","sort":"none"}}},
{"id":19,"gridPos":{"x":12,"y":19,"w":12,"h":8},"type":"timeseries","title":"Sieć","datasource":{"type":"prometheus","uid":"wyse-vm"},"targets":[{"refId":"A","datasource":{"type":"prometheus","uid":"wyse-vm"},"expr":"8 * sum(rate(node_network_receive_bytes_total{device!~\"lo|docker.*|veth.*|br-.*|tailscale.*|tun.*|wg.*\"}[$__rate_interval]))","legendFormat":"Pobieranie","range":true},{"refId":"B","datasource":{"type":"prometheus","uid":"wyse-vm"},"expr":"8 * sum(rate(node_network_transmit_bytes_total{device!~\"lo|docker.*|veth.*|br-.*|tailscale.*|tun.*|wg.*\"}[$__rate_interval]))","legendFormat":"Wysyłanie","range":true}],"fieldConfig":{"defaults":{"unit":"bps","min":0,"color":{"mode":"palette-classic"},"custom":{"drawStyle":"line","lineWidth":2,"fillOpacity":0,"showPoints":"never","spanNulls":120000,"axisSoftMax":null}},"overrides":[{"matcher":{"id":"byName","options":"Pobieranie"},"properties":[{"id":"color","value":{"mode":"fixed","fixedColor":"#338ced"}}]},{"matcher":{"id":"byName","options":"Wysyłanie"},"properties":[{"id":"color","value":{"mode":"fixed","fixedColor":"#e76624"}}]}]},"options":{"legend":{"displayMode":"table","placement":"bottom","calcs":["lastNotNull","mean","max"]},"tooltip":{"mode":"multi","sort":"none"}}},
{"id":20,"gridPos":{"x":0,"y":27,"w":12,"h":8},"type":"timeseries","title":"Dysk: odczyt i zapis","datasource":{"type":"prometheus","uid":"wyse-vm"},"targets":[{"refId":"A","datasource":{"type":"prometheus","uid":"wyse-vm"},"expr":"sum(rate(node_disk_read_bytes_total{device=~\"mmcblk[0-9]+|[sv]d[a-z]+|nvme[0-9]+n[0-9]+\"}[$__rate_interval]))","legendFormat":"Odczyt","range":true},{"refId":"B","datasource":{"type":"prometheus","uid":"wyse-vm"},"expr":"sum(rate(node_disk_written_bytes_total{device=~\"mmcblk[0-9]+|[sv]d[a-z]+|nvme[0-9]+n[0-9]+\"}[$__rate_interval]))","legendFormat":"Zapis","range":true}],"fieldConfig":{"defaults":{"unit":"Bps","min":0,"color":{"mode":"palette-classic"},"custom":{"drawStyle":"line","lineWidth":2,"fillOpacity":0,"showPoints":"never","spanNulls":120000,"axisSoftMax":null}},"overrides":[{"matcher":{"id":"byName","options":"Odczyt"},"properties":[{"id":"color","value":{"mode":"fixed","fixedColor":"#338ced"}}]},{"matcher":{"id":"byName","options":"Zapis"},"properties":[{"id":"color","value":{"mode":"fixed","fixedColor":"#e76624"}}]}]},"options":{"legend":{"displayMode":"table","placement":"bottom","calcs":["lastNotNull","mean","max"]},"tooltip":{"mode":"multi","sort":"none"}}},
{"id":21,"gridPos":{"x":12,"y":27,"w":12,"h":8},"type":"timeseries","title":"Zajęte miejsce na dysku","datasource":{"type":"prometheus","uid":"wyse-vm"},"targets":[{"refId":"A","datasource":{"type":"prometheus","uid":"wyse-vm"},"expr":"node_filesystem_size_bytes{mountpoint=\"/\",fstype!=\"rootfs\"} - node_filesystem_avail_bytes{mountpoint=\"/\",fstype!=\"rootfs\"}","legendFormat":"Zajęte","range":true}],"fieldConfig":{"defaults":{"unit":"bytes","min":0,"color":{"mode":"palette-classic"},"custom":{"drawStyle":"line","lineWidth":2,"fillOpacity":8,"showPoints":"never","spanNulls":120000,"axisSoftMax":null}},"overrides":[{"matcher":{"id":"byName","options":"Zajęte"},"properties":[{"id":"color","value":{"mode":"fixed","fixedColor":"#338ced"}}]}]},"options":{"legend":{"displayMode":"table","placement":"bottom","calcs":["lastNotNull","mean","max"]},"tooltip":{"mode":"multi","sort":"none"}}}
]}
EOF

krok "4/4 Uruchamiam"
systemctl daemon-reload
for U in prometheus-node-exporter:83886080 victoria-metrics:262144000 grafana-server:471859200; do
  N=${U%:*}
  systemctl enable "$N" >>"$LOG" 2>&1
  systemctl restart "$N" >>"$LOG" 2>&1
  [ "$(systemctl show -p MemoryMax --value "$N")" = "${U#*:}" ] || blad "limit pamięci dla $N się nie ustawił."
done
czekaj() { for _ in $(seq "$1"); do "${@:2}" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
grafana_ok() { curl -fs --noproxy '*' http://127.0.0.1:3000/api/health; }
dane_ok() { curl -fs --noproxy '*' "http://127.0.0.1:8428/api/v1/query?query=$1" | grep -q '"value"'; }
czekaj 180 grafana_ok || { journalctl -u grafana-server -n 40 --no-pager >>"$LOG"; blad "Grafana nie wstała."; }
czekaj 90 dane_ok node_memory_MemAvailable_bytes || { journalctl -u victoria-metrics -n 40 --no-pager >>"$LOG"; blad "statystyki się nie zbierają."; }

echo
dane_ok node_hwmon_temp_celsius || dane_ok node_thermal_zone_temp || echo "UWAGA: ten komputer nie podaje temperatury, reszta działa."
for N in grafana-server victoria-metrics prometheus-node-exporter; do
  echo "$N: $(($(systemctl show -p MemoryCurrent --value "$N") / 1048576)) MB pamięci"
done
echo "Zajęte na dysku: $((WOLNE - $(df -Pm / | awk 'NR==2{print $4}'))) MB"
free -m | sed -n '1,3p'
echo
echo "GOTOWE."
echo "Adres:  http://$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p'):3000"
echo "Login:  admin"
echo "Hasło:  $(sed -n 's/^GF_SECURITY_ADMIN_PASSWORD=//p' $KONF)"
