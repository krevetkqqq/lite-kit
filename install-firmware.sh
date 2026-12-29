#!/usr/bin/env bash
# install-firmware.sh — скачать прошивку из архива/зеркала в firmware/<platform>/ как <версия>.zip
#
#   ./install-firmware.sh                     # интерактивное меню (платформа -> версия)
#   ./install-firmware.sh --list              # только показать платформы и версии
#   ./install-firmware.sh -p yandexmicro -v 0.369.1.46.4778262442.20261013.297
#
# Источник по умолчанию — архив yse-firmware (GitHub Releases: index.json + сборки)
# + доп. каталог iot-quasar-dataset + firmware/catalog.json (проверенные сборки и зеркала).
# Старое HTML-зеркало: MIRROR_URL=http://host:port ./install-firmware.sh ...
set -euo pipefail
BASE="$(cd "$(dirname "$0")" && pwd)"
MIRROR="${MIRROR_URL:-}"
CATALOG_URL="${CATALOG_URL:-https://github.com/Marker284/yse-firmware/releases/download/pool-2026/index.json}"
CATALOG_EXTRA_URL="${CATALOG_EXTRA_URL:-https://huggingface.co/datasets/vypivshiy/iot-quasar-dataset/resolve/main/catalog.json}"
CATALOG_BASE="${CATALOG_URL%/*}"
CATALOG_EXTRA_BASE="${CATALOG_EXTRA_URL%/*}"
OVERRIDES="$BASE/firmware/catalog.json"
FW_DIR="$BASE/firmware"
PY="${PYTHON:-python3}"
PLATFORM=""
VERSION=""
LIST_ONLY=0
usage() { sed -n '2,10p' "$0"; exit "${1:-0}"; }
while [ $# -gt 0 ]; do
    case "$1" in
        -p|--platform) PLATFORM="$2"; shift 2 ;;
        -v|--version)  VERSION="$2";  shift 2 ;;
        -l|--list)     LIST_ONLY=1;   shift ;;
        -h|--help)     usage 0 ;;
        *) echo "[!] неизвестный аргумент: $1"; usage 1 ;;
    esac
