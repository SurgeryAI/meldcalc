#!/usr/bin/env python3
"""
scripts/build_mmat_history.py

Builds assets/mmat_historical_data.csv for the MMaT "Time Machine": every
published OPTN "Median MELD at Transplant by Donor Hospital" cohort, one row
per (cohort, donor hospital), joined to the coordinates in
assets/mmat_coordinates.json.

Pipeline
  1. Scrape   the HRSA Liver & Intestine resource page plus the OPTN news
              items that announce each semi-annual MMaT update, collecting
              every linked MMaT PDF. (The resource page itself names the
              reports but does not hyperlink them, so the news items are
              where the PDFs actually live.)
  2. Download each PDF into a local cache (data/mmat_pdfs/, git-ignored).
              Cached hrsa.gov files are revalidated with a conditional GET
              (If-Modified-Since), because HRSA re-publishes some reports at
              the same undated URL; a changed file replaces the cache and the
              superseded copy is kept beside it, so no cohort is lost.
              Internet Archive captures are immutable and never re-fetched.
              If the network is unavailable the script continues with
              whatever is cached.
  3. Parse    Table 1 of each PDF with pdfplumber, word-by-word with x/y
              positions, so city / code / name boundaries come from the PDF
              layout rather than from whitespace in a text dump.
  4. Validate row counts, score bounds, duplicate codes, one cohort per PDF.
  5. Write    a single CSV with a Cohort_Date column (YYYY-MM, the month the
              scores took effect = the month after the 365-day cohort ends,
              except where EFFECTIVE_DATE_OVERRIDES says otherwise).
  6. Check    that the newest cohort matches assets/mmat_data.csv (the active
              single-cohort dataset) and warn if it does not.

Usage
  python3 scripts/build_mmat_history.py                 # scrape + download + build
  python3 scripts/build_mmat_history.py --offline       # build from cached PDFs only
  python3 scripts/build_mmat_history.py --geocode       # also geocode new cities (Nominatim)

Only cohorts calculated around the donor hospital are geographically
meaningful for the heatmap. OPTN began calculating MMaT that way on
2022-06-28, so the first cohort is 2022-06 (see EFFECTIVE_DATE_OVERRIDES).
Earlier tables were calculated within 250 NM of each transplant program, a
different quantity; their PDFs have no donor-hospital table and are skipped
if found. Reports HRSA no longer links are fetched from Internet Archive
captures listed in ARCHIVED_PDFS.
"""

from __future__ import annotations

import argparse
import csv
import datetime as dt
import email.utils
import json
import os
import re
import statistics
import sys
import time
from collections import Counter, defaultdict
from urllib.parse import urljoin, urlparse

import pdfplumber

try:
    import requests
    from bs4 import BeautifulSoup
except ImportError:  # pragma: no cover
    requests = None
    BeautifulSoup = None

SOURCE_URL = "https://www.hrsa.gov/optn/professionals/resources/liver-intestine"
NEWS_INDEX_URL = "https://www.hrsa.gov/optn/news-events/news"

# Announcement pages for each semi-annual update. Crawled in addition to
# anything discovered from SOURCE_URL / NEWS_INDEX_URL, because HRSA does not
# link the reports from the resource page.
SEED_PAGES = [
    "https://www.hrsa.gov/optn/news-events/news/updated-median-meld",
    "https://www.hrsa.gov/optn/news-events/news/updated-median-meld-transplant-scores-effect-sept-25-median-peld-transplant-score-unchanged",
    "https://www.hrsa.gov/optn/news-events/news/updated-median-meld-transplant-scores-effect-national-median-peld-transplant-decreases-31",
    "https://www.hrsa.gov/es/node/38165",
]

# Direct PDF URLs known at time of writing; always tried in addition to
# anything the crawl finds.
SEED_PDFS = [
    "https://www.hrsa.gov/sites/default/files/hrsa/optn/median-meld-at-transplant-and-median-peld-at-transplant_09222022.pdf",
    "https://www.hrsa.gov/sites/default/files/hrsa/optn/median-meld-at-transplant-and-median-peld-at-transplant_03242025.pdf",
    "https://www.hrsa.gov/sites/default/files/hrsa/optn/median-meld-at-transplant-and-median-peld-at-transplant.pdf",
    "https://www.hrsa.gov/sites/default/files/hrsa/optn/median-meld-peld-at-tranplant-march2026.pdf",
    "https://www.hrsa.gov/sites/default/files/hrsa/optn/median-meld-peld-at-tranplant-sept2026.pdf",
]

