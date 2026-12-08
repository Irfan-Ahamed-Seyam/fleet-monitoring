#!/usr/bin/env bash
# Memory alerts + Telegram notifications for the Fleet. Run as root on the monitoring server:
#   TELEGRAM_TOKEN='<bot token>' TELEGRAM_CHAT_ID='<chat id>' bash setup-alerts.sh
#   (without the two variables, only steps 1-2 run; Telegram can be added later)
#
# 1. Low-memory trigger: sets {$MEMORY.AVAILABLE.MIN}=2G on the hosts in MEM_HOSTS, so the
#    Linux template's "Lack of available memory" trigger (Average) fires below 2 GB available
#    (every big load spike on Malmo/Stockholmes started with available RAM dropping under ~2 GB).
# 2. Template "Fleet memory": tracks shared memory (vm.memory.size[shared]) every minute on all
#    Fleet hosts, to see whether Shmem grows during the day (Malmo OOM case 2026-12-08).
# 3. Telegram: enables the built-in "Telegram" media type with the bot token, adds the chat id
#    to the Admin user, and creates action "Fleet alerts to Telegram" (severity >= Average,
#    with recovery messages).
# The token is passed in at run time and stored only in Zabbix (never in this repo).
# Idempotent. Undo: delete action "Fleet alerts to Telegram", disable media type "Telegram",
# remove the Admin user's Telegram media, delete template "Fleet memory", delete the
# {$MEMORY.AVAILABLE.MIN} host macros.
set -euo pipefail
BASE=${BASE:-/opt/fleet-monitoring}
[[ $EUID -eq 0 || -n "${TEST_MODE:-}" ]] || { echo "Run as root."; exit 1; }

BASE=$BASE ZBX_URL="${ZBX_URL:-http://127.0.0.1:18080/api_jsonrpc.php}" \
MEM_HOSTS="${MEM_HOSTS:-malmo stockholmes}" MEM_MIN="${MEM_MIN:-2G}" \
TELEGRAM_TOKEN="${TELEGRAM_TOKEN:-}" TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID:-}" python3 - <<'PY'
import json, os, urllib.request
E = os.environ
env = dict(l.strip().split("=", 1) for l in open(f"{E['BASE']}/.env") if "=" in l)
tok = None
def z(m, p):
    h = {"Content-Type": "application/json-rpc"}
    if tok: h["Authorization"] = "Bearer " + tok
    d = json.load(urllib.request.urlopen(urllib.request.Request(E["ZBX_URL"], json.dumps({"jsonrpc": "2.0", "method": m, "params": p, "id": 1}).encode(), h), timeout=30))
    if "error" in d: raise SystemExit(f"{m}: {d['error']}")
    return d["result"]
tok = z("user.login", {"username": "Admin", "password": env["ZBX_ADMIN_PASSWORD"]})

def set_macro(hostid, macro, value):
    m = z("usermacro.get", {"hostids": hostid, "filter": {"macro": macro}, "output": ["hostmacroid", "value"]})
    if m:
        if m[0]["value"] != value: z("usermacro.update", {"hostmacroid": m[0]["hostmacroid"], "value": value})
    else:
        z("usermacro.create", {"hostid": hostid, "macro": macro, "value": value})

# --- 1. low-memory threshold on the busy hosts
for name in E["MEM_HOSTS"].split():
    hs = z("host.get", {"search": {"host": name}, "output": ["hostid", "host"]})
    if len(hs) != 1: raise SystemExit(f"Host '{name}': expected 1 match, got {[h['host'] for h in hs]}")
    set_macro(hs[0]["hostid"], "{$MEMORY.AVAILABLE.MIN}", E["MEM_MIN"])
    print(f"==> {hs[0]['host']}: 'Lack of available memory' fires below {E['MEM_MIN']}")

# --- 2. shared-memory tracking template
TPL = "Fleet memory"
tg = z("templategroup.get", {"filter": {"name": ["Templates/Applications"]}, "output": ["groupid"]})[0]["groupid"]
t = z("template.get", {"filter": {"host": [TPL]}, "output": ["templateid"]})
tid = t[0]["templateid"] if t else z("template.create", {"host": TPL, "groups": [{"groupid": tg}],
        "description": "Extra memory items (shared memory) for OOM investigations."})["templateids"][0]
if not z("item.get", {"templateids": tid, "filter": {"key_": "vm.memory.size[shared]"}, "output": ["itemid"]}):
    z("item.create", {"hostid": tid, "name": "Memory: shared (Shmem)", "key_": "vm.memory.size[shared]",
                      "type": 7, "value_type": 3, "units": "B", "delay": "1m", "history": "31d",
                      "tags": [{"tag": "component", "value": "memory"}]})
gid = z("hostgroup.get", {"filter": {"name": ["Fleet"]}, "output": ["groupid"]})[0]["groupid"]
hosts = z("host.get", {"groupids": gid, "output": ["hostid"]})
z("host.massadd", {"hosts": [{"hostid": h["hostid"]} for h in hosts], "templates": [{"templateid": tid}]})
print(f"==> Template '{TPL}' (shared memory, 1 min) linked to {len(hosts)} Fleet hosts")

# --- 3. Telegram
if not (E["TELEGRAM_TOKEN"] and E["TELEGRAM_CHAT_ID"]):
    print("==> Telegram skipped (TELEGRAM_TOKEN / TELEGRAM_CHAT_ID not given)")
    raise SystemExit(0)
mt = z("mediatype.get", {"filter": {"name": ["Telegram"]}, "output": ["mediatypeid"], "selectParameters": "extend"})
if not mt: raise SystemExit("Media type 'Telegram' not found (it ships with Zabbix 7.0; import it first)")
mtid = mt[0]["mediatypeid"]
params = [{"name": p["name"], "value": E["TELEGRAM_TOKEN"] if p["name"] == "Token" else p["value"]} for p in mt[0]["parameters"]]
z("mediatype.update", {"mediatypeid": mtid, "status": 0, "parameters": params})
u = z("user.get", {"filter": {"username": ["Admin"]}, "output": ["userid"], "selectMedias": "extend"})[0]
keep = [{k: m[k] for k in ("mediatypeid", "sendto", "active", "severity", "period")} for m in u["medias"] if m["mediatypeid"] != mtid]
keep.append({"mediatypeid": mtid, "sendto": E["TELEGRAM_CHAT_ID"], "active": 0,
             "severity": 8 | 16 | 32, "period": "1-7,00:00-24:00"})  # Average, High, Disaster
z("user.update", {"userid": u["userid"], "medias": keep})
NAME = "Fleet alerts to Telegram"
if not z("action.get", {"filter": {"name": [NAME]}, "output": ["actionid"]}):
    z("action.create", {"name": NAME, "eventsource": 0, "status": 0, "esc_period": "1h",
        "filter": {"evaltype": 0, "conditions": [{"conditiontype": 4, "operator": 5, "value": "3"}]},
        "operations": [{"operationtype": 0, "esc_step_from": 1, "esc_step_to": 1,
                        "opmessage": {"default_msg": 1, "mediatypeid": mtid},
                        "opmessage_usr": [{"userid": u["userid"]}]}],
        "recovery_operations": [{"operationtype": 11, "opmessage": {"default_msg": 1}}]})
print(f"==> Telegram on: problems of severity Average or higher (and their recovery) go to chat {E['TELEGRAM_CHAT_ID']}")
PY
echo "==> Done. Test: Alerts > Media types > Telegram > Test (send to the chat id)."