done
need() { command -v "$1" >/dev/null 2>&1 || { echo "[!] нужен $1"; exit 1; }; }
need curl
need "$PY"
fetch() { curl -fsSL --retry 3 --connect-timeout 10 "$1"; }
ok_archive() {
    # прошивка Яндекса — cpio/SWUpdate (070701/070702), zip (PK) или xz (Мини 1)
    local hx
    hx="$(head -c 6 "$1" 2>/dev/null | od -An -tx1 | tr -d ' \n')"
    [ "${hx:0:4}" = "504b" ] || [ "$hx" = "303730373031" ] || [ "$hx" = "303730373032" ] || [ "$hx" = "fd377a585a00" ]
}
# ссылки из листинга каталога старого зеркала
dirs() { grep -oE 'href="[^"]+/"' | sed 's/href="//; s/\/"$//' | sort; }
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# --- каталог прошивок: yse-firmware index.json + HF dataset + firmware/catalog.json ---
catalog() {
    "$PY" - "$TMP/catalog.json" "$TMP/catalog_extra.json" "$OVERRIDES" \
        "$CATALOG_BASE" "$CATALOG_EXTRA_BASE" "$@" <<'PY'
import json, sys

cat_path, extra_path, ov_path = sys.argv[1], sys.argv[2], sys.argv[3]
base, extra_base = sys.argv[4], sys.argv[5]
cmd = sys.argv[6] if len(sys.argv) > 6 else ""


def vkey(v):
    try:
        return [int(x) for x in v.split(".")]
    except Exception:
        return [0]


def dedupe(xs):
    out = []
    for x in xs:
        if x and x not in out:
            out.append(x)
    return out


def read_json(path):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return None


def load_items(raw, src_base):
    """Нормализует оба формата: yse-firmware (dict по платформам) и HF dataset (list)."""
    out = []
    if isinstance(raw, dict):
        for key, x in raw.items():
            if not isinstance(x, dict):
                continue
            p, v = x.get("platform") or key, x.get("version")
            if not p or not v:
                continue
            urls = []
            if x.get("mirrored"):
                urls.append(src_base + "/" + str(p) + "__" + str(v) + ".zip")
            for u in (x.get("official") or []):
                urls.append(u)
            for k in ("url", "official_s3_url", "official_cdn_url"):
                urls.append(x.get(k))
            payload = x.get("check_updates_payload") or {}
            for k in ("downloadUrl", "fallbackUrl"):
                urls.append(payload.get(k) or x.get(k))
            urls = dedupe(urls)
            if not urls:
                continue
            out.append({
                "platform": str(p), "version": str(v),
                "filename": x.get("filename") or (str(v) + ".zip"),
                "size": x.get("size"), "crc32": x.get("crc32"),
                "sha256": x.get("sha256"),
                "verified": bool(x.get("verified")),
                "urls": urls,
            })
    elif isinstance(raw, list):
        for x in raw:
            if not isinstance(x, dict):
                continue
            p, v = x.get("platform"), x.get("version")
            if not p or not v:
                continue
            urls = []
            if x.get("relative_path"):
                urls.append(src_base + "/" + str(x["relative_path"]).lstrip("/"))
            for k in ("official_s3_url", "official_cdn_url"):
                urls.append(x.get(k))
            payload = x.get("check_updates_payload") or {}
            for k in ("downloadUrl", "fallbackUrl"):
                urls.append(payload.get(k))
            urls = dedupe(urls)
            if not urls:
                continue
            out.append({
                "platform": str(p), "version": str(v),
                "filename": x.get("filename") or (str(v) + ".zip"),
                "size": x.get("size"), "crc32": x.get("crc32"),
                "sha256": x.get("sha256"),
                "verified": bool(x.get("verified")),
                "urls": urls,
            })
    return out


def merge(by, items):
    for it in items:
        p, v = it["platform"], it["version"]
        cur = by.setdefault(p, {}).get(v)
        if cur:
            cur = dict(cur)
            cur["urls"] = dedupe(list(cur.get("urls") or []) + list(it.get("urls") or []))
            cur["verified"] = bool(cur.get("verified") or it.get("verified"))
            for k in ("size", "crc32", "sha256"):
                if cur.get(k) in (None, "", 0):
                    cur[k] = it.get(k)
            by[p][v] = cur
        else:
            by[p][v] = dict(it)


def load():
    by = {}
    raw = read_json(cat_path)
    if raw:
        merge(by, load_items(raw, base))
    raw = read_json(extra_path)
    if raw:
        merge(by, load_items(raw, extra_base))
    ov = read_json(ov_path)
    if isinstance(ov, dict):
        items = []
        for p, vers in ov.items():
            if not isinstance(vers, dict):
                continue
            for v, x in vers.items():
                items.append({
                    "platform": str(p), "version": str(v),
                    "filename": x.get("filename") or (str(v) + ".zip"),
                    "size": x.get("size"), "crc32": x.get("crc32"),
                    "sha256": x.get("sha256"),
                    "verified": bool(x.get("verified")),
                    "urls": dedupe(list(x.get("urls") or [])),
                })
        merge(by, items)
    return by


by = load()
if cmd == "platforms":
    print("\n".join(sorted(by)))
elif cmd == "versions":
    for v in sorted(by.get(sys.argv[7], {}), key=vkey, reverse=True):
        e = by[sys.argv[7]][v]
        print("%s\t%d" % (v, 1 if e.get("verified") else 0))
elif cmd == "entry":
    e = by.get(sys.argv[7], {}).get(sys.argv[8])
    if not e:
        sys.exit(1)
    print(json.dumps(e))
PY
}

if [ -n "$MIRROR" ]; then
    PLATS=()
    while IFS= read -r line; do PLATS+=("$line"); done < <(fetch "$MIRROR/" | dirs)
    SRC_LABEL="Зеркало: $MIRROR"
else
    if ! fetch "$CATALOG_URL" > "$TMP/catalog.json" 2>/dev/null; then
        echo "[!] не скачал каталог: $CATALOG_URL — беру локальный firmware/catalog.json"
        echo '[]' > "$TMP/catalog.json"
    fi
    if [ -n "$CATALOG_EXTRA_URL" ] && fetch "$CATALOG_EXTRA_URL" > "$TMP/catalog_extra.json" 2>/dev/null; then
        :
    else
        echo '[]' > "$TMP/catalog_extra.json"
    fi
    PLATS=()
    while IFS= read -r line; do if [ -n "$line" ]; then PLATS+=("$line"); fi; done < <(catalog platforms)
    SRC_LABEL="Каталог: $CATALOG_URL"
fi

if [ "$LIST_ONLY" = 1 ]; then
    echo "$SRC_LABEL"
    echo "Платформы:"
    if [ "${#PLATS[@]}" -gt 0 ]; then
        for p in "${PLATS[@]}"; do echo "  - $p"; done
    fi
    exit 0
fi

