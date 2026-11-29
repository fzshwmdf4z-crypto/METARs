#!/bin/bash
UA="METARs-iOS-check"
echo "=== DOF"
curl -s -A "$UA" -o dof.zip -w "%{http_code} %{size_download}\n" https://aeronav.faa.gov/Obst_Data/DOF_261122.zip
unzip -l dof.zip | head -20
unzip -o -q dof.zip -d dof
F=$(find dof -iname "*.dat" | head -1); echo "FILE $F"; ls -la dof | head
head -6 "$F" | cat -A | cut -c1-160
grep -m3 " NY " "$F" | cat -A | cut -c1-160
wc -l "$F"
for st in NY VT NH ME MA CT RI NJ PA; do echo "$st $(grep -c "^[0-9][0-9]-[0-9]* *[OU] *US *$st " "$F")"; done
echo "=== SRTM candidates"
for u in \
 "https://opentopography.s3.sdsc.edu/raster/SRTM_GL1/SRTM_GL1_srtm/N42W074.tif" \
 "https://opentopography.s3.sdsc.edu/raster/SRTM_GL1/SRTM_GL1_srtm/N42W074.hgt" \
 "https://elevation-tiles-prod.s3.amazonaws.com/skadi/N42/N42W074.hgt.gz" \
 "https://e4ftl01.cr.usgs.gov/MEASURES/SRTMGL1.003/2000.02.11/N42W074.SRTMGL1.hgt.zip" ; do
  echo "--- $u"; curl -s -A "$UA" -r 0-200 -o /dev/null -w "%{http_code} %{content_type} %{size_download}\n" "$u"
done
curl -s "https://opentopography.s3.sdsc.edu/raster/SRTM_GL1/?prefix=SRTM_GL1_srtm/N42&max-keys=5" | head -c 800; echo
