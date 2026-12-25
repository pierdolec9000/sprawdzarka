#!/bin/bash
# Instaluje changedetection.io i zwykłe okno Chrome, w którym changedetection otwiera strony.
# Debian 13, bez Dockera, uruchamiać jako root. Można uruchomić ponownie: dane i ustawienia zostają.
# Nie dotyka sprawdzarki (/opt/sprawdzarka, sprawdzarka.service, sprawdzarka.timer).
set -Eeuo pipefail

WERSJA=0.71.5
BAZA=/opt/changedetection
DANE=/var/lib/changedetection
KONF=/etc/changedetection.env
LOG=/root/changedetection-instalacja.log
CHROME_DEB=${CHROME_DEB:-https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb}
STRONA_TESTOWA=${STRONA_TESTOWA:-https://example.com/}

krok() { echo; echo "== $*"; }
blad() { echo; echo "BŁĄD: $*"; echo "Szczegóły są w $LOG. Wklej mi wynik polecenia: tail -40 $LOG"; exit 1; }
trap 'blad "instalacja stanęła w linii $LINENO."' ERR

[ "$(id -u)" = 0 ] || { echo "Uruchom jako root."; exit 1; }
[ "$(dpkg --print-architecture)" = amd64 ] || { echo "Ten skrypt jest tylko dla procesorów amd64."; exit 1; }
: > "$LOG"
WOLNE=$(df -Pm /opt | awk 'NR==2{print $4}')
if [ ! -e $BAZA/venv ] && [ "$WOLNE" -lt 2500 ]; then
  echo "Za mało miejsca: wolne $WOLNE MB, potrzeba 2500 MB. Nic nie zmieniłem."; exit 1
fi

# ---------- pytanie o ntfy ----------
TEMAT=""; HASLO=""; PORT=""
if [ -f $KONF ]; then
  TEMAT=$(sed -n 's/^NTFY_TOPIC=//p' $KONF); HASLO=$(sed -n 's/^HASLO=//p' $KONF); PORT=$(sed -n 's/^PORT=//p' $KONF)
fi
if [ -z "$TEMAT" ]; then
  LOSOWY="ceny-$(od -An -N5 -tx1 /dev/urandom | tr -d ' \n')"
  while :; do
    echo
    echo "Podaj nowy temat ntfy dla cen (inny niż w sprawdzarce)."
    read -r -p "Sam Enter = $LOSOWY : " TEMAT < "${WEJSCIE:-/dev/tty}"
    TEMAT=${TEMAT:-$LOSOWY}; TEMAT=${TEMAT##*/}; TEMAT=${TEMAT// /}
    [[ $TEMAT =~ ^[A-Za-z0-9_-]{1,64}$ ]] && break
    echo "Temat może mieć tylko litery bez ogonków, cyfry, - i _."
  done
fi
[ -n "$HASLO" ] || HASLO=$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')

# ---------- stare próby ----------
systemctl disable --now przegladarka.service ceny.service >>"$LOG" 2>&1 || true
systemctl stop cd-straznik.timer cd-chrome.timer changedetection.service cd-przegladarka.service >>"$LOG" 2>&1 || true

# ---------- pakiety ----------
krok "1/5 Pakiety systemowe i Chrome (kilka minut)"
export DEBIAN_FRONTEND=noninteractive
APT="apt-get -y -q -o DPkg::Lock::Timeout=300"
$APT update >>"$LOG" 2>&1
$APT install --no-install-recommends python3-venv tigervnc-standalone-server tigervnc-tools openbox \
  fonts-liberation fonts-dejavu-core fonts-noto-color-emoji ca-certificates curl iproute2 >>"$LOG" 2>&1
mkdir -p $BAZA/tmp
export TMPDIR=$BAZA/tmp
if ! command -v google-chrome-stable >/dev/null; then
  curl -fsSL --retry 3 -o $BAZA/tmp/chrome.deb "$CHROME_DEB" 2>>"$LOG"
  $APT install --no-install-recommends $BAZA/tmp/chrome.deb >>"$LOG" 2>&1
  rm -f $BAZA/tmp/chrome.deb
fi
google-chrome-stable --version

# ---------- program ----------
krok "2/5 Changedetection $WERSJA (kilka minut)"
id cdio >/dev/null 2>&1 || useradd --system --user-group --create-home --home-dir $DANE --shell /usr/sbin/nologin cdio
install -d -o cdio -g cdio -m 700 $DANE $DANE/dane $DANE/chrome
# Podstawowa instalacja w /opt/ceny: używa jej programu i przenosi kopię danych, oryginał zostaje
if [ ! -e $BAZA/venv ] && [ -x /opt/ceny/venv/bin/pip ]; then
  chmod a+x /opt/ceny; ln -s /opt/ceny/venv $BAZA/venv
fi
if [ ! -e $DANE/dane/changedetection.json ] && [ -f /opt/ceny/dane/changedetection.json ]; then
  cp -a /opt/ceny/dane/. $DANE/dane/; chown -R cdio:cdio $DANE/dane
fi
[ -x $BAZA/venv/bin/pip ] || python3 -m venv $BAZA/venv
$BAZA/venv/bin/pip install --no-cache-dir "changedetection.io==$WERSJA" >>"$LOG" 2>&1

# Własny sposób pobierania stron: karta w zwykłym, działającym Chrome.
# Wbudowane sposoby changedetection podmieniają przeglądarce User-Agent i inne dane albo otwierają
# pusty profil bez ciasteczek. Ten nic nie podmienia.
mkdir -p $BAZA/wtyczka
cat > $BAZA/wtyczka/pyproject.toml <<'EOF'
[build-system]
requires = ["setuptools>=77"]
build-backend = "setuptools.build_meta"

[project]
name = "cdio-zwykly-chrome"
version = "1.0"
dependencies = ["websockets"]

[project.entry-points.changedetectionio]
cdio_zwykly_chrome = "cdio_zwykly_chrome"

[tool.setuptools]
py-modules = ["cdio_zwykly_chrome"]
EOF
cat > $BAZA/wtyczka/cdio_zwykly_chrome.py <<'EOF'
"""Pobiera strony w karcie zwykłego, działającego Chrome, w jego profilu i bez zmieniania czegokolwiek."""
import asyncio
import base64
import json
import os
import time
import urllib.request
from urllib.parse import quote, urlsplit

from changedetectionio.plugin_api import Fetcher, hookimpl

CHROME = os.getenv('CHROME_ADRES', 'http://127.0.0.1:9222')
MAKS_LADOWANIE = 45     # sekundy na wczytanie strony
MAKS_CALOSC = 150       # sekundy na wszystko
MAKS_WYSOKOSC = 8000    # piksele zrzutu ekranu

STAN_JS = """(() => { const n = performance.getEntriesByType('navigation')[0] || {};
 return {gotowa: document.readyState === 'complete', kod: n.responseStatus || 0, url: location.href,
         typ: document.contentType, tytul: document.title,
         w: document.documentElement.scrollWidth, h: document.documentElement.scrollHeight}; })()"""


def _http(sciezka, metoda='GET'):
    bez_proxy = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with bez_proxy.open(urllib.request.Request(CHROME + sciezka, method=metoda), timeout=15) as r:
        return r.read()


class Karta:
    """Jedna karta w Chrome. Zawsze się zamyka, także po błędzie."""

    def __init__(self, url):
        self.url, self.id, self.ws, self.nr = url, None, None, 0

    async def __aenter__(self):
        from websockets.asyncio.client import connect
        k = json.loads(await asyncio.to_thread(_http, '/json/new?' + quote(self.url, safe=''), 'PUT'))
        self.id = k['id']
        try:
            self.ws = await connect(k['webSocketDebuggerUrl'], max_size=None, proxy=None, ping_interval=None)
        except BaseException:
            await self.__aexit__()
            raise
        return self

    async def __aexit__(self, *_):
        try:
            if self.ws:
                await asyncio.wait_for(self.ws.close(), 5)
        except Exception:
            pass
        try:
            await asyncio.to_thread(_http, '/json/close/' + self.id)
        except Exception:
            pass

    async def polecenie(self, metoda, limit=30, **parametry):
        self.nr += 1
        nr = self.nr
        await self.ws.send(json.dumps({'id': nr, 'method': metoda, 'params': parametry}))

        async def odpowiedz():
            while True:
                m = json.loads(await self.ws.recv())
                if m.get('id') == nr:
                    return m
        m = await asyncio.wait_for(odpowiedz(), limit)
        if 'error' in m:
            raise RuntimeError(f"{metoda}: {m['error'].get('message')}")
        return m['result']

    async def js(self, kod, limit=30):
        r = await self.polecenie('Runtime.evaluate', limit, expression=kod, returnByValue=True, awaitPromise=True)
        if r.get('exceptionDetails'):
            w = r['exceptionDetails']
            raise RuntimeError((w.get('exception') or {}).get('description') or w.get('text'))
        return r['result'].get('value')

    async def stan(self):
        try:
            return await self.js(STAN_JS, 10)
        except (RuntimeError, asyncio.TimeoutError):  # strona właśnie się przeładowuje albo jest zajęta
            return None

    async def czekaj(self, ile_na_koniec):
        """Czeka na wczytanie strony, potem jeszcze chwilę na to, co strona dorysowuje sama."""
        koniec = time.monotonic() + MAKS_LADOWANIE
        s = None
        while time.monotonic() < koniec:
            await asyncio.sleep(1)
            s = await self.stan()
            if s and s['gotowa'] and s['url'] != 'about:blank':
                break
        await asyncio.sleep(ile_na_koniec)
        s = await self.stan() or s
        # Strony typu "sprawdzamy przeglądarkę" same przechodzą dalej, trzeba im tylko dać czas
        koniec = time.monotonic() + 20
        while s and s['kod'] in (403, 429, 503) and time.monotonic() < koniec:
            await asyncio.sleep(2)
            nowy = await self.stan()
            if nowy and nowy['kod'] != s['kod']:
                await asyncio.sleep(ile_na_koniec)
                s = await self.stan() or nowy
                break
        return s


class fetcher(Fetcher):
    fetcher_description = 'Zwykły Chrome (własny profil, nic nie udaje)'
    supports_screenshots = True
    supports_xpath_element_data = True

    def __init__(self, proxy_override=None, custom_browser_connection_url=None, **kwargs):
        super().__init__(**kwargs)

    async def run(self, url=None, watch_uuid=None, **kwargs):
        from changedetectionio.content_fetchers.exceptions import BrowserConnectError, BrowserFetchTimedOut
        if urlsplit(url).scheme not in ('http', 'https'):
            raise Exception('Zwykły Chrome otwiera tylko adresy http i https')
        if (kwargs.get('request_method') or 'GET').upper() != 'GET':
            raise Exception('Zwykły Chrome obsługuje tylko metodę GET')
        try:
            await asyncio.to_thread(_http, '/json/version')
        except Exception as e:
            raise BrowserConnectError(msg=f'Chrome nie odpowiada ({e})') from e
        try:
            await asyncio.wait_for(self._pobierz(url, **kwargs), MAKS_CALOSC)
        except asyncio.TimeoutError as e:
            raise BrowserFetchTimedOut(msg=f'Chrome nie wczytał strony w {MAKS_CALOSC} s') from e

    async def _pobierz(self, url, fetch_favicon=False, current_include_filters=None,
                       empty_pages_are_a_change=False, ignore_status_codes=False, **_):
        from changedetectionio.content_fetchers import (FAVICON_FETCHER_JS, INSTOCK_DATA_JS, XPATH_ELEMENT_JS,
                                                        visualselector_xpath_selectors)
        from changedetectionio.content_fetchers.exceptions import EmptyReply, Non200ErrorCodeReceived, PageUnloadable

        async with Karta(url) as k:
            s = await k.czekaj(5 + int(self.render_extract_delay or 0))
            if not s:
                raise PageUnloadable(url=url, message='Strona nie odpowiada')
            if s['url'].startswith('chrome-error:'):
                powod = await k.js("(document.querySelector('.error-code') || document.body).innerText.slice(0, 200)")
                raise PageUnloadable(url=url, message=f'Chrome nie otworzył strony: {powod}')

            self.status_code = s['kod'] or 200
            self.headers = {'content-type': s['typ']}
            self.final_url = s['url']
            if self.webdriver_js_execute_code:
                await k.js(self.webdriver_js_execute_code)
            html = await k.js("(document.doctype ? '<!DOCTYPE html>' : '') + document.documentElement.outerHTML")
            zrzut = await self._zrzut(k, s)

            if self.status_code != 200 and not ignore_status_codes:
                raise Non200ErrorCodeReceived(url=url, status_code=self.status_code, screenshot=zrzut, page_html=html)
            if not empty_pages_are_a_change and not (html or '').strip():
                raise EmptyReply(url=url, status_code=self.status_code)

            self.content, self.raw_content, self.screenshot = html, html.encode('utf-8', 'replace'), zrzut
            await k.js(f"var include_filters={json.dumps(current_include_filters or '')}; 1")
            opcje = json.dumps({'visualselector_xpath_selectors': visualselector_xpath_selectors,
                                'max_height': MAKS_WYSOKOSC})
            self.xpath_data = await k.js(f'({XPATH_ELEMENT_JS.strip().rstrip(";")})({opcje})', 40)
            self.instock_data = await k.js(f'({INSTOCK_DATA_JS.strip().rstrip(";")})()')
            if fetch_favicon:
                try:
                    self.favicon_blob = await k.js(f'({FAVICON_FETCHER_JS.strip().rstrip(";")})()', 10)
                except Exception:
                    pass

    async def _zrzut(self, k, s):
        fmt = (self.screenshot_format or 'jpeg').lower()
        p = {'format': fmt, 'captureBeyondViewport': True,
             'clip': {'x': 0, 'y': 0, 'width': max(s['w'], 1), 'height': max(min(s['h'], MAKS_WYSOKOSC), 1), 'scale': 1}}
        if fmt == 'jpeg':
            p['quality'] = 60
        return base64.b64decode((await k.polecenie('Page.captureScreenshot', 60, **p))['data'])

    async def quit(self, watch=None):
        pass

    def get_error(self):
        return self.error

    def get_last_status_code(self):
        return self.status_code

    def screenshot_step(self, step_n):
        return None

    def is_ready(self):
        return True


@hookimpl
def register_content_fetcher():
    return ('html_zwykly_chrome', fetcher)


@hookimpl
def fetcher_status_icon(fetcher_name):
    if fetcher_name == 'html_zwykly_chrome':
        return {'filename': 'google-chrome-icon.png', 'alt': 'Zwykły Chrome', 'title': 'Zwykły Chrome'}
EOF
$BAZA/venv/bin/pip install --no-cache-dir --force-reinstall --no-deps $BAZA/wtyczka >>"$LOG" 2>&1

# ---------- ustawienia ----------
krok "3/5 Ustawienia"
IP=$(ip -4 route get 192.0.2.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -1)
IP=${IP:-$(hostname -I | awk '{print $1}')}
if [ -z "$PORT" ]; then
  for PORT in 5000 5055 5056; do ss -ltnH "sport = :$PORT" | grep -q . || break; done
fi
( umask 077; printf 'NTFY_TOPIC=%s\nHASLO=%s\nPORT=%s\n' "$TEMAT" "$HASLO" "$PORT" > $KONF )
printf '%s\n' "$HASLO" | vncpasswd -f > $DANE/vnc.pass
chown cdio:cdio $DANE/vnc.pass; chmod 600 $DANE/vnc.pass

cat > $BAZA/ustaw.py <<'EOF'
"""Pierwsze ustawienia changedetection. Przy ponownej instalacji niczego nie nadpisuje."""
import base64, hashlib, os, secrets, sys
from changedetectionio import __version__, store

katalog = sys.argv[1]
znacznik = os.path.join(katalog, '.ustawione')
if os.path.exists(znacznik):
    sys.exit(0)
s = store.ChangeDetectionStore(datastore_path=katalog, include_default_watches=False, version_tag=__version__)
sol = secrets.token_bytes(32)
skrot = hashlib.pbkdf2_hmac('sha256', os.environ['HASLO'].encode(), sol, 100000)
# Dwie przykładowe strony, które changedetection dodaje sam
for uid, w in list(s.data['watching'].items()):
    if w.get('url') in ('https://news.ycombinator.com/', 'https://changedetection.io/CHANGELOG.txt'):
        s.delete(uid)
s.data['settings']['application'].update({
    'password': base64.b64encode(sol + skrot).decode(),
    'fetch_backend': 'html_zwykly_chrome',
    'base_url': os.environ['ADRES'],
    'scheduler_timezone_default': 'Europe/Warsaw',
    'filter_failure_notification_threshold_attempts': 2,
    'notification_urls': [os.environ.get('NTFY_URL') or f"ntfys://{os.environ['NTFY_TOPIC']}?priority=high"],
    'notification_format': 'text',
    'notification_title': 'Zmiana: {{watch_title}}',
    'notification_body': "{% if restock.price %}Cena: {{restock.previous_price or '?'}} -> {{restock.price}} "
                         "{{restock.currency or ''}}{% if restock.in_stock == False %} (niedostępny){% endif %}"
                         "{% else %}{{diff}}{% endif %}\n{{watch_url}}",
})
s.data['settings']['requests'].update({
    'workers': 1, 'jitter_seconds': 600,
    'time_between_check': {'weeks': None, 'days': None, 'hours': 4, 'minutes': None, 'seconds': None},
})
s.commit()
open(znacznik, 'w').close()
os._exit(0)
EOF
( cd $DANE && runuser -u cdio -- env HOME=$DANE HASLO="$HASLO" NTFY_TOPIC="$TEMAT" NTFY_URL="${NTFY_URL:-}" \
    ADRES="http://$IP:$PORT" $BAZA/venv/bin/python $BAZA/ustaw.py $DANE/dane ) >>"$LOG" 2>&1

# ---------- przeglądarka ----------
cat > $BAZA/przegladarka.sh <<'EOF'
#!/bin/bash
# Ekran w pamięci, menedżer okien i zwykłe okno Chrome. Port 9222 i ekran są dostępne tylko z tego komputera.
D=/var/lib/changedetection
rm -f /var/lib/changedetection/chrome/Singleton*
Xtigervnc :7 -geometry 1920x1080 -depth 24 -rfbport 5907 -localhost=1 -AlwaysShared=1 \
  -SecurityTypes VncAuth -PasswordFile $D/vnc.pass -desktop Chrome &
for _ in $(seq 50); do [ -S /tmp/.X11-unix/X7 ] && break; sleep 0.2; done
export DISPLAY=:7
openbox &
exec google-chrome-stable --user-data-dir=$D/chrome --remote-debugging-port=9222 \
  --no-first-run --no-default-browser-check --password-store=basic --start-maximized \
  --disk-cache-size=150000000 about:blank
EOF
chmod 755 $BAZA/przegladarka.sh
JEZYK=$(locale -a 2>/dev/null | grep -im1 '^pl_PL\.utf-\?8$' || echo C.UTF-8)
cat > /etc/systemd/system/cd-przegladarka.service <<EOF
[Unit]
Description=Zwykłe okno Chrome dla changedetection
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
User=cdio
Environment=HOME=$DANE LANG=$JEZYK LANGUAGE=pl_PL:pl
ExecStart=$BAZA/przegladarka.sh
Restart=always
RestartSec=5
KillMode=mixed
TimeoutStopSec=20

[Install]
WantedBy=multi-user.target
EOF
# Twarde limity, żeby ciężka strona nie zawiesiła całego komputera. Chrome nie używa karty graficznej.
mkdir -p /etc/systemd/system/cd-przegladarka.service.d /etc/systemd/system/changedetection.service.d
rm -f /etc/systemd/system/cd-przegladarka.service.d/gpu.conf
cat > /etc/systemd/system/cd-przegladarka.service.d/limity.conf <<'EOF'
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
cat > /etc/systemd/system/changedetection.service.d/limity.conf <<'EOF'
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

cat > /etc/systemd/system/changedetection.service <<EOF
[Unit]
Description=changedetection.io
After=network-online.target cd-przegladarka.service
Wants=network-online.target cd-przegladarka.service
StartLimitIntervalSec=0

[Service]
User=cdio
WorkingDirectory=$DANE
Environment=HOME=$DANE LOGGER_LEVEL=WARNING DISABLE_VERSION_CHECK=true
Environment=ALLOW_IANA_RESTRICTED_ADDRESSES=${TEST_LOKALNY:-false}
ExecStart=$BAZA/venv/bin/changedetection.io -d $DANE/dane -h 0.0.0.0 -p $PORT
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF

# ---------- strażnik ----------
cat > $BAZA/straznik.py <<'EOF'
"""Co 30 minut sprawdza, czy wszystko działa. Pisze na ntfy, gdy coś stanie, i raz dziennie, że żyje."""
import json, os, subprocess, sys, time, urllib.request

PORT, TEMAT = os.environ['PORT'], os.environ['NTFY_TOPIC']
NTFY = os.environ.get('NTFY_SERWER', 'https://ntfy.sh')
DANE = '/var/lib/changedetection/dane/changedetection.json'
STAN = '/var/lib/cd-straznik/stan.json'
GODZINA_RAPORTU = 9
teraz = time.time()


def pobierz(url, **naglowki):
    with urllib.request.urlopen(urllib.request.Request(url, headers=naglowki), timeout=30) as r:
        return json.load(r)


def wyslij(tytul, tresc, priorytet=4):
    dane = json.dumps({'topic': TEMAT, 'title': tytul, 'message': tresc, 'priority': priorytet}).encode()
    try:
        urllib.request.urlopen(urllib.request.Request(NTFY, data=dane, method='POST'), timeout=30).close()
        return True
    except Exception as e:
        print('ntfy nie przyjęło wiadomości:', e, file=sys.stderr)
        return False


def program(sciezka='watch'):
    with open(DANE) as f:
        klucz = json.load(f)['settings']['application']['api_access_token']
    return pobierz(f'http://127.0.0.1:{PORT}/api/v1/{sciezka}', **{'x-api-key': klucz})


def z_naprawa(usluga, test, czekaj):
    """Zwraca wynik testu. Gdy test nie przejdzie, restartuje usługę i próbuje jeszcze raz."""
    try:
        return test(), None
    except Exception:
        subprocess.run(['systemctl', 'restart', usluga], check=False)
        time.sleep(czekaj)
        try:
            return test(), None
        except Exception as e:
            return None, str(e)


def opis_bledu(b):
    if any(k in b for k in ('403', '429', '503')) or 'captcha' in b.lower():
        return 'sklep nas blokuje: ' + b[:150]
    return b[:200]


if sys.argv[1:] == ['test']:
    sys.exit(0 if wyslij('Changedetection działa', 'Tu będą przychodzić zmiany cen.', 3) else 1)

try:
    with open(STAN) as f:
        stan = json.load(f)
except (OSError, ValueError):
    stan = {}
zgloszone, widziane = stan.get('zgloszone', {}), stan.get('widziane', {})
problemy = {}   # klucz -> (tytuł, treść)

_, b = z_naprawa('cd-przegladarka', lambda: pobierz('http://127.0.0.1:9222/json/version'), 30)
if b:
    problemy['chrome'] = ('Chrome nie działa', 'Restart nie pomógł, ceny nie są sprawdzane. ' + b)
strony, b = z_naprawa('changedetection', program, 60)
if b:
    problemy['program'] = ('Changedetection nie działa', 'Restart nie pomógł, ceny nie są sprawdzane. ' + b)

strony = {u: s for u, s in (strony or {}).items() if not s.get('paused')}
swieze = 0
for uid, s in strony.items():
    nazwa = s.get('title') or s.get('page_title') or s['url']
    ostatnio = s.get('last_checked') or 0
    odkad = max(ostatnio, widziane.setdefault(uid, teraz))
    swieze += ostatnio > teraz - 86400
    if teraz - odkad > 13 * 3600:
        try:
            w = program('watch/' + uid)
            t = {} if w.get('time_between_check_use_default', True) else (w.get('time_between_check') or {})
            co_ile = sum((t.get(k) or 0) * m for k, m in
                         (('weeks', 604800), ('days', 86400), ('hours', 3600), ('minutes', 60), ('seconds', 1)))
        except Exception:
            co_ile = 0
        if teraz - odkad > max(13 * 3600, 2 * co_ile + 3600):
            problemy['stoi:' + uid] = ('Cena nie jest sprawdzana',
                                       f'{nazwa}\nBez sprawdzenia od {int((teraz - odkad) / 3600)} godzin.\n{s["url"]}')
    elif s.get('last_error'):
        problemy['blad:' + uid] = ('Nie mogę sprawdzić ceny', f'{nazwa}\n{opis_bledu(str(s["last_error"]))}\n{s["url"]}')
    elif ostatnio and s.get('processor') == 'restock_diff' and (s.get('processor_state_restock_diff') or {}).get('price') is None:
        problemy['brak:' + uid] = ('Nie widzę ceny na stronie',
                                   f'{nazwa}\nMoże być captcha albo strona bez ceny. Zobacz okno Chrome.\n{s["url"]}')

# Ten sam problem zgłasza najwyżej raz na 3 dni
for klucz, (tytul, tresc) in problemy.items():
    if teraz - zgloszone.get(klucz, 0) > 3 * 86400 and wyslij(tytul, tresc):
        zgloszone[klucz] = teraz
for klucz in ('chrome', 'program'):
    if klucz in zgloszone and klucz not in problemy and wyslij('Znowu działa', 'Sprawdzanie cen wróciło.', 3):
        del zgloszone[klucz]

dzis = time.strftime('%Y-%m-%d')
if stan.get('raport') != dzis and time.localtime().tm_hour >= GODZINA_RAPORTU and not problemy.keys() & {'chrome', 'program'}:
    tresc = f'Sprawdzone w ostatniej dobie: {swieze} z {len(strony)}.'
    if problemy:
        tresc += f' Z problemem: {len(problemy)}.'
    if wyslij('Sprawdzanie cen żyje', tresc, 2):
        stan['raport'] = dzis

stan.update(zgloszone={k: t for k, t in zgloszone.items() if teraz - t < 30 * 86400},
            widziane={u: t for u, t in widziane.items() if u in strony or b})
with open(STAN + '.nowy', 'w') as f:
    json.dump(stan, f)
os.replace(STAN + '.nowy', STAN)
EOF
cat > /etc/systemd/system/cd-straznik.service <<EOF
[Unit]
Description=Pilnuje, czy ceny są sprawdzane
After=network-online.target

[Service]
Type=oneshot
EnvironmentFile=$KONF
Environment=NTFY_SERWER=${NTFY_SERWER:-https://ntfy.sh}
StateDirectory=cd-straznik
ExecStart=/usr/bin/python3 $BAZA/straznik.py
EOF
cat > /etc/systemd/system/cd-straznik.timer <<'EOF'
[Unit]
Description=Pilnuje, czy ceny są sprawdzane (co 30 minut)

[Timer]
OnBootSec=10min
OnCalendar=*:07,37

[Install]
WantedBy=timers.target
EOF
# Raz w tygodniu aktualizacja Chrome i restart okna, żeby przeglądarka nie była przeterminowana
cat > /etc/systemd/system/cd-chrome.service <<'EOF'
[Unit]
Description=Cotygodniowa aktualizacja Chrome
After=network-online.target

[Service]
Type=oneshot
Environment=DEBIAN_FRONTEND=noninteractive
ExecStart=-/usr/bin/apt-get -q -o DPkg::Lock::Timeout=600 update
ExecStart=-/usr/bin/apt-get -y -q -o DPkg::Lock::Timeout=600 install --only-upgrade google-chrome-stable
ExecStart=/usr/bin/systemctl restart cd-przegladarka.service
EOF
cat > /etc/systemd/system/cd-chrome.timer <<'EOF'
[Unit]
Description=Cotygodniowa aktualizacja Chrome

[Timer]
OnCalendar=Mon 04:20
Persistent=true

[Install]
WantedBy=timers.target
EOF

# ---------- start i sprawdzenie ----------
krok "4/5 Uruchamiam"
systemctl daemon-reload
# Czy ten system naprawdę pilnuje limitu: proces próbuje wziąć 300 MB przy limicie 100 MB i musi zginąć
if systemd-run --quiet --wait --collect -p MemoryMax=100M -p MemorySwapMax=0 \
     python3 -c "x = bytearray(300 * 1024 * 1024); x[::4096] = b'1' * len(x[::4096])" >/dev/null 2>&1; then
  blad "system nie pilnuje limitu pamięci."
fi
systemctl enable --now cd-przegladarka.service changedetection.service >>"$LOG" 2>&1

cat > $BAZA/sprawdz.py <<'EOF'
"""Otwiera stronę tą samą drogą co changedetection i pyta przeglądarkę, za co się podaje."""
import asyncio, sys
from cdio_zwykly_chrome import Karta

async def main():
    async with Karta(sys.argv[1]) as k:
        s = await k.czekaj(1)
        assert s and s['kod'] == 200, f'strona testowa: {s}'
        await k.polecenie('Page.captureScreenshot', 30)
        d = await k.js("""(() => { let g = 'brak'; try { const c = document.createElement('canvas').getContext('webgl');
            g = c.getParameter(c.getExtension('WEBGL_debug_renderer_info').UNMASKED_RENDERER_WEBGL); } catch (e) {}
            return {webdriver: navigator.webdriver, ua: navigator.userAgent, jezyk: navigator.languages.join(', '), gpu: g}; })()""")
    print('Przedstawia się jako automat (navigator.webdriver):', 'TAK' if d['webdriver'] else 'NIE')
    print('Przeglądarka:', d['ua'])
    print('Języki:', d['jezyk'], '| Grafika:', d['gpu'])
    sys.exit(1 if d['webdriver'] or 'Headless' in d['ua'] else 0)

asyncio.run(asyncio.wait_for(main(), 100))
EOF
chrome_ok() {
  for _ in $(seq 60); do curl -fs --noproxy '*' -o /dev/null http://127.0.0.1:9222/json/version && break; sleep 1; done
  ( cd $DANE && runuser -u cdio -- env HOME=$DANE $BAZA/venv/bin/python $BAZA/sprawdz.py "$STRONA_TESTOWA" ) 2>>"$LOG"
}
chrome_ok || blad "Chrome nie przeszedł testu."
for i in $(seq 90); do
  curl -fsL --noproxy '*' -o /dev/null "http://127.0.0.1:$PORT/login" 2>>"$LOG" && break
  [ "$i" = 90 ] && blad "changedetection nie wystartował (journalctl -u changedetection -n 40)."
  sleep 2
done

krok "5/5 Powiadomienie próbne"
systemctl enable --now cd-straznik.timer cd-chrome.timer >>"$LOG" 2>&1
NTFY_TOPIC=$TEMAT PORT=$PORT NTFY_SERWER=${NTFY_SERWER:-https://ntfy.sh} python3 $BAZA/straznik.py test \
  && echo "Wysłane." || echo "UWAGA: ntfy nie przyjęło wiadomości próbnej."
rm -rf /opt/changedetection/tmp

KTO=${SUDO_USER:-$(logname 2>/dev/null || echo root)}
KTO=${KTO:-root}
cat <<EOF

GOTOWE

Temat w aplikacji ntfy:  $TEMAT
Strona programu:         http://$IP:$PORT
Hasło:                   $HASLO

Podgląd okna Chrome (wpisz w Terminalu na Macu, hasło to samo):
ssh -fN -L 5907:localhost:5907 $KTO@$IP && open vnc://localhost:5907
EOF
