#!/usr/bin/env bash
# Refresh native/www/ from the master web build in the repo root.
# Mirrors the asset set of the KOMAZAWA repo root (current master), EXCEPT:
#   - sw.js is intentionally NOT copied (service workers are not used
#     inside Capacitor).
#   - manifest.webmanifest is intentionally NOT copied (PWA manifest is
#     ignored by the native shells).
#   - courses-rich-1.js .. courses-rich-6.js and plan-meta.js ARE copied
#     (added 2026-12-09, master27/master28 package): the course detail
#     data (grading / plan / textbook / notes for all 8,540 courses) and
#     the plan-normalisation meta. index.html loads them lazily when a
#     course detail opens — without them details stay empty.
#   - deferred-regplan.js / deferred-i18n.js ARE copied (added 2026-12-10,
#     master34/Sophia #375 port): the registration-plan module (~2.91MB)
#     and i18n dictionaries (~1.45MB) were split out of index.html and are
#     loaded on demand by the bridges — without them the plan view and
#     language switching break (the i18n file also carries the 18-byte
#     SUBS repair; see DEPLOY-LOG §41).
#   - courses-light.js IS copied: Komazawa's 8,540 syllabus entries live
#     in this separate file (unlike Aoyama, where they are inline) and
#     index.html loads it — without it the timetable is empty.
#   - splash art is NOT copied from ../ : the web splash is an inline
#     base64 image in index.html. The native launch image lives in
#     assets/splash.jpg (the approved Komazawa campus line-art on purple
#     #462B73) and is regenerated into the platform projects by
#     @capacitor/assets.
set -euo pipefail

APP_DIR="$(cd "$(dirname "$0")/.." && pwd)"   # KOMAZAWA repo root
WWW_DIR="$(cd "$(dirname "$0")" && pwd)/www"

mkdir -p "$WWW_DIR/icons"

cp "$APP_DIR/index.html"       "$WWW_DIR/index.html"
cp "$APP_DIR/courses-light.js" "$WWW_DIR/courses-light.js"
for n in 1 2 3 4 5 6; do
  cp "$APP_DIR/courses-rich-$n.js" "$WWW_DIR/courses-rich-$n.js"
done
cp "$APP_DIR/plan-meta.js" "$WWW_DIR/plan-meta.js"
cp "$APP_DIR/deferred-regplan.js" "$WWW_DIR/deferred-regplan.js"
cp "$APP_DIR/deferred-i18n.js" "$WWW_DIR/deferred-i18n.js"
cp "$APP_DIR/terms.html"       "$WWW_DIR/terms.html"
cp "$APP_DIR/privacy.html"     "$WWW_DIR/privacy.html"

for f in icon-192.png icon-512.png icon-180.png; do
  if [ -f "$APP_DIR/icons/$f" ]; then
    cp "$APP_DIR/icons/$f" "$WWW_DIR/icons/$f"
  else
    echo "WARN: icons/$f not found in repo root — native app will lack it"
  fi
done

# --- Aoyama-lesson assertions (2026-12-07) ---------------------------------
# Aoyama shipped an app whose timetable showed 0 courses per slot because
# its data file never made it into www/. Fail LOUDLY here if the Komazawa
# data file is missing, empty, or not the expected __LIGHT payload, and if
# any copied asset is empty. Do not soften these into warnings.
fail=0
for f in index.html courses-light.js courses-rich-1.js courses-rich-2.js courses-rich-3.js courses-rich-4.js courses-rich-5.js courses-rich-6.js plan-meta.js deferred-regplan.js deferred-i18n.js terms.html privacy.html; do
  if [ ! -s "$WWW_DIR/$f" ]; then echo "ERROR: www/$f missing or empty" >&2; fail=1; fi
done
if ! head -c 100 "$WWW_DIR/courses-light.js" | grep -q "window.__LIGHT"; then
  echo "ERROR: www/courses-light.js does not start with window.__LIGHT — wrong file?" >&2; fail=1
fi
records=$(grep -o '"code":' "$WWW_DIR/courses-light.js" | wc -l)
if [ "$records" -lt 1000 ]; then
  echo "ERROR: www/courses-light.js has only $records course records (expected ~8540)" >&2; fail=1
fi
for n in 1 2 3 4 5 6; do
  if ! head -c 100 "$WWW_DIR/courses-rich-$n.js" | grep -q "window.__RC$n"; then
    echo "ERROR: www/courses-rich-$n.js does not start with window.__RC$n — wrong file?" >&2; fail=1
  fi
  rrecords=$(grep -o '"code":' "$WWW_DIR/courses-rich-$n.js" | wc -l)
  if [ "$rrecords" -lt 1000 ]; then
    echo "ERROR: www/courses-rich-$n.js has only $rrecords course records (expected ~1423)" >&2; fail=1
  fi
done
if ! head -c 100 "$WWW_DIR/plan-meta.js" | grep -q "window.__PLANMETA"; then
  echo "ERROR: www/plan-meta.js does not start with window.__PLANMETA — wrong file?" >&2; fail=1
fi
if ! grep -q "履修登録プラン1" "$WWW_DIR/deferred-regplan.js"; then
  echo "ERROR: www/deferred-regplan.js does not contain 履修登録プラン1 — wrong file?" >&2; fail=1
fi
if ! grep -q "komazawa-mikata-lang-v2" "$WWW_DIR/deferred-i18n.js"; then
  echo "ERROR: www/deferred-i18n.js does not contain komazawa-mikata-lang-v2 — wrong file?" >&2; fail=1
fi
[ "$fail" -ne 0 ] && exit 1
echo "data check OK: courses-light.js carries $records course records"

echo "www/ refreshed:"
ls -la "$WWW_DIR" "$WWW_DIR/icons"
md5sum "$WWW_DIR/index.html"