# Older donor-hospital tables that HRSA no longer links (the OPTN site that
# hosted them now redirects). Fetched from Internet Archive captures, saved
# under the given cache names. Each was verified to contain Table 1 "Median
# MELD at Transplant by Donor Hospital" for the cohort noted.
ARCHIVED_PDFS = {
    # cohort 03/01/2021-02/28/2022 (first donor-hospital table; in effect 2022-06-28)
    "median-meld-at-transplant-and-median-peld-at-transplant_2022-06_wayback-byyfyyih.pdf":
        "https://web.archive.org/web/20231117203540id_/https://optn.transplant.hrsa.gov/media/byyfyyih/median-meld-at-transplant-and-median-peld-at-transplant.pdf",
    # cohort 03/01/2022-02/28/2023
    "median-meld-at-transplant-and-median-peld-at-transplant_03302023.pdf":
        "https://web.archive.org/web/20230415100517id_/https://optn.transplant.hrsa.gov/media/zpdbmndy/median-meld-at-transplant-and-median-peld-at-transplant_03302023.pdf",
    # cohort 09/01/2022-08/31/2023
    "median-meld-at-transplant-and-median-peld-at-transplant-09212023.pdf":
        "https://web.archive.org/web/20231024140651id_/https://optn.transplant.hrsa.gov/media/ukqisspz/median-meld-at-transplant-and-median-peld-at-transplant-09212023.pdf",
    # cohort 03/01/2023-02/29/2024
    "median-meld-at-transplant-and-median-peld-at-transplant-03272024.pdf":
        "https://web.archive.org/web/20240420201051id_/https://optn.transplant.hrsa.gov/media/vlho1uf1/median-meld-at-transplant-and-median-peld-at-transplant-03272024.pdf",
    # cohort 09/01/2023-08/31/2024
    "median-meld-at-transplant-and-median-peld-at-transplant-09242024.pdf":
        "https://web.archive.org/web/20240929145118id_/https://optn.transplant.hrsa.gov/media/rkoloixy/median-meld-at-transplant-and-median-peld-at-transplant-09242024.pdf",
}

# OPTN began calculating MMaT around the donor hospital on 2022-06-28 (OPTN
# "MMaT donor hospital 2-year report"). Before that MMaT was computed within
# 250 NM of each transplant program, a different quantity that is not
# comparable on this map, so earlier tables are deliberately excluded. The
# first donor-hospital table took effect at implementation rather than in the
# usual March/September cycle, so its Cohort_Date is overridden here.
EFFECTIVE_DATE_OVERRIDES = {
    "02/28/2022": "2022-06",
}

PDF_LINK_RE = re.compile(r"median[-_]?meld.*\.pdf$", re.I)
NEWS_LINK_RE = re.compile(r"median[-_ ]meld", re.I)
USER_AGENT = "MELD-Calculator-MMaT-History/1.0 (+https://github.com/SurgeryAI/meldcalc)"

STATE_RE = re.compile(r"^[A-Z]{2}$")
CODE_RE = re.compile(r"^[0-9A-Z]{6}-[0-9A-Z]*$")
SCORE_RE = re.compile(r"^\d{1,2}$")
DATE_RE = re.compile(r"^\d{1,2}/\d{1,2}/\d{4}$")  # 2022-06 edition omits zero padding
TITLE_RE = re.compile(
    r"Table\s*1\.\s*Median MELD at Transplant by Donor Hospital,?\s*"
    r"(\d{2}/\d{2}/\d{4})\s*[–-]\s*(\d{2}/\d{2}/\d{4})"
)

FIELDNAMES = [
    "Cohort_Date",
    "state",
    "city",
    "donor_hospital_code",
    "donor_hospital_name",
    "median_meld",
    "cohort_begin_date",
    "cohort_end_date",
    "latitude",
    "longitude",
]


def log(msg: str) -> None:
    print(msg, flush=True)


