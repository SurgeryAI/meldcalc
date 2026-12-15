# meldcalc

A new Flutter application.

## Getting Started

This project is a starting point for a Flutter application.

A few resources to get you started if this is your first Flutter project:

- [Lab: Write your first Flutter app](https://flutter.dev/docs/get-started/codelab)
- [Cookbook: Useful Flutter samples](https://flutter.dev/docs/cookbook)

For help getting started with Flutter, view our 
[online documentation](https://flutter.dev/docs), which offers tutorials, 
samples, guidance on mobile development, and a full API reference.

## MMaT Time Machine data

The heatmap's Time Machine reads `assets/mmat_historical_data.csv`: one row per
(cohort, donor hospital) for every OPTN "Median MELD at Transplant by Donor
Hospital" report, with a `Cohort_Date` column (`YYYY-MM`, the month the scores
took effect) plus coordinates. The `Cohort_Date` column is authoritative; the
app does not recompute it from the cohort end date.

**Coverage starts in June 2022.** OPTN began calculating MMaT around each donor
hospital on 2022-06-28. The first such table (cohort 03/01/2021–02/28/2022)
took effect then, outside the usual March/September cycle, so its
`Cohort_Date` is set to `2022-06` by `EFFECTIVE_DATE_OVERRIDES` in the script
(mirrored in `MmatCohort.cohortDateForEndDate`). Earlier tables used a
different method (MMaT within 250 NM of each transplant program), which is not
comparable on a donor-hospital map, so they are intentionally excluded. The
bundled history currently has 10 cohorts: 2022-06, 2022-09, then every March
and September through 2026-09.

**Archived reports.** HRSA no longer links some older reports (the OPTN site
that hosted them now redirects). Those are fetched from Internet Archive
captures listed in `ARCHIVED_PDFS` in `scripts/build_mmat_history.py`, each
saved under a fixed cache name. Archive captures are immutable, so a cached
copy is never re-fetched.

When OPTN publishes a new cohort (each March and September), rebuild it:

```sh
python3 -m pip install pdfplumber requests beautifulsoup4
python3 scripts/build_mmat_history.py              # scrape hrsa.gov, download new PDFs, rebuild CSV
python3 scripts/build_mmat_history.py --geocode    # also geocode any new cities (Nominatim)
python3 scripts/build_mmat_history.py --offline    # rebuild from PDFs already in data/mmat_pdfs/
```

Downloaded PDFs are cached in `data/mmat_pdfs/` (git-ignored). Cached
hrsa.gov files are revalidated with a conditional GET (`If-Modified-Since`),
because HRSA re-publishes some reports at the same undated URL; when a file
changes, the previous copy is kept as `<name>_superseded-<date>.pdf` so the
older cohort is not lost. The script prints a per-cohort audit (hospital
counts, mean/median MMaT, share of hospitals whose score moved), refuses to
write if validation fails, and warns if the newest cohort does not match
`assets/mmat_data.csv`.

The heatmap's color bands and the "MMaT ≥ 31 / ≥ 34" filters are fixed
thresholds, identical in every cohort. The "median" quoted in the detail sheet
is the unweighted median of donor-hospital MMaTs in the cohort on screen
(29–31 across the bundled history), not an OPTN-published national figure.
Run `scripts/update_mmat.py` as before to update the active single-cohort
dataset (`mmat_data.csv`) used for over-the-air sync.
