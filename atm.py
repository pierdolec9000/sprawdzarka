#!/usr/bin/env python3
# Alert: bitomat w Kielcach uzupelniony (cassetteState.PLN powyzej progu).
# Tylko biblioteki standardowe. Osobny stan: atm_state.json.
#
# Logika:
#  - pobierz getAtmsWithMoney, znajdz bitomat w Kielcach (po id, awaryjnie po miescie).
#  - stan PELNY, gdy kwota PLN > THRESHOLD (domyslnie 20000).
#  - powiadomienie TYLKO przy WEJSCIU w stan pelny (uzupelnienie); reset gdy spadnie ponizej.
#  - API offline >= OFFLINE_H godzin -> jednorazowy alert, a gdy wroci -> alert o powrocie.

import os
import json
import urllib.request
from datetime import datetime, timezone

# ---------------- KONFIG ----------------
ATMS_URL   = "https://shitcoins.club/atms/getAtmsWithMoney?country=pl"
ATM_ID     = 319557        # bitomat Kielce, Piotrkowska 10 (stabilny identyfikator)
ATM_CITY   = "Kielce"      # awaryjne dopasowanie po miescie
THRESHOLD  = 20000.0       # powyzej tej kwoty PLN = uzupelniony
OFFLINE_H  = 3             # po ilu godzinach niedostepnosci alert
NTFY_TOPIC = os.environ["NTFY_TOPIC"]
STATE_FILE = "atm_state.json"
DATA_FILE  = "atm.json"
UA         = "Mozilla/5.0 (compatible; rate-checker/1.0)"
# ----------------------------------------


def write_atm(pln, full, ok):
    try:
        with open(DATA_FILE, "w") as f:
            json.dump({"pln": pln, "full": full, "threshold": THRESHOLD,
                       "ok": ok, "updated": now_utc().isoformat()}, f)
    except Exception:
        pass


def mark_atm_offline():
    try:
        with open(DATA_FILE) as f:
            d = json.load(f)
        d["ok"] = False
        with open(DATA_FILE, "w") as f:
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
    with urllib.request.urlopen(req, timeout=30) as r:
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
        return {"last_success": None, "was_full": False, "offline_alerted": False}


def save_state(s):
    with open(STATE_FILE, "w") as f:
        json.dump(s, f, indent=2)


def find_atm(data):
    atms = data["message"][0]
    for a in atms:
        if a.get("id") == ATM_ID:
            return a
    for a in atms:
        if a.get("city", "").strip().lower() == ATM_CITY.lower():
            return a
    raise ValueError(f"Nie znaleziono bitomatu (id={ATM_ID}, miasto={ATM_CITY})")


def now_utc():
    return datetime.now(timezone.utc)


def main():
    state = load_state()
    try:
        data = http_get(ATMS_URL)
        atm = find_atm(data)
        pln = float(atm.get("cassetteState", {}).get("PLN", 0) or 0)
        full = pln > THRESHOLD

        if state.get("offline_alerted"):
            notify("API bitomatow znow dziala",
                   f"getAtmsWithMoney znow odpowiada.\nKielce: {pln:,.0f} PLN".replace(",", " "),
                   tags="white_check_mark")
        state["last_success"] = now_utc().isoformat()
        state["offline_alerted"] = False

        print(f"Kielce PLN={pln} | prog={THRESHOLD} | pelny={full}")

        if full and not state.get("was_full"):
            notify("Bitomat Kielce uzupelniony",
                   f"\U0001f4b0 {pln:,.0f} PLN w bitomacie".replace(",", " ") +
                   "\nPiotrkowska 10, Kielce",
                   tags="moneybag")
            print(">> Wyslano alert: bitomat uzupelniony.")
        state["was_full"] = full
        write_atm(pln, full, True)

    except Exception as e:
        print(f"Blad pobierania/przetwarzania: {e}")
        last = state.get("last_success")
        if last:
            hours = (now_utc() - datetime.fromisoformat(last)).total_seconds() / 3600.0
            print(f"API nieosiagalne od ~{hours:.1f} h")
            if hours >= OFFLINE_H and not state.get("offline_alerted"):
                notify("API bitomatow offline",
                       f"Brak danych z getAtmsWithMoney od ~{hours:.0f} h.\nBlad: {e}",
                       tags="warning")
                state["offline_alerted"] = True
                print(">> Wyslano alert o niedostepnosci API.")
        else:
            print("Brak zapisanego ostatniego sukcesu — pomijam alert offline (pierwsze uruchomienie).")
        mark_atm_offline()

    save_state(state)


if __name__ == "__main__":
    main()