# -p 3 — тоже можно: номер из меню
if [[ "$PLATFORM" =~ ^[0-9]+$ ]]; then
    [ "${#PLATS[@]}" -gt 0 ] || { echo "[!] не получил список платформ"; exit 1; }
    PLATFORM="${PLATS[$((PLATFORM-1))]:-}"
    [ -n "$PLATFORM" ] || { echo "[!] нет платформы с таким номером"; exit 1; }
fi
if [ -z "$PLATFORM" ]; then
    [ "${#PLATS[@]}" -gt 0 ] || { echo "[!] не получил список платформ"; exit 1; }
    echo "$SRC_LABEL"
    echo "Выбери платформу:"
    i=0
    for p in "${PLATS[@]}"; do i=$((i+1)); printf "  %2d) %s\n" "$i" "$p"; done
    printf "Номер (Enter = yandexmicro): "
    read -r n || true
    [ -z "${n:-}" ] && n=0
    if [ "$n" = 0 ]; then
        PLATFORM="yandexmicro"
    else
        PLATFORM="${PLATS[$((n-1))]:-}"
    fi
    [ -n "$PLATFORM" ] || { echo "[!] нет такой платформы"; exit 1; }
fi
echo "[*] платформа: $PLATFORM"
FW_DIR="$BASE/firmware/$PLATFORM"
VERS=()
VERIF=()
if [ -n "$MIRROR" ]; then
    VERSIONS_URL="$MIRROR/$PLATFORM/"
    while IFS= read -r line; do if [ -n "$line" ]; then VERS+=("$line"); VERIF+=("0"); fi; done < <(
        fetch "$VERSIONS_URL" | dirs |
        "$PY" -c 'import sys
def key(v):
    try: return [int(x) for x in v.split(".")]
    except Exception: return [0]
rows=[r.strip() for r in sys.stdin if r.strip()]
print("\n".join(sorted(rows, key=key, reverse=True)))')
    [ "${#VERS[@]}" -gt 0 ] || { echo "[!] нет версий в $VERSIONS_URL"; exit 1; }
else
    while IFS=$'\t' read -r v f; do
        if [ -n "$v" ]; then VERS+=("$v"); VERIF+=("${f:-0}"); fi
    done < <(catalog versions "$PLATFORM")
    [ "${#VERS[@]}" -gt 0 ] || { echo "[!] нет версий для $PLATFORM в каталоге"; exit 1; }
fi
# -v 5 — номер версии из списка
if [[ "$VERSION" =~ ^[0-9]+$ ]]; then
    VERSION="${VERS[$((VERSION-1))]:-}"
    [ -n "$VERSION" ] || { echo "[!] нет версии с таким номером"; exit 1; }
fi
if [ -z "$VERSION" ]; then
    echo "Выбери версию (сверху новые):"
    case "$PLATFORM" in
        yandexmicro) KNOWN="0.369.1.46.4778262442.20261013.297" ;;
        yandexmini)  KNOWN="1.305.4.16.3237824040.20250721" ;;
        yandexmini_2) KNOWN="0.369.1.46.4778262943.20261013.299" ;;
        *)           KNOWN="" ;;
    esac
    for idx in "${!VERS[@]}"; do
        v="${VERS[$idx]}"
        if [ "${VERIF[$idx]:-0}" = "1" ] || { [ -n "$KNOWN" ] && [ "$v" = "$KNOWN" ]; }; then
            printf "  %2d) %s   <-- проверено (ADB работает)\n" "$((idx+1))" "$v"
        else
            printf "  %2d) %s\n" "$((idx+1))" "$v"
        fi
    done
    printf "Номер (Enter = самая новая): "
    read -r n || true
    [ -z "${n:-}" ] && n=1
    VERSION="${VERS[$((n-1))]:-}"
fi
[ -n "$VERSION" ] || { echo "[!] версия не выбрана"; exit 1; }

# --- список ссылок на прошивку ---
if [ -n "$MIRROR" ]; then
    URL="$MIRROR/$PLATFORM/$VERSION"
    echo "[*] версия:    $VERSION"
    if ! fetch "$URL/metadata.json" > "$TMP/metadata.json" 2>/dev/null; then
        echo "[!] metadata.json не найден, продолжу без него"
        : > "$TMP/metadata.json"
    fi
    "$PY" - "$TMP/metadata.json" "$URL/update.zip" "$VERSION" > "$TMP/entry.json" <<'PY'
import json, sys
meta_path, mirror_zip, version = sys.argv[1], sys.argv[2], sys.argv[3]
meta = {}
try:
    meta = json.load(open(meta_path, encoding="utf-8"))
