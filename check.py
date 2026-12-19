#!/usr/bin/env python3
# Alert USDT/PLN + wykrywanie niedostepnosci API. Tylko biblioteki standardowe.
#
# Logika:
#  - co uruchomienie: pobierz kurs sprzedazy USDT/PLN (rateBid z shitcoins.club)
#    oraz kurs USD/PLN (NBP, srednia).
#  - DOBRA STREFA, gdy:  sell >= USD/PLN * 0.97   (sell nie nizej niz 3% od dolara)
#  - powiadomienie o kursie wysylane TYLKO przy WEJSCIU w dobra strefe (nie co godzine).
#  - jesli API nie odpowiada >= OFFLINE_H godzin -> jednorazowy alert "API offline",
#    a gdy wroci -> alert "API znow dziala".
#  - stan trzymany w state.json (commitowany przez workflow miedzy uruchomieniami).

import os
import json
import urllib.request
from datetime import datetime, timezone

# ---------------- KONFIG ----------------
RATES_URL  = "https://shitcoins.club/getRates"
NBP_URL    = "https://api.nbp.pl/api/exchangerates/rates/A/USD/?format=json"
PCT        = 0.97          # sell >= USD * PCT  (0.97 = prog -3%)
OFFLINE_H  = 3             # po ilu godzinach niedostepnosci wyslac alert
NTFY_TOPIC = os.environ["NTFY_TOPIC"]
STATE_FILE = "state.json"
RATE_FILE  = "rate.json"
UA         = "Mozilla/5.0 (compatible; rate-checker/1.0)"
# ----------------------------------------


def write_rate(sell, usd, diff, good, ok):
    try:
        with open(RATE_FILE, "w") as f:
            json.dump({"sell": sell, "usd": usd, "diff": diff, "good": good,
                       "ok": ok, "updated": now_utc().isoformat()}, f)
    except Exception:
        pass


def mark_rate_offline():
    try:
        with open(RATE_FILE) as f:
            d = json.load(f)
        d["ok"] = False
        with open(RATE_FILE, "w") as f:
            json.dump(d, f)
    except Exception:
        pass


def http_get(url):
    headers = {
        "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
                      "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
        "Accept": "application/json, text/plain, */*",
        "Accept-Language": "pl-PL,pl;q=0.9,en-US;q=0.8,en;q=0.7",
        "Referer": "https://shitcoins.club/",
        "sec-ch-ua": '"Chromium";v="131", "Not(A:Brand";v="24", "Google Chrome";v="131"',
        "sec-ch-ua-mobile": "?0",
        "sec-ch-ua-platform": '"macOS"',
        "Sec-Fetch-Dest": "empty",
        "Sec-Fetch-Mode": "cors",
        "Sec-Fetch-Site": "same-origin",
    }
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=25) as r:
        return json.load(r)


def notify(title, message, tags="moneybag"):
    req = urllib.request.Request(
        f"https://ntfy.sh/{NTFY_TOPIC}",
        data=message.encode("utf-8"),
        headers={"Title": title, "Priority": "high", "Tags": tags},
    )
    urllib.request.urlopen(req, timeout=20)


def load_state():
    try:
        with open(STATE_FILE) as f:
            return json.load(f)
    except Exception:
        return {"last_success": None, "in_good_zone": False, "offline_alerted": False, "last_good_alert": None}


def save_state(s):
    with open(STATE_FILE, "w") as f:
        json.dump(s, f, indent=2)


def get_usdt_sell_pln(rates):
    for item in rates:
        if item.get("fromCurrency", {}).get("name") == "USDT" and item.get("toCurrency") == "PLN":
            return float(item["rateBid"])
    raise ValueError("Nie znaleziono wpisu USDT/PLN w danych API")


def now_utc():
    return datetime.now(timezone.utc)


def main():
    state = load_state()
    try:
        rates = http_get(RATES_URL)
        nbp = http_get(NBP_URL)
        sell = get_usdt_sell_pln(rates)
        usd = float(nbp["rates"][0]["mid"])
        threshold = usd * PCT
        diff_pct = (sell / usd - 1.0) * 100.0
        good = sell >= threshold

        # API dziala — jesli wczesniej zglosilismy offline, powiadom o powrocie
        if state.get("offline_alerted"):
            notify("API znow dziala",
                   f"shitcoins.club znow odpowiada.\nSell USDT/PLN = {sell}",
                   tags="white_check_mark")
        state["last_success"] = now_utc().isoformat()
        state["offline_alerted"] = False

        print(f"USDT sell={sell} PLN | USD/PLN={usd} | prog={threshold:.4f} | "
              f"roznica={diff_pct:+.2f}% | dobra_strefa={good}")

        # alert o kursie: tylko przy wejsciu w dobra strefe I max raz na 24h
        last_alert = state.get("last_good_alert")
        cooldown_ok = (last_alert is None or
                       (now_utc() - datetime.fromisoformat(last_alert)).total_seconds() >= 24 * 3600)
        if good and not state.get("in_good_zone"):
            if cooldown_ok:
                notify("Shitcoins - dobry kurs USDT",
                       f"✅ {sell:.3f} (NBP USD {usd:.3f})\n"
                       f"{diff_pct:+.2f}% względem kursu NBP",
                       tags="white_check_mark")
                state["last_good_alert"] = now_utc().isoformat()
                print(">> Wyslano alert o kursie (wejscie w dobra strefe).")
            else:
                print(">> Wejscie w strefe, ale alert pominiety (limit 24h).")
        state["in_good_zone"] = good
        write_rate(sell, usd, diff_pct, good, True)

    except Exception as e:
        print(f"Blad pobierania/przetwarzania: {e}")
        last = state.get("last_success")
        if last:
            hours = (now_utc() - datetime.fromisoformat(last)).total_seconds() / 3600.0
            print(f"API nieosiagalne od ~{hours:.1f} h")
            if hours >= OFFLINE_H and not state.get("offline_alerted"):
                notify("API offline",
                       f"Brak danych z shitcoins.club od ~{hours:.0f} h.\nBlad: {e}",
                       tags="warning")
                state["offline_alerted"] = True
                print(">> Wyslano alert o niedostepnosci API.")
        else:
            print("Brak zapisanego ostatniego sukcesu — pomijam alert offline (pierwsze uruchomienie).")
        # NIE aktualizujemy last_success przy bledzie
        mark_rate_offline()

    save_state(state)


if __name__ == "__main__":
    main()