# ── 1. Scrape ────────────────────────────────────────────────────────────────

def _get(session, url: str, timeout: int = 30):
    resp = session.get(url, timeout=timeout)
    resp.raise_for_status()
    return resp


def discover_pdf_urls(session) -> list[str]:
    """Return every MMaT PDF URL reachable from the resource page and news."""
    pdfs: dict[str, None] = {}
    pages: dict[str, None] = dict.fromkeys(SEED_PAGES)

    def harvest(url: str, follow_news: bool) -> None:
        try:
            html = _get(session, url).text
        except Exception as e:  # noqa: BLE001
            log(f"    [!] could not fetch {url}: {e}")
            return
        soup = BeautifulSoup(html, "html.parser")
        for a in soup.find_all("a", href=True):
            href = urljoin(url, a["href"]).split("#")[0]
            text = a.get_text(" ", strip=True)
            if PDF_LINK_RE.search(urlparse(href).path):
                pdfs.setdefault(href, None)
            elif follow_news and "/news" in href and (
                NEWS_LINK_RE.search(href) or NEWS_LINK_RE.search(text)
            ):
                pages.setdefault(href, None)

    log(f"[*] Scraping {SOURCE_URL}")
    harvest(SOURCE_URL, follow_news=True)
    log(f"[*] Scraping {NEWS_INDEX_URL} for MMaT announcements")
    harvest(NEWS_INDEX_URL, follow_news=True)
    for page in list(pages):
        log(f"    -> {page}")
        harvest(page, follow_news=False)

    if not pdfs:
        log("[!] Crawl found no PDF links; falling back to known report URLs.")
    for u in SEED_PDFS:
        pdfs.setdefault(u, None)
    return list(pdfs)


# ── 2. Download ──────────────────────────────────────────────────────────────

def _is_immutable(url: str) -> bool:
    """Internet Archive captures (`web.archive.org/web/<ts>id_/...`) never change."""
    return urlparse(url).netloc.lower() == "web.archive.org"


def download_pdfs(session, urls: list[str], pdf_dir: str) -> None:
    os.makedirs(pdf_dir, exist_ok=True)
    targets = [(u, os.path.basename(urlparse(u).path)) for u in urls]
    targets += [(u, name) for name, u in ARCHIVED_PDFS.items()]
    for url, name in targets:
        dest = os.path.join(pdf_dir, name)
        cached = os.path.exists(dest) and os.path.getsize(dest) > 10_000
        if cached and _is_immutable(url):
            log(f"    [=] cached   {name} (archived capture)")
            continue
        # HRSA re-publishes some reports at the same undated URL, so a cached
        # copy is revalidated rather than trusted by filename.
        headers = {}
        if cached:
            headers["If-Modified-Since"] = email.utils.formatdate(os.path.getmtime(dest), usegmt=True)
        try:
            resp = session.get(url, timeout=60, headers=headers)
            if resp.status_code == 304:
                log(f"    [=] current  {name} (not modified)")
                continue
            resp.raise_for_status()
            if not resp.content.startswith(b"%PDF"):
                log(f"    [!] not a PDF (redirected?) {url}")
                continue
            if cached:
                with open(dest, "rb") as f:
                    if f.read() == resp.content:
                        log(f"    [=] current  {name} (unchanged)")
                        continue
                # Keep the superseded report: it may be the only copy of an
                # older cohort. The parser skips duplicate cohorts, and the
                # current file ("x.pdf") sorts before "x_superseded-…", so a
                # corrected re-publication of the same cohort wins.
                stamp = dt.datetime.fromtimestamp(os.path.getmtime(dest)).strftime("%Y%m%d")
                stem, ext = os.path.splitext(name)
                kept = os.path.join(pdf_dir, f"{stem}_superseded-{stamp}{ext}")
                n = 2
                while os.path.exists(kept):
                    kept = os.path.join(pdf_dir, f"{stem}_superseded-{stamp}-{n}{ext}")
                    n += 1
                os.replace(dest, kept)
                log(f"    [~] kept superseded copy as {os.path.basename(kept)}")
            tmp = dest + ".part"
            with open(tmp, "wb") as f:
                f.write(resp.content)
            os.replace(tmp, dest)
            # Stamp the file with the server's Last-Modified so the next
            # If-Modified-Since compares server time with server time.
            last_mod = resp.headers.get("Last-Modified")
            if last_mod:
                try:
                    ts = email.utils.parsedate_to_datetime(last_mod).timestamp()
                    os.utime(dest, (ts, ts))
                except (TypeError, ValueError, OverflowError):
                    pass
            log(f"    [{'~' if cached else '+'}] {'updated ' if cached else 'download'} {name} "
                f"({len(resp.content) / 1e6:.1f} MB)")
            time.sleep(0.5)  # be polite to hrsa.gov
        except Exception as e:  # noqa: BLE001
            log(f"    [!] download failed {name}: {e}")


