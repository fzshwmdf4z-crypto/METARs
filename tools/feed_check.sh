#!/bin/bash
# One-off check of external feeds used by the app.
UA="METARs-iOS-check"
for u in \
 "https://aviationweather.gov/api/data/windtemp?region=us&level=low&fcst=06" \
 "https://aviationweather.gov/api/data/windtemp?region=all&level=low&fcst=06" \
 "https://aviationweather.gov/api/data/windtemp?region=bos&level=low&fcst=06" \
 "https://aviationweather.gov/api/data/windtemp?level=low&fcst=06" ; do
  echo "=== $u"
  curl -s -A "$UA" -D - -o body.txt "$u" | grep -iE "^HTTP|content-type"
  head -c 1200 body.txt; echo
done
echo "=== adsb.fi"
curl -s -A "$UA" -D - -o fi.json "https://opendata.adsb.fi/api/v2/lat/42.47/lon/-71.29/dist/40" | grep -iE "^HTTP|content-type|ratelimit"
head -c 900 fi.json; echo