except Exception:
    pass
if meta.get("version") and meta["version"] != version:
    sys.stderr.write("[!] внимание: в metadata.json версия %s, а папка %s\n" % (meta["version"], version))
urls = [mirror_zip]
for k in ("downloadUrl", "fallbackUrl"):
    if meta.get(k):
        urls.append(meta[k])
print(json.dumps({"version": version, "size": meta.get("size"), "crc32": meta.get("crc32"),
                  "sha256": None, "urls": urls}))
PY
    NOTE="скачано install-firmware.sh с $MIRROR"
else
    if ! catalog entry "$PLATFORM" "$VERSION" > "$TMP/entry.json"; then
        echo "[!] нет версии $VERSION для $PLATFORM в каталоге"
        exit 1
    fi
    echo "[*] версия:    $VERSION"
    NOTE="скачано install-firmware.sh из каталога $CATALOG_URL"
fi

URLS=()
while IFS= read -r line; do if [ -n "$line" ]; then URLS+=("$line"); fi; done < <(
    "$PY" -c 'import json,sys
for u in json.load(open(sys.argv[1], encoding="utf-8")).get("urls") or []:
    print(u)' "$TMP/entry.json")
[ "${#URLS[@]}" -gt 0 ] || { echo "[!] нет ссылок на прошивку"; exit 1; }

# --- скачивание: пробуем источники по очереди ---
SIZE=0
ZIPOK=0
for u in "${URLS[@]}"; do
    echo "[*] качаю:     $u"
    rm -f "$TMP/update.zip"
    if curl -fsSL --retry 2 --connect-timeout 15 -o "$TMP/update.zip" "$u"; then
        SIZE=$(wc -c < "$TMP/update.zip" 2>/dev/null | tr -d ' ')
        if [ "${SIZE:-0}" -gt 1000000 ] && ok_archive "$TMP/update.zip"; then
            ZIPOK=1
            break
        fi
        echo "[!] источник отдал ${SIZE:-0} б (не архив) — пробую следующий"
    else
        echo "[!] источник недоступен — пробую следующий"
    fi
done
[ "$ZIPOK" = 1 ] || { echo "[!] не удалось получить прошивку (размер ${SIZE:-0} б)"; exit 1; }

# контрольные суммы
read -r CRC SHA < <("$PY" - "$TMP/update.zip" <<'PY'
import sys, zlib, hashlib
p = sys.argv[1]
crc, sha = 0, hashlib.sha256()
with open(p, "rb") as f:
    for chunk in iter(lambda: f.read(1 << 20), b""):
        crc = zlib.crc32(chunk, crc)
        sha.update(chunk)
print(crc & 0xFFFFFFFF, sha.hexdigest())
PY
)
echo "[*] размер:    $SIZE б, crc32 $CRC"
read -r EXP_CRC EXP_SHA < <("$PY" - "$TMP/entry.json" <<'PY'
import json, sys
e = json.load(open(sys.argv[1], encoding="utf-8"))
def s(v):
    return "" if v is None else str(v).strip()
print(s(e.get("crc32")) or "-", s(e.get("sha256")) or "-")
PY
)
if [ "$EXP_CRC" != "-" ] && [ "$EXP_CRC" != "0" ] && [ "$EXP_CRC" != "$CRC" ]; then
    echo "[!] crc32 не совпал (ожидался $EXP_CRC) — файл битый"; exit 1
fi
if [ "$EXP_SHA" != "-" ] && [ "$EXP_SHA" != "$SHA" ]; then
    echo "[!] sha256 не совпал (ожидался $EXP_SHA) — файл битый"; exit 1
fi

mkdir -p "$FW_DIR"
DEST="$FW_DIR/$VERSION.zip"
mv "$TMP/update.zip" "$DEST"
cat > "$FW_DIR/manifest.json" <<JSON
{
  "platform": "$PLATFORM",
  "version": "$VERSION",
  "filename": "$VERSION.zip",
  "size": $SIZE,
  "crc32": $CRC,
  "sha256": "$SHA",
  "note": "$NOTE"
}
JSON
# чистим старые zip, чтобы сервер не взял не тот файл
find "$FW_DIR" -maxdepth 1 -name '*.zip' ! -name "$VERSION.zip" -print -delete | sed 's/^/[*] удалён старый: /' || true
echo
echo "[OK] прошивка: $DEST"
echo "     manifest: $FW_DIR/manifest.json"
echo "Дальше: touch run/downgrade && ./stop.sh; sudo ./start.sh  (или .\\stop.ps1 + .\\start.ps1 на Windows)"