# ── 3. Parse ─────────────────────────────────────────────────────────────────

def _lines(page, y_tol: float = 2.0):
    """Group pdfplumber words into visual lines (sorted top→bottom, left→right)."""
    words = page.extract_words(keep_blank_chars=False, use_text_flow=False)
    words.sort(key=lambda w: (round(w["top"]), w["x0"]))
    lines: list[list[dict]] = []
    for w in words:
        if lines and abs(lines[-1][0]["top"] - w["top"]) <= y_tol:
            lines[-1].append(w)
        else:
            lines.append([w])
    for ln in lines:
        ln.sort(key=lambda w: w["x0"])
    return lines


def _header_columns(lines):
    """Locate the 'State City Code Name Median Begin End' header; return x0s."""
    for ln in lines:
        texts = [w["text"] for w in ln]
        if texts[:7] == ["State", "City", "Code", "Name", "Median", "Begin", "End"]:
            return {t: w["x0"] for t, w in zip(texts, ln)}
    return None


def _norm_date(d: str) -> str:
    """'3/1/2021' -> '03/01/2021' so every edition uses one format."""
    m, day, y = d.split("/")
    return f"{int(m):02d}/{int(day):02d}/{y}"


def parse_pdf(path: str) -> dict:
    """Parse Table 1 of one MMaT PDF into rows + cohort metadata."""
    rows: list[dict] = []
    unparsed: list[str] = []
    cohort: tuple[str, str] | None = None
    national_peld: int | None = None

    with pdfplumber.open(path) as pdf:
        for page in pdf.pages:
            text = page.extract_text() or ""
            m = TITLE_RE.search(text)
            if m:
                cohort = cohort or (m.group(1), m.group(2))
            mp = re.search(r"Table 2\..*?\n.*?\n\s*(\d{1,2})\s+\d{2}/\d{2}/\d{4}", text, re.S)
            if mp:
                national_peld = int(mp.group(1))

            lines = _lines(page)
            cols = _header_columns(lines)
            if cols is None:
                continue  # narrative-only or Table 2 page
            header_top = next(ln[0]["top"] for ln in lines if ln[0]["text"] == "State"
                              and len(ln) >= 7 and ln[1]["text"] == "City")
            # Data cells are left-aligned under centred headers.
            state_max_x = (cols["State"] + cols["City"]) / 2
            code_min_x = cols["City"] + 20
            score_min_x = cols["Name"] + 60

            prev = None  # (row dict, column x-anchors) of the last row on this page
            for ln in lines:
                if ln[0]["top"] <= header_top + 1:
                    continue  # title / header block
                toks = [w["text"] for w in ln]
                is_row = (
                    len(toks) >= 6
                    and STATE_RE.match(toks[0].upper())
                    and ln[0]["x0"] < state_max_x
                    and SCORE_RE.match(toks[-3]) and DATE_RE.match(toks[-2]) and DATE_RE.match(toks[-1])
                    and ln[-3]["x0"] >= score_min_x
                )
                code_idx = None
                if is_row:
                    code_idx = next(
                        (i for i, w in enumerate(ln[1:-3], 1)
                         if CODE_RE.match(w["text"]) and w["x0"] >= code_min_x),
                        None,
                    )
                if is_row and code_idx is not None:
                    row = {
                        "state": toks[0].upper(),
                        "city": " ".join(toks[1:code_idx]),
                        "donor_hospital_code": toks[code_idx],
                        "donor_hospital_name": " ".join(toks[code_idx + 1:-3]),
                        "median_meld": int(toks[-3]),
                        "cohort_begin_date": _norm_date(toks[-2]),
                        "cohort_end_date": _norm_date(toks[-1]),
                    }
                    rows.append(row)
                    # Column anchors for any wrapped continuation of this row:
                    # city ends where the code starts; code ends at its x1.
                    prev = (row, ln[0]["top"], ln[code_idx]["x0"], ln[code_idx]["x1"] + 4, ln[-3]["x0"])
                    continue

                if toks[0] == "Table":
                    break  # Table 2 (national PELD) follows Table 1 on the last page

                # Wrapped cell text: a line with no state/score/dates that sits
                # directly beneath a row. Each word goes to whichever column
                # of that row it is aligned with.
                if (
                    prev
                    and 0 < ln[0]["top"] - prev[1] < 14  # rows are ~15.3 pt apart; wraps ~11 pt
                    and ln[0]["x0"] >= state_max_x
                    and not any(DATE_RE.match(t) for t in toks)
                ):
                    row, _, code_x, name_x, score_x = prev
                    for w in ln:
                        if w["x0"] < code_x - 1:
                            row["city"] += " " + w["text"]
                        elif w["x0"] < name_x - 1:
                            row["donor_hospital_code"] += w["text"]
                        elif w["x0"] < score_x - 1:
                            row["donor_hospital_name"] += " " + w["text"]
                        else:
                            unparsed.append(" ".join(toks))
                            break
                    continue
                unparsed.append(" ".join(toks))

    for r in rows:
        r["city"] = re.sub(r"\s+", " ", r["city"]).strip().rstrip(",")
        r["donor_hospital_name"] = re.sub(r"\s+", " ", r["donor_hospital_name"]).strip()
        if r["donor_hospital_code"] == "BERMDA-":  # defensive: wrap not captured
            r["donor_hospital_code"] = "BERMDA-NMB"

    return {"path": path, "rows": rows, "unparsed": unparsed,
            "cohort": cohort, "national_peld": national_peld}


def cohort_date_for(end_date: str) -> str:
    """'08/31/2025' -> '2025-09' (month the scores took effect)."""
    if end_date in EFFECTIVE_DATE_OVERRIDES:
        return EFFECTIVE_DATE_OVERRIDES[end_date]
    end = dt.datetime.strptime(end_date, "%m/%d/%Y").date()
    return (end + dt.timedelta(days=1)).strftime("%Y-%m")


# ── 4/5. Validate, join coordinates, write ───────────────────────────────────

def geocode(session, city: str, state: str):
    try:
        r = session.get(
            "https://nominatim.openstreetmap.org/search",
            params={"city": city, "state": state, "country": "USA", "format": "json", "limit": 1},
            timeout=10,
        )
        r.raise_for_status()
        data = r.json()
        time.sleep(1.1)  # Nominatim usage policy: max 1 req/s
        if data:
            return [round(float(data[0]["lat"]), 4), round(float(data[0]["lon"]), 4)]
    except Exception as e:  # noqa: BLE001
        log(f"    [!] geocoding failed for {city}, {state}: {e}")
    return None


def check_against_active(rows: list[dict], cohort_date: str, active_csv: str) -> bool:
    """Warn if the newest history cohort differs from assets/mmat_data.csv.

    The app shows mmat_data.csv as the cohort in effect and the history CSV in
    the Time Machine; they should agree. Whitespace and case in hospital names
    (`Tx` / `TX`) and a trailing comma in city names are ignored.
    """
    if not os.path.exists(active_csv):
        log(f"[!] Self-check skipped: {active_csv} not found")
        return False

    def norm_name(s: str) -> str:
        return re.sub(r"\s+", "", s).lower()

    def norm_city(s: str) -> str:
        return re.sub(r"\s+", " ", s).strip().rstrip(",").strip().lower()

    with open(active_csv, newline="", encoding="utf-8") as f:
        active = {r["donor_hospital_code"].strip().upper(): r for r in csv.DictReader(f)}
    hist = {r["donor_hospital_code"].upper(): r for r in rows}
    problems: list[str] = []
    only_active = sorted(active.keys() - hist.keys())
    only_hist = sorted(hist.keys() - active.keys())
    if only_active:
        problems.append(f"{len(only_active)} code(s) only in mmat_data.csv, e.g. {only_active[:5]}")
    if only_hist:
        problems.append(f"{len(only_hist)} code(s) only in history {cohort_date}, e.g. {only_hist[:5]}")
    for code in sorted(active.keys() & hist.keys()):
        a, h = active[code], hist[code]
        fields = []
        if int(a["median_meld"]) != int(h["median_meld"]):
            fields.append(f"median_meld {a['median_meld']}≠{h['median_meld']}")
        if a["state"].strip().upper() != h["state"]:
            fields.append("state")
        if norm_city(a["city"]) != norm_city(h["city"]):
            fields.append(f"city {a['city']!r}≠{h['city']!r}")
        if norm_name(a["donor_hospital_name"]) != norm_name(h["donor_hospital_name"]):
            fields.append("name")
        if (a["cohort_begin_date"].strip(), a["cohort_end_date"].strip()) != (
                h["cohort_begin_date"], h["cohort_end_date"]):
            fields.append("cohort dates")
        if fields:
            problems.append(f"{code}: {', '.join(fields)}")
    if problems:
        log(f"[!] WARNING: newest cohort {cohort_date} does not match {os.path.basename(active_csv)} "
            f"({len(problems)} difference(s)):")
        for p in problems[:10]:
            log(f"      {p}")
        if len(problems) > 10:
            log(f"      … {len(problems) - 10} more")
        return False
    log(f"[✓] Self-check: newest cohort {cohort_date} matches {os.path.basename(active_csv)} "
        f"({len(hist):,} hospitals)")
    return True


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--repo-root", default=os.path.join(os.path.dirname(__file__), ".."))
    ap.add_argument("--pdf-dir", default=None, help="PDF cache (default: <repo>/data/mmat_pdfs)")
    ap.add_argument("--offline", action="store_true", help="skip scraping/downloading; use cached PDFs")
    ap.add_argument("--geocode", action="store_true", help="geocode cities missing from mmat_coordinates.json")
    ap.add_argument("--extra-url", default="", help="optional extra OPTN PDF URL to download and include")
    ap.add_argument("--update-active", action="store_true",
                    help="sync assets/mmat_data.csv and assets/mmat_manifest.json when the newest cohort changes")
    args = ap.parse_args()

    root = os.path.abspath(args.repo_root)
    pdf_dir = args.pdf_dir or os.path.join(root, "data", "mmat_pdfs")
    assets = os.path.join(root, "assets")
    out_csv = os.path.join(assets, "mmat_historical_data.csv")
    coords_path = os.path.join(assets, "mmat_coordinates.json")

    session = None
    if requests is not None:
        session = requests.Session()
        session.headers["User-Agent"] = USER_AGENT

    # 1–2. Scrape + download
    if args.offline:
        log("[*] Offline mode: using cached PDFs only.")
    elif session is None:
        log("[!] requests/bs4 not installed; using cached PDFs only.")
    else:
        urls = discover_pdf_urls(session)
        extra_url = (args.extra_url or "").strip()
        if extra_url and extra_url not in urls:
            urls.append(extra_url)
        log(f"[*] {len(urls)} MMaT PDF link(s) found; syncing cache at {pdf_dir}")
        download_pdfs(session, urls, pdf_dir)

    pdf_paths = sorted(
        os.path.join(pdf_dir, f) for f in os.listdir(pdf_dir) if f.lower().endswith(".pdf")
    ) if os.path.isdir(pdf_dir) else []
    if not pdf_paths:
        log(f"[!] No PDFs in {pdf_dir}. Nothing to build.")
        return 1

    # 3. Parse
    cohorts: dict[str, dict] = {}
    for p in pdf_paths:
        log(f"[*] Parsing {os.path.basename(p)}")
        res = parse_pdf(p)
        if not res["rows"]:
            log("    [-] no donor-hospital table (pre-policy-1379 format?) — skipped")
            continue
        begins = Counter(r["cohort_begin_date"] for r in res["rows"])
        ends = Counter(r["cohort_end_date"] for r in res["rows"])
        if len(begins) != 1 or len(ends) != 1:
            log(f"    [!] mixed cohort dates in one PDF: {dict(begins)} / {dict(ends)} — skipped")
            continue
        begin, end = next(iter(begins)), next(iter(ends))
        if res["cohort"] and res["cohort"] != (begin, end):
            log(f"    [!] title cohort {res['cohort']} disagrees with rows {(begin, end)} — skipped")
            continue
        cdate = cohort_date_for(end)
        if cdate in cohorts:
            log(f"    [=] duplicate of cohort {cdate} already parsed — skipped")
            continue
        res.update(begin=begin, end=end, cohort_date=cdate)
        cohorts[cdate] = res
        log(f"    [✓] {len(res['rows']):,} hospitals, cohort {begin}–{end} → Cohort_Date {cdate}"
            + (f", national PELD {res['national_peld']}" if res["national_peld"] else ""))
        if res["unparsed"]:
            log(f"    [!] {len(res['unparsed'])} line(s) not parsed, e.g.: {res['unparsed'][:3]}")

    if not cohorts:
        log("[!] No usable cohorts parsed.")
        return 1

    # 4. Validate
    errors = []
    for cdate, c in cohorts.items():
        rows = c["rows"]
        if len(rows) < 1000:
            errors.append(f"{cdate}: only {len(rows)} rows")
        bad = [r for r in rows if not 6 <= r["median_meld"] <= 40]
        if bad:
            errors.append(f"{cdate}: {len(bad)} scores outside 6..40")
        dups = [k for k, v in Counter(r["donor_hospital_code"] for r in rows).items() if v > 1]
        if dups:
            log(f"    [!] {cdate}: {len(dups)} duplicate code(s), keeping first: {dups[:5]}")
            seen, uniq = set(), []
            for r in rows:
                if r["donor_hospital_code"] not in seen:
                    seen.add(r["donor_hospital_code"])
                    uniq.append(r)
            c["rows"] = uniq
    if errors:
        for e in errors:
            log(f"[!] Validation error: {e}")
        return 1

    # Heal city names that OPTN truncates in some editions: prefer the longest
    # spelling seen for the same donor hospital code across cohorts when the
    # shorter one is a prefix of it.
    best_city: dict[str, str] = {}
    for c in cohorts.values():
        for r in c["rows"]:
            cur = best_city.get(r["donor_hospital_code"])
            if cur is None or (len(r["city"]) > len(cur) and r["city"].lower().startswith(cur.lower())):
                best_city[r["donor_hospital_code"]] = r["city"]
    healed = 0
    for cdate in sorted(cohorts):
        for r in cohorts[cdate]["rows"]:
            b = best_city[r["donor_hospital_code"]]
            if b != r["city"] and b.lower().startswith(r["city"].lower()):
                log(f"    [~] {cdate} {r['donor_hospital_code']}: city {r['city']!r} → {b!r}")
                r["city"] = b
                healed += 1
    if healed:
        log(f"[*] Healed {healed} truncated city name(s) using other cohorts.")

    # Join coordinates
    with open(coords_path) as f:
        coords = json.load(f)
    missing = sorted({(r["city"], r["state"]) for c in cohorts.values() for r in c["rows"]
                      if f"{r['city'].lower()}|{r['state']}" not in coords})
    if missing:
        log(f"[*] {len(missing)} city/state pair(s) not in mmat_coordinates.json")
        if args.geocode and session is not None:
            added = 0
            for city, state in missing:
                g = geocode(session, city, state)
                if g:
                    coords[f"{city.lower()}|{state}"] = g
                    added += 1
            if added:
                # Same single-line, key-sorted layout as the committed file,
                # so a geocoding run produces a minimal diff.
                tmp = coords_path + ".part"
                with open(tmp, "w", encoding="utf-8") as f:
                    json.dump(dict(sorted(coords.items())), f)
                os.replace(tmp, coords_path)
                log(f"    [+] geocoded and saved {added} location(s)")
        still = [m for m in missing if f"{m[0].lower()}|{m[1]}" not in coords]
        if still:
            log(f"    [!] {len(still)} location(s) left without coordinates (rows kept, lat/long blank; "
                f"the app skips them): {still[:8]}{' …' if len(still) > 8 else ''}")

    # 5. Write
    out_rows = []
    for cdate in sorted(cohorts):
        for r in sorted(cohorts[cdate]["rows"], key=lambda r: (r["state"], r["city"].lower(), r["donor_hospital_code"])):
            ll = coords.get(f"{r['city'].lower()}|{r['state']}")
            out_rows.append({
                "Cohort_Date": cdate,
                **r,
                "latitude": f"{ll[0]:.4f}" if ll else "",
                "longitude": f"{ll[1]:.4f}" if ll else "",
            })
    os.makedirs(assets, exist_ok=True)
    tmp = out_csv + ".part"
    with open(tmp, "w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=FIELDNAMES)
        w.writeheader()
        w.writerows(out_rows)
    os.replace(tmp, out_csv)

    # Audit
    log("\n" + "=" * 72)
    log("MMaT TIME MACHINE — COHORT AUDIT")
    log("=" * 72)
    log(f"{'Cohort':8} {'Window':25} {'Hosp':>6} {'Mean':>6} {'Med':>4} {'Min':>4} {'Max':>4} {'ΔMean':>7}  Moved")
    prev = None
    for cdate in sorted(cohorts):
        c = cohorts[cdate]
        s = [r["median_meld"] for r in c["rows"]]
        by_code = {r["donor_hospital_code"]: r["median_meld"] for r in c["rows"]}
        delta = moved = ""
        if prev:
            delta = f"{statistics.mean(s) - statistics.mean(prev.values()):+.2f}"
            common = by_code.keys() & prev.keys()
            moved = f"{sum(1 for k in common if by_code[k] != prev[k]) / max(len(common), 1):.0%}"
        log(f"{cdate:8} {c['begin'] + '–' + c['end']:25} {len(s):>6,} {statistics.mean(s):>6.2f} "
            f"{int(statistics.median(s)):>4} {min(s):>4} {max(s):>4} {delta:>7}  {moved}")
        prev = by_code
    no_ll = sum(1 for r in out_rows if not r["latitude"])
    log("=" * 72)
    log(f"[✓] Wrote {len(out_rows):,} rows across {len(cohorts)} cohort(s) to {os.path.relpath(out_csv, root)}"
        f" ({os.path.getsize(out_csv) / 1e6:.2f} MB; {no_ll} row(s) without coordinates)")

    newest = max(cohorts)
    active_csv = os.path.join(assets, "mmat_data.csv")
    matches_active = check_against_active(cohorts[newest]["rows"], newest, active_csv)
    if args.update_active and not matches_active:
        c = cohorts[newest]
        active_fields = [
            "state",
            "city",
            "donor_hospital_code",
            "donor_hospital_name",
            "median_meld",
            "cohort_begin_date",
            "cohort_end_date",
        ]
        active_rows = sorted(
            c["rows"],
            key=lambda r: (r["state"], r["city"].lower(), r["donor_hospital_code"]),
        )
        tmp_active = active_csv + ".part"
        with open(tmp_active, "w", newline="", encoding="utf-8") as f:
            w = csv.DictWriter(f, fieldnames=active_fields)
            w.writeheader()
            w.writerows(active_rows)
        os.replace(tmp_active, active_csv)

        manifest_path = os.path.join(assets, "mmat_manifest.json")
        manifest = {
            "cohort_version": newest.replace("-", "."),
            "cohort_begin_date": c["begin"],
            "cohort_end_date": c["end"],
            "donor_hospital_count": len(active_rows),
            "manifest_url": "https://raw.githubusercontent.com/SurgeryAI/meldcalc/main/assets/mmat_manifest.json",
            "csv_url": "https://raw.githubusercontent.com/SurgeryAI/meldcalc/main/assets/mmat_data.csv",
            "coordinates_url": "https://raw.githubusercontent.com/SurgeryAI/meldcalc/main/assets/mmat_coordinates.json",
            "last_updated": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        }
        tmp_manifest = manifest_path + ".part"
        with open(tmp_manifest, "w", encoding="utf-8") as f:
            json.dump(manifest, f, indent=2)
            f.write("\n")
        os.replace(tmp_manifest, manifest_path)
        log(f"[✓] Synced active dataset {os.path.basename(active_csv)} and {os.path.basename(manifest_path)} "
            f"to cohort {newest} ({len(active_rows):,} hospitals)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
