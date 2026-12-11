#!/usr/bin/env python3
"""
Generate the OMOP 5.3.1 dedup scripts and their diagnostics from the spec spreadsheet.

Usage:
    python generate_dedup.py "OMOP dedup spec all domains.xlsx" --out ..

Reads the "Match columns" and "Policies" sheets of the spec (downloaded from the Sheet as .xlsx) and writes, for each
table, deduplicate_<table>.sql into --out and diagnostics/<table>_diagnostics.sql under it. A file is only rewritten
when its content changes (the Last Modified / Generated line is ignored in that comparison).

Every cell is checked before anything is written. An option the generator does not implement yet (for example a
site-priority survivor, or merging crossed unknowns) stops the run with a message naming the cell.

Requires: Python 3.8+, openpyxl.

AI Transparency Statement: These scripts were written with the assistance of Claude. Thorough, human-led unit tests
will be completed and documented before these scripts are used in a production capacity.

Settings on Match columns, and how they map to SQL:
  Exact                          compared as stored (text: see the Policies text setting)
  Exact; 0/blank = NULL          NULLIF(x, 0); text: blank or whitespace-only = NULL
  Override; 0/blank/NULL unknown normalized as above, and overridable (step 2)
  Override; NULL only unknown    numbers: compared as stored, 0 is a real value; text: blank = unknown; overridable
  Not matched                    ignored when matching
  -- (em dash)                   the table has no such column
"""
import argparse
import datetime
import os
import re
import sys

AI = ("--AI Transparency Statement: These scripts were written with the assistance of Claude. Thorough, human-led unit tests\n"
      "--will be completed and documented before these scripts are used in a production capacity.\n")

# Fixed facts about each table: names, the alias and CTE name used in its script, and when its script was first written.
TABLE_INFO = {
    "condition_occurrence": dict(pk="condition_occurrence_id", alias="c", cte="all_conds", created="9/21/26",
                                 concept="condition_concept_id", date="condition_start_date",
                                 datetime="condition_start_datetime", type="condition_type_concept_id",
                                 end_date="condition_end_date", end_datetime="condition_end_datetime",
                                 source_value="condition_source_value", source_concept="condition_source_concept_id"),
    "procedure_occurrence": dict(pk="procedure_occurrence_id", alias="p", cte="all_procs", created="12/8/26",
                                 concept="procedure_concept_id", date="procedure_date",
                                 datetime="procedure_datetime", type="procedure_type_concept_id",
                                 end_date=None, end_datetime=None,
                                 source_value="procedure_source_value", source_concept="procedure_source_concept_id"),
    "drug_exposure": dict(pk="drug_exposure_id", alias="d", cte="all_drugs", created="12/8/26",
                          concept="drug_concept_id", date="drug_exposure_start_date",
                          datetime="drug_exposure_start_datetime", type="drug_type_concept_id",
                          end_date="drug_exposure_end_date", end_datetime="drug_exposure_end_datetime",
                          source_value="drug_source_value", source_concept="drug_source_concept_id"),
    "measurement": dict(pk="measurement_id", alias="m", cte="all_meas", created="10/29/26",
                        concept="measurement_concept_id", date="measurement_date",
                        datetime="measurement_datetime", type="measurement_type_concept_id",
                        end_date=None, end_datetime=None,
                        source_value="measurement_source_value", source_concept="measurement_source_concept_id"),
    "observation": dict(pk="observation_id", alias="o", cte="all_obs", created="12/11/26",
                        concept="observation_concept_id", date="observation_date",
                        datetime="observation_datetime", type="observation_type_concept_id",
                        end_date=None, end_datetime=None,
                        source_value="observation_source_value", source_concept="observation_source_concept_id"),
    "device_exposure": dict(pk="device_exposure_id", alias="dv", cte="all_devices", created="12/11/26",
                            concept="device_concept_id", date="device_exposure_start_date",
                            datetime="device_exposure_start_datetime", type="device_type_concept_id",
                            end_date="device_exposure_end_date", end_datetime="device_exposure_end_datetime",
                            source_value="device_source_value", source_concept="device_source_concept_id"),
}

# Short names for normalized columns in the SQL (anything not listed becomes <column>_norm).
ALIASES = {"condition_status_concept_id": "status_norm", "modifier_concept_id": "modifier_norm",
           "qualifier_concept_id": "qualifier_norm", "operator_concept_id": "operator_norm",
           "value_as_number": "value_as_number", "value_as_string": "value_string_norm",
           "value_as_concept_id": "value_concept_norm", "unit_concept_id": "unit_norm",
           "quantity": "quantity_norm", "refills": "refills_norm", "days_supply": "days_norm", "sig": "sig_norm",
           "route_concept_id": "route_norm", "stop_reason": "stop_norm", "lot_number": "lot_norm",
           "unique_device_id": "udi_norm"}
TEXT_COLUMNS = {"stop_reason", "sig", "lot_number", "value_as_string", "unique_device_id", "measurement_time",
                "condition_status_source_value", "modifier_source_value", "qualifier_source_value",
                "unit_source_value", "value_source_value", "route_source_value", "dose_unit_source_value"}
DATE_COLUMNS = {"condition_end_date", "condition_end_datetime", "drug_exposure_end_date", "drug_exposure_end_datetime",
                "verbatim_end_date", "device_exposure_end_date", "device_exposure_end_datetime"}

SETTINGS = {"Not matched": None, "Exact": "E", "Exact; 0/blank = NULL": "E0",
            "Override; 0/blank/NULL unknown": "O0", "Override; NULL only unknown": "ON", "—": "-"}
PRECISION = {"Minute": "MINUTE", "Hour": "HOUR", "Day": "DAY"}
FINER = {"MINUTE": "Seconds and milliseconds are ignored.", "HOUR": "Minutes and seconds are ignored.",
         "DAY": "The time of day is ignored."}
TEXT_POLICIES = ("Trim; case kept", "Trim; ignore case", "Exact as stored")

# Columns of each table in OMOP CDM 5.3.1 (from OHDSI CommonDataModel, OMOP_CDMv5.3_Field_Level.csv)
CDM_COLUMNS = {
    "condition_occurrence": [
        "condition_occurrence_id", "person_id", "condition_concept_id", "condition_start_date",
        "condition_start_datetime", "condition_end_date", "condition_end_datetime",
        "condition_type_concept_id", "condition_status_concept_id", "stop_reason", "provider_id",
        "visit_occurrence_id", "visit_detail_id", "condition_source_value", "condition_source_concept_id",
        "condition_status_source_value",
    ],
    "procedure_occurrence": [
        "procedure_occurrence_id", "person_id", "procedure_concept_id", "procedure_date", "procedure_datetime",
        "procedure_type_concept_id", "modifier_concept_id", "quantity", "provider_id", "visit_occurrence_id",
        "visit_detail_id", "procedure_source_value", "procedure_source_concept_id", "modifier_source_value",
    ],
    "drug_exposure": [
        "drug_exposure_id", "person_id", "drug_concept_id", "drug_exposure_start_date",
        "drug_exposure_start_datetime", "drug_exposure_end_date", "drug_exposure_end_datetime",
        "verbatim_end_date", "drug_type_concept_id", "stop_reason", "refills", "quantity", "days_supply",
        "sig", "route_concept_id", "lot_number", "provider_id", "visit_occurrence_id", "visit_detail_id",
        "drug_source_value", "drug_source_concept_id", "route_source_value", "dose_unit_source_value",
    ],
    "measurement": [
        "measurement_id", "person_id", "measurement_concept_id", "measurement_date", "measurement_datetime",
        "measurement_time", "measurement_type_concept_id", "operator_concept_id", "value_as_number",
        "value_as_concept_id", "unit_concept_id", "range_low", "range_high", "provider_id",
        "visit_occurrence_id", "visit_detail_id", "measurement_source_value", "measurement_source_concept_id",
        "unit_source_value", "value_source_value",
    ],
    "observation": [
        "observation_id", "person_id", "observation_concept_id", "observation_date", "observation_datetime",
        "observation_type_concept_id", "value_as_number", "value_as_string", "value_as_concept_id",
        "qualifier_concept_id", "unit_concept_id", "provider_id", "visit_occurrence_id", "visit_detail_id",
        "observation_source_value", "observation_source_concept_id", "unit_source_value",
        "qualifier_source_value",
    ],
    "device_exposure": [
        "device_exposure_id", "person_id", "device_concept_id", "device_exposure_start_date",
        "device_exposure_start_datetime", "device_exposure_end_date", "device_exposure_end_datetime",
        "device_type_concept_id", "unique_device_id", "quantity", "provider_id", "visit_occurrence_id",
        "visit_detail_id", "device_source_value", "device_source_concept_id",
    ],
}


# ---------------------------------------------------------------- reading the spec

class SpecError(Exception):
    pass


def column_for(label, table):
    """Map a Match columns row label to this table's column, or None if the table has no such column."""
    info = TABLE_INFO[table]
    roles = {"Primary key (<table>_id)": info["pk"], "person_id": "person_id",
             "Main concept (<domain>_concept_id)": info["concept"], "Start date": info["date"],
             "Start datetime": info["datetime"], "End date": info["end_date"], "End datetime": info["end_datetime"],
             "Type concept (<domain>_type_concept_id)": info["type"],
             "Source value (<domain>_source_value)": info["source_value"],
             "Source concept (<domain>_source_concept_id)": info["source_concept"],
             "data_partner_id (local)": "data_partner_id"}
    col = roles.get(label, label)
    if col is None:
        return None
    if col == "data_partner_id" or col in CDM_COLUMNS[table]:
        return col
    if label not in roles and not any(label in cols for cols in CDM_COLUMNS.values()):
        raise SpecError(f"Match columns: unknown row label '{label}'")
    return None


def read_sheet(wb, name):
    if name not in wb.sheetnames:
        raise SpecError(f"the spreadsheet has no '{name}' sheet")
    ws = wb[name]
    header = [c.value for c in ws[1]]
    rows = []
    for r in ws.iter_rows(min_row=2, values_only=True):
        if r and r[0] is not None and str(r[0]).strip():
            rows.append([str(v).strip() if isinstance(v, str) else v for v in r])
    return header, rows


def load_spec(path, tables, modified):
    import openpyxl
    wb = openpyxl.load_workbook(path, data_only=True)
    errors = []
    mh, mrows = read_sheet(wb, "Match columns")
    ph, prows = read_sheet(wb, "Policies")
    configs = {}
    for table in tables:
        if table not in TABLE_INFO:
            errors.append(f"'{table}' is not a table this generator knows"); continue
        if table not in mh or table not in ph:
            errors.append(f"'{table}' has no column on the Match columns or Policies sheet"); continue
        info = TABLE_INFO[table]
        mi, pi = mh.index(table), ph.index(table)
        pol = {str(r[0]): r[pi] for r in prows}

        def need(row, allowed, implemented=None):
            v = pol.get(row)
            if v is None:
                errors.append(f"Policies / {row} / {table}: blank"); return None
            if v not in allowed:
                if implemented and v in implemented:
                    errors.append(f"Policies / {row} / {table}: '{v}' is not implemented in the generator yet")
                else:
                    errors.append(f"Policies / {row} / {table}: '{v}' is not a recognized option")
                return None
            return v

        fields, dt_matched, seen = [], None, set()
        for r in mrows:
            label, cell = str(r[0]), r[mi]
            try:
                col = column_for(label, table)
            except SpecError as e:
                errors.append(str(e)); continue
            where = f"Match columns / {label} / {table}"
            if col is not None:
                seen.add(col)
            if cell is None:
                errors.append(f"{where}: blank"); continue
            if cell not in SETTINGS:
                errors.append(f"{where}: '{cell}' is not a recognized setting"); continue
            s = SETTINGS[cell]
            if col is None:
                if s != "-":
                    errors.append(f"{where}: the table has no such column, so this should be '—'")
                continue
            if s == "-":
                errors.append(f"{where}: the table has this column ({col}); pick a setting"); continue
            if col in (info["pk"], "data_partner_id"):
                if s is not None: errors.append(f"{where}: must be 'Not matched'")
                continue
            if col in ("person_id", info["concept"], info["date"]):
                if s != "E": errors.append(f"{where}: must be 'Exact'")
                continue
            if col == info["datetime"]:
                if s not in (None, "E"): errors.append(f"{where}: must be 'Exact' or 'Not matched'")
                dt_matched = s == "E"
                continue
            if s is None:
                continue
            kind = "text" if col in TEXT_COLUMNS else ("date" if col in DATE_COLUMNS else "num")
            if kind == "date" and s != "E":
                errors.append(f"{where}: date columns can only be 'Exact' or 'Not matched' in this generator"); continue
            alias = "type_norm" if col == info["type"] else ALIASES.get(col, col + "_norm")
            if kind == "date": alias = col
            fields.append((col, alias, s, kind))
        missing = [c for c in CDM_COLUMNS[table] if c not in seen]
        if missing:
            errors.append(f"Match columns / {table}: no row for {', '.join(missing)}")

        prec = need("Start datetime precision", ["Not matched"] + list(PRECISION))
        if prec is not None and dt_matched is not None and (prec != "Not matched") != dt_matched:
            errors.append(f"{table}: 'Start datetime' on Match columns and 'Start datetime precision' on Policies disagree")
        need("Which patients are deduplicated", ["Multi-site only"], ["All patients"])
        if prec in PRECISION:
            need("Date-only rows next to rows with a time", ["Never merge"], ["Absorbed by timed row"])
            need("Times of exactly 00:00", ["Real time"], ["Placeholder"])
        text_matched = [f for f in fields if f[3] == "text"]
        text_policy = pol.get("Text values (trim, case)")
        if text_matched:
            text_policy = need("Text values (trim, case)", list(TEXT_POLICIES))
        overrides = [f for f in fields if f[2] in ("O0", "ON")]
        need("Crossed unknowns (X/unknown vs unknown/Y)", ["Both survive", "N/A"] if len(overrides) < 2 else ["Both survive"], ["Merge"])
        need("Unknown row matches several real rows", ["Credit all"], ["Keep unknown row"])
        for row, ok in [("Extra concept IDs that count as unknown", "None"), ("Surviving row", "Lowest ID"),
                        ("Fill survivor's NULL non-match columns from its group", "No"),
                        ("Column-specific survivor rules", "None"),
                        ("Write normalized values back (0 becomes NULL)", "No"),
                        ("Output an ID crosswalk (dropped ID to surviving ID)", "No"),
                        ("Remap visit/provider IDs through another table's crosswalk", "No"),
                        ("Extra output columns", "None")]:
            v = pol.get(row)
            if v != ok:
                errors.append(f"Policies / {row} / {table}: " + ("blank" if v is None else f"'{v}' is not implemented in the generator yet (only '{ok}')"))
        configs[table] = dict(pk=info["pk"], created=info["created"], modified=modified, alias=info["alias"],
                              cte=info["cte"], concept=info["concept"], date=info["date"],
                              datetime=(info["datetime"], bool(dt_matched)), dt_unit=PRECISION.get(prec, "MINUTE"),
                              text_policy=text_policy if text_policy in TEXT_POLICIES else "Trim; case kept",
                              fields=fields)
    if errors:
        raise SpecError("The spec has problems; nothing was written:\n  - " + "\n  - ".join(errors))
    return configs


# ---------------------------------------------------------------- SQL builders
def norm_expr(a, col, alias, setting, kind, text_policy="Trim; case kept"):
    if kind == "text":
        base = {"Trim; case kept": f"trim({a}.{col})", "Trim; ignore case": f"lower(trim({a}.{col}))",
                "Exact as stored": f"{a}.{col}"}[text_policy]
        e = f"NULLIF({base}, '')" if setting in ("E0", "O0", "ON") else base
    else:
        e = f"NULLIF({a}.{col}, 0)" if setting in ("E0", "O0") else f"{a}.{col}"
    if kind == "text" and setting in ("E0", "O0", "ON") and text_policy == "Exact as stored":
        e = f"NULLIF({a}.{col}, '')"
    return f"{e} AS {alias}" if not (e == f"{a}.{col}" and alias == col) else None


def oxford(items):
    items = list(items)
    if len(items) == 1: return items[0]
    if len(items) == 2: return items[0] + " and " + items[1]
    return ", ".join(items[:-1]) + ", and " + items[-1]


def wrap(text, first="--   ", rest="--      ", width=118):
    words, lines, cur = text.split(), [], first
    for w in words:
        if len(cur) + len(w) + 1 > width and cur.strip("- "):
            lines.append(cur.rstrip()); cur = rest
        cur += ("" if cur in (first, rest) else " ") + w
    lines.append(cur.rstrip())
    return "\n".join(lines)


def build_script(table, t):
    a, pk, cte = t["alias"], t["pk"], t["cte"]
    dt_col, dt_matched = t["datetime"]
    fields = t["fields"]
    overrides = [f for f in fields if f[2] in ("O0", "ON")]
    text_fields = [f[0] for f in fields if f[3] == "text"]

    # ---------------- header ----------------
    key_names = ["person_id", t["concept"], t["date"]] + ([f"{dt_col} (truncated to the {t['dt_unit'].lower()})"] if dt_matched else []) \
        + [f[0] for f in fields]
    r1 = [f"1. Rows are exact duplicates if they match on {oxford(key_names)}. NULLs match NULLs on every field."]
    if dt_matched:
        r1.append(f"{FINER[t['dt_unit']]} Datetimes must otherwise match exactly; the same record recorded in "
                  f"different timezones at different sites will NOT be caught. Rows with no datetime (date only) only match "
                  f"other rows with no datetime on the same date; a date-only row and a row with a datetime are never "
                  f"treated as duplicates.")
    else:
        r1.append(f"{dt_col} is not matched: rows on the same {t['date']} match whatever their times.")
    r1.append(f"{t['concept']} must match exactly: rows at different levels of a concept hierarchy are never treated as duplicates.")
    zero_null = [f[0] for f in fields if f[2] in ("E0", "O0") and f[3] == "num"]
    blank_null = [f[0] for f in fields if f[2] in ("E0", "O0", "ON") and f[3] == "text"]
    null_only = [f[0] for f in fields if f[2] == "ON" and f[3] == "num"]
    unk = []
    if zero_null: unk.append(f"For {oxford(zero_null)}, 0 and NULL are treated as the same value.")
    if blank_null: unk.append(f"For {oxford(blank_null)}, empty or whitespace-only text and NULL are treated as the same value "
                              f"(text such as '0' is a real value).")
    if null_only:
        unk.append(f"For {oxford(null_only)}, only NULL means unknown: 0 is a real value.")
    r1 += unk
    if text_fields:
        r1.append(f"Text ({oxford(text_fields)}) " + {"Trim; case kept": "is trimmed before matching; case is NOT changed.",
                  "Trim; ignore case": "is trimmed and lower-cased before matching.",
                  "Exact as stored": "is compared exactly as stored: no trimming, case kept."}[t["text_policy"]])
    rules = [wrap(r1[0])] + [wrap(x, first="--      ") for x in r1[1:]]

    no_override_unknown = [f[0] for f in fields if f[2] == "E0"]
    if not overrides:
        rules.append(wrap("2. There are no override rules."))
    elif len(overrides) == 1:
        col = overrides[0][0]
        rules.append(wrap(f"2. A row is also a duplicate (and is absorbed) if it matches another row on every field except {col}, "
                          f"and its {col} is unknown while the other row's is a real value. The row with the real value survives, "
                          f"and the absorbed row's sites are added to its contributing_sites. If there are several rows with "
                          f"different real values, the unknown row's sites are credited to all of them."))
    else:
        cols = [f[0] for f in overrides]
        rules.append(wrap(f"2. A row is also a duplicate (and is absorbed) if it differs from another row ONLY on "
                          f"{oxford(cols)}, and every field where they differ is unknown in this row and a real value in the "
                          f"other row. The row with the real value(s) survives, and the absorbed row's sites are added to its "
                          f"contributing_sites. If an absorbed row could match more than one surviving row, its sites are "
                          f"credited to all of them. Chains resolve to the most complete row."))
        rules.append(wrap("3. Rows that each have a real value where the other is unknown (e.g. X/unknown vs unknown/Y) do not "
                          "absorb each other and both survive."))
    if no_override_unknown and overrides:
        rules.append(wrap(f"{oxford(no_override_unknown)} {'has' if len(no_override_unknown)==1 else 'have'} no override: "
                          f"an unknown value does NOT merge with a real one; both rows survive.", first="--      "))

    header = f"""-- ============================================================
-- Author         : Emily Pfaff
-- Date Created   : {t['created']}
-- Last Modified  : {t['modified']}
-- OMOP Version   : 5.3.1
-- OMOP Table     : {table}
-- ============================================================
-- Prerequisites / Assumptions:
--   - The table contains data from multiple sites, and each site is identified by a number (data_partner_id) stored in the table
--   - Participants who are the same across multiple sites are already assigned the same person_id
--   - {pk} is unique across the whole table, not just within a site
-- ============================================================
-- Duplicate rules:
""" + "\n".join(rules) + """
-- ============================================================
--This may not be efficient to run as CTEs. If so, this can be broken up into multiple stages where each step
--produces an intermediate table to feed into the next step."""
    if len(overrides) >= 2:
        header += " exact_groups is the natural table to materialize,\n--since the absorption self-join reads it twice."
    header += "\n\n" + AI

    # ---------------- SQL ----------------
    norm_lines = []
    if dt_matched:
        norm_lines.append(f"date_trunc('{t['dt_unit']}', {a}.{dt_col}) AS datetime_norm")
    for col, alias, setting, kind in fields:
        e = norm_expr(a, col, alias, setting, kind, t["text_policy"])
        if e: norm_lines.append(e)
    norm_desc = []
    if dt_matched: norm_desc.append(f"truncate datetime to the {t['dt_unit'].lower()}")
    if zero_null: norm_desc.append("normalize " + oxford([f[1].replace('_norm','') for f in fields if f[0] in zero_null]) + " so that 0 and NULL are both NULL")
    if blank_null: norm_desc.append("trim text, and normalize " + oxford([f[1].replace('_norm','') for f in fields if f[0] in blank_null]) + " so that blank text and NULL are both NULL")
    if [c for c in text_fields if c not in blank_null]: norm_desc.append("trim text")
    key_cols = ["person_id", t["concept"], t["date"]] + (["datetime_norm"] if dt_matched else []) + [f[1] for f in fields]
    nonover = [c for c in key_cols if c not in [f[1] for f in overrides]]
    required = {"person_id", t["concept"], t["date"]}

    def key_list(cols, indent="        "):
        out, line = [], indent
        for i, c in enumerate(cols):
            piece = c + ("," if i < len(cols) - 1 else "")
            if len(line) + len(piece) > 110:
                out.append(line.rstrip()); line = indent
            line += piece + " "
        out.append(line.rstrip())
        return "\n".join(out)

    sql = f"""
--Find patients whose data is being sourced from multiple data partners
with pts_in_multiple_sites as (
	SELECT person_id
	FROM {table}
	GROUP BY person_id
	HAVING count(distinct data_partner_id) >= 2
),

--grab all {table} rows for those patients only
"""
    if norm_desc:
        sql += "--" + "; ".join(norm_desc) + "\n"
    sql += f"{cte} as (\n\tSELECT {a}.*" + "".join(f",\n\t\t{l}" for l in norm_lines) + \
           f"\n\tFROM {table} {a} JOIN pts_in_multiple_sites pts ON {a}.person_id = pts.person_id\n),\n\n"

    sql += f"""--collapse exact duplicates (rule 1), keeping the set of contributing sites for each group
--we arbitrarily select the min {pk} to represent each group
exact_groups as (
    SELECT
{key_list(key_cols)},
        collect_set(CAST(data_partner_id AS STRING)) AS site_set,
        MIN({pk}) AS group_id
    FROM {cte}
    GROUP BY
{key_list(key_cols)}
),

"""
    note_single = ("--note that this includes rows that were not themselves duplicated--it's just that the patient appears in more than one site\n"
                   "--those rows are identified by only having a single site in the \"contributing_sites\" column\n")
    surv = f"surviving_{pk}"
    if not overrides:
        sql += f"""--there are no override rules, so every exact group survives
{note_single}dedup_groups as (
    SELECT
        group_id AS {surv},
        concat_ws(',', sort_array(site_set)) AS contributing_sites
    FROM exact_groups
),

"""
    elif len(overrides) == 1:
        o = overrides[0][1]; oc = overrides[0][0]
        part = key_list([c for c in nonover], indent="                 ")
        sql += f"""--apply the {oc} override (rule 2)
--because {oc} is the only field that can be overridden, a window over every other match field is enough;
--windows treat NULL = NULL in the partition, so nullable match fields compare correctly
override_resolution as (
    SELECT
        group_id, {o}, site_set,
        MAX(CASE WHEN {o} IS NOT NULL THEN 1 ELSE 0 END) OVER w AS has_real_value,
        --collect_list skips NULLs, so this only gathers sites from the unknown-value group (at most one per partition)
        flatten(collect_list(CASE WHEN {o} IS NULL THEN site_set END) OVER w) AS unknown_value_sites
    FROM exact_groups
    WINDOW w AS (PARTITION BY
{part})
),

--drop unknown-value groups that have a real-value counterpart, and credit their sites to the real-value groups
{note_single}dedup_groups as (
    SELECT
        group_id AS {surv},
        concat_ws(',', sort_array(array_distinct(
            CASE WHEN {o} IS NOT NULL THEN concat(site_set, unknown_value_sites) ELSE site_set END
        ))) AS contributing_sites
    FROM override_resolution
    WHERE {o} IS NOT NULL OR has_real_value = 0
),

"""
    else:
        ov = [f[1] for f in overrides]
        w = max(len(x) for x in ov)
        on = []
        for c in nonover:
            op = "=" if c in required else "<=>"
            on.append(f"d.{c} {op} w.{c}")
        on_sql = "\n        AND ".join(on)
        known = "\n      AND ".join(f"(d.{c:<{w}} IS NULL OR d.{c:<{w}} = w.{c})" for c in ov)
        fills = "\n           OR ".join(f"(d.{c:<{w}} IS NULL AND w.{c:<{w}} IS NOT NULL)" for c in ov)
        d_filter = " OR ".join(f"{c} IS NULL" for c in ov)
        w_filter = " OR ".join(f"{c} IS NOT NULL" for c in ov)
        sql += f"""--find groups that should be absorbed into another group (rule 2)
--this is a self-join, but only within groups that agree on every match field that cannot be overridden,
--so each block is tiny and this is nothing like a full cartesian product
--nullable fields are joined with <=> so that NULL matches NULL
--both sides are pre-filtered: only a group with at least one unknown field can be absorbed, and only a group
--with at least one known field can absorb
absorptions as (
    SELECT
        d.group_id AS absorbed_group_id,
        w.group_id AS surviving_group_id,
        d.site_set AS absorbed_site_set
    FROM (SELECT * FROM exact_groups WHERE {d_filter}) d
    JOIN (SELECT * FROM exact_groups WHERE {w_filter}) w
        ON  {on_sql}
    --every field that is known in d must match w...
    WHERE {known}
    --...and w must fill in at least one field that is unknown in d
      AND (   {fills})
),

absorbed_groups as (
    SELECT DISTINCT absorbed_group_id FROM absorptions
),

--sites each surviving group picks up from the groups it absorbs
--(a group absorbed by a group that is itself absorbed is also matched directly to the final survivor,
--so chains are credited correctly)
absorbed_sites as (
    SELECT surviving_group_id, flatten(collect_list(absorbed_site_set)) AS absorbed_site_set
    FROM absorptions
    GROUP BY surviving_group_id
),

--keep only groups that were not absorbed, and combine their own sites with any absorbed sites
{note_single}dedup_groups as (
    SELECT
        g.group_id AS {surv},
        concat_ws(',', sort_array(array_distinct(
            concat(g.site_set, coalesce(s.absorbed_site_set, CAST(array() AS ARRAY<STRING>)))
        ))) AS contributing_sites
    FROM exact_groups g
    LEFT JOIN absorbed_groups x ON g.group_id = x.absorbed_group_id
    LEFT JOIN absorbed_sites s ON g.group_id = s.surviving_group_id
    WHERE x.absorbed_group_id IS NULL
),

"""
    sql += f"""--grab the full surviving rows back from {table}
deduped_rows as (
    SELECT {a}.*, g.contributing_sites
    FROM {table} {a} JOIN dedup_groups g
        ON {a}.{pk} = g.{surv}
),

--grab the rows that werent duped in the first place
untouched_rows as (
	SELECT
        {a}.*, CAST({a}.data_partner_id AS STRING) AS contributing_sites
    FROM {table} {a}
    LEFT JOIN pts_in_multiple_sites pts ON {a}.person_id = pts.person_id
    WHERE pts.person_id IS NULL
)

--union all rows back together, making the full {table} table
SELECT * FROM deduped_rows
UNION ALL
SELECT * FROM untouched_rows
"""
    return header + sql



SHORT = {"condition_occurrence": "cond", "procedure_occurrence": "proc", "drug_exposure": "drug",
         "measurement": "meas", "observation": "obs", "device_exposure": "dev"}

def build_diagnostics(table, t):
    s = SHORT[table]
    a, pk = t["alias"], t["pk"]
    concept, date = t["concept"], t["date"]
    dt_col, dt_matched = t["datetime"]
    fields = t["fields"]
    # text fields with NULL-only override still treat blank as unknown (same rule as gen.py)
    overrides = [f for f in fields if f[2] in ("O0", "ON")]
    ov = [f[1] for f in overrides]
    key = ["person_id", concept, date] + (["datetime_norm"] if dt_matched else []) + [f[1] for f in fields]
    required = {"person_id", concept, date}
    nonover = [c for c in key if c not in ov]
    has_type = any(f[1] == "type_norm" for f in fields)
    has_value_num = any(f[0] == "value_as_number" for f in fields)
    M, G, A = f"dx_{s}_multi", f"dx_{s}_groups", f"dx_{s}_absorptions"

    def eq(c, l="a", r="b"):
        return f"{l}.{c} {'=' if c in required else '<=>'} {r}.{c}"

    def klist(cols, ind="    "):
        out, line = [], ind
        for i, c in enumerate(cols):
            p = c + ("," if i < len(cols) - 1 else "")
            if len(line) + len(p) > 110: out.append(line.rstrip()); line = ind
            line += p + " "
        out.append(line.rstrip()); return "\n".join(out)

    norm = [f"date_trunc('{t['dt_unit']}', {a}.{dt_col}) AS datetime_norm"] if dt_matched else []
    for col, alias, setting, kind in fields:
        e = norm_expr(a, col, alias, setting, kind, t["text_policy"])
        norm.append(e if e else f"{a}.{col}")

    parts = []
    parts.append(f"""-- ============================================================
-- Author         : Emily Pfaff
-- Generated      : {t['modified']}
-- OMOP Version   : 5.3.1
-- OMOP Table     : {table}
-- Purpose        : Diagnostics for deduplicate_{table}.sql. Each query measures what one matching choice gains
--                  or gives up, so the choice can be checked against real data. Nothing here modifies data.
--                  Normalization and match fields are identical to the dedup script.
-- ============================================================
-- How to run:
--   - Run the SETUP block first, then any numbered query (each is a standalone cell).
--   - The setup objects are TEMP VIEWs for convenience. On billions of rows, change them to
--     CREATE OR REPLACE TABLE ... AS so they are computed once instead of on every query.
-- ============================================================


-- ############################################################
-- SETUP
-- ############################################################

--rows of patients with data from 2+ sites, normalized exactly as in the dedup script
CREATE OR REPLACE TEMP VIEW {M} AS
WITH pts_in_multiple_sites AS (
    SELECT person_id FROM {table}
    GROUP BY person_id HAVING count(DISTINCT data_partner_id) >= 2
)
SELECT
    {a}.{pk}, {a}.person_id, CAST({a}.data_partner_id AS STRING) AS site,
    {a}.{concept}, {a}.{date}, {a}.{dt_col} AS raw_datetime,
    """ + ",\n    ".join(norm) + f"""
FROM {table} {a} JOIN pts_in_multiple_sites pts ON {a}.person_id = pts.person_id;

--rule-1 groups, identical to exact_groups in the dedup script, plus a row count
CREATE OR REPLACE TEMP VIEW {G} AS
SELECT
{klist(key)},
    collect_set(site) AS site_set,
    MIN({pk}) AS group_id,
    count(*) AS n_rows
FROM {M}
GROUP BY
{klist(key)};
""")
    if overrides:
        w = max(len(c) for c in ov)
        on = "\n    AND ".join(eq(c, "d", "w") for c in nonover)
        flags = ",\n    ".join(f"CASE WHEN d.{c:<{w}} IS NULL AND w.{c:<{w}} IS NOT NULL THEN 1 ELSE 0 END AS f_{c}" for c in ov)
        known = "\n  AND ".join(f"(d.{c:<{w}} IS NULL OR d.{c:<{w}} = w.{c})" for c in ov)
        fills = "\n       OR ".join(f"(d.{c:<{w}} IS NULL AND w.{c:<{w}} IS NOT NULL)" for c in ov)
        parts.append(f"""
--absorption pairs (rule 2), exactly as in the dedup script, plus which fields each one fills in
--(with one overridable field the script uses a window; this pairwise form gives the same result)
CREATE OR REPLACE TEMP VIEW {A} AS
SELECT
    d.group_id AS absorbed_group_id, w.group_id AS surviving_group_id,
    {flags}
FROM {G} d JOIN {G} w
    ON  {on}
WHERE {known}
  AND (   {fills});
""")

    n = [0]
    def q(title, body, comment):
        n[0] += 1
        num = f"D{n[0]}"
        parts.append(f"""

-- ############################################################
-- {num}. {title}
-- ############################################################
""" + "\n".join("--" + line for line in comment.split("\n")) + "\n" + body.strip() + ";\n")
        return num

    if overrides:
        fill_cols = ", ".join(f"max(f_{c}) AS f_{c}" for c in ov)
        fill_sums = ",\n    ".join(f"sum(f_{c}) AS fills_{c.replace('_norm','')}" for c in ov)
        q("Impact of the overrides (rule 2)", f"""
WITH absorbed AS (SELECT DISTINCT absorbed_group_id FROM {A}),
--for each absorbed group: how many FINAL survivors it is credited to, their sites, and the fields filled in
credit AS (
    SELECT a.absorbed_group_id,
        count(*) AS n_final_survivors,
        flatten(collect_list(g.site_set)) AS survivor_sites,
        {fill_cols}
    FROM {A} a
    JOIN {G} g ON a.surviving_group_id = g.group_id
    LEFT JOIN absorbed x ON a.surviving_group_id = x.absorbed_group_id
    WHERE x.absorbed_group_id IS NULL
    GROUP BY a.absorbed_group_id
),
detail AS (
    SELECT c.*, size(array_except(g.site_set, c.survivor_sites)) > 0 AS adds_new_site
    FROM credit c JOIN {G} g ON g.group_id = c.absorbed_group_id
)
SELECT
    (SELECT sum(n_rows) FROM {G})                          AS multisite_rows,
    (SELECT count(*) FROM {G})                             AS groups_after_rule1,
    count(*)                                               AS groups_absorbed_by_override,
    (SELECT count(*) FROM {G}) - count(*)                  AS groups_after_override,
    sum(CASE WHEN n_final_survivors > 1 THEN 1 ELSE 0 END) AS absorbed_ambiguous,
    sum(CASE WHEN adds_new_site THEN 1 ELSE 0 END)         AS absorbed_adding_new_site,
    {fill_sums}
FROM detail""",
          "groups_after_override is the number of multi-site rows the dedup script keeps.\n"
          "absorbed_adding_new_site is what justifies the overrides: absorbed groups whose site is NOT already among\n"
          "their survivors' sites. fills_<field> counts absorbed groups where the override filled in that field; one\n"
          "absorption can fill several, so these can sum to more than the total.")
        q("Which sites send the rows that overrides absorb", f"""
SELECT site, count(*) AS absorbed_groups_with_site
FROM (SELECT DISTINCT absorbed_group_id FROM {A}) a
JOIN {G} g ON g.group_id = a.absorbed_group_id
LATERAL VIEW explode(g.site_set) e AS site
GROUP BY site
ORDER BY absorbed_groups_with_site DESC""", "")

    blk = ["person_id", concept, date] + (["datetime_norm"] if dt_matched else [])
    conflict_cols = ",\n        ".join(f"size(collect_set({f[1]})) AS n_{f[1]}" for f in fields)
    conflict_sums = ",\n    ".join(f"sum(CASE WHEN n_{f[1]} > 1 THEN 1 ELSE 0 END) AS conflicting_{f[0]}" for f in fields)
    q("Which fields keep cross-site rows apart", f"""
WITH blocks AS (
    SELECT
        size(array_distinct(flatten(collect_list(site_set)))) AS n_sites,
        {conflict_cols}
    FROM {G}
    GROUP BY {", ".join(blk)}
)
SELECT
    count(*) AS blocks_reported_by_2plus_sites,
    {conflict_sums}
FROM blocks
WHERE n_sites >= 2""",
      f"Blocks = {' + '.join(blk)}: the rows that COULD be the same record, reported by 2+ sites.\n"
      "For each match field: how many of those blocks hold two or more different REAL values (unknowns are not\n"
      "counted). A field with a high count is what stops cross-site rows from merging. For the type concept,\n"
      "remember that each site's ETL assigns it, so a copied record can arrive with different types.")
    if has_type:
        q("Most common conflicting type combinations, with names", f"""
WITH blocks AS (
    SELECT
        array_sort(collect_set(type_norm)) AS real_types,
        array_distinct(flatten(collect_list(site_set))) AS sites
    FROM {G}
    GROUP BY {", ".join(blk)}
),
combos AS (
    SELECT real_types, count(*) AS n_blocks
    FROM blocks
    WHERE size(sites) >= 2 AND size(real_types) >= 2
    GROUP BY real_types
    ORDER BY n_blocks DESC
    LIMIT 25
),
exploded AS (
    SELECT real_types, n_blocks, explode(real_types) AS type_id FROM combos
)
SELECT
    concat_ws(', ', transform(e.real_types, t -> CAST(t AS STRING))) AS type_concept_ids,
    concat_ws(' | ', array_sort(collect_list(co.concept_name)))      AS type_names,
    e.n_blocks
FROM exploded e
LEFT JOIN concept co ON co.concept_id = e.type_id
GROUP BY e.real_types, e.n_blocks
ORDER BY e.n_blocks DESC""", "Needs the OMOP concept table for names.")
    if len(overrides) >= 2:
        compat = "\n  AND ".join(f"(a.{c:<{w}} IS NULL OR b.{c:<{w}} IS NULL OR a.{c:<{w}} = b.{c})" for c in ov)
        q("Crossed unknowns (rule 3): compatible pairs that both survive", f"""
WITH absorbed AS (SELECT DISTINCT absorbed_group_id FROM {A}),
survivors AS (
    SELECT g.* FROM {G} g LEFT JOIN absorbed x ON g.group_id = x.absorbed_group_id
    WHERE x.absorbed_group_id IS NULL
)
SELECT
    count(*) AS crossed_pairs_both_survive,
    sum(CASE WHEN size(array_intersect(a.site_set, b.site_set)) = 0 THEN 1 ELSE 0 END) AS from_disjoint_sites
FROM survivors a JOIN survivors b
    ON  {(chr(10) + '    AND ').join(eq(c) for c in nonover)}
    AND a.group_id < b.group_id
WHERE {compat}""",
          "Pairs of surviving groups that never conflict on a real value, but where neither fills in everything\n"
          "the other is missing (e.g. one has X but not Y, the other Y but not X). If this is large, rule 3 is\n"
          "leaving many cross-site duplicates in.")

    if dt_matched:
        q("Date-only rows next to timed rows", f"""
WITH blocks AS (
    SELECT
        max(CASE WHEN datetime_norm IS NULL THEN 1 ELSE 0 END) AS has_date_only,
        max(CASE WHEN datetime_norm IS NOT NULL THEN 1 ELSE 0 END) AS has_timed,
        size(array_distinct(flatten(collect_list(site_set)))) AS n_sites
    FROM {G}
    GROUP BY person_id, {concept}, {date}
)
SELECT
    sum(CASE WHEN n_sites >= 2 THEN 1 ELSE 0 END) AS blocks_reported_by_2plus_sites,
    sum(CASE WHEN n_sites >= 2 AND has_date_only = 1 AND has_timed = 1 THEN 1 ELSE 0 END) AS blocks_mixing_date_only_and_timed
FROM blocks""",
          f"Same person + concept + date, reported by 2+ sites, where one site sent no datetime and another did.\n"
          "These never merge under the current rules.")
        other = [c for c in key if c not in ("person_id", concept, date, "datetime_norm")]
        join_other = "".join(f"\n        AND a.{c} <=> b.{c}" for c in other)
        q("Cross-site hour offsets (timezone check)", f"""
WITH s AS (
    SELECT * FROM {M}
    WHERE datetime_norm IS NOT NULL
      AND pmod(hash(person_id), 100) < 100   -- sample percentage of persons
),
pairs AS (
    SELECT a.site AS site_a, b.site AS site_b,
        CAST((unix_timestamp(b.datetime_norm) - unix_timestamp(a.datetime_norm)) / 3600 AS INT) AS offset_hours
    FROM s a JOIN s b
        ON  a.person_id = b.person_id
        AND a.{concept} = b.{concept}
        AND minute(a.datetime_norm) = minute(b.datetime_norm){join_other}
    WHERE (a.site < b.site OR (a.site = b.site AND a.{pk} < b.{pk}))
      AND abs(unix_timestamp(b.datetime_norm) - unix_timestamp(a.datetime_norm)) <= 14 * 3600
)
SELECT site_a, site_b, (site_a = site_b) AS same_site, offset_hours, count(*) AS n_pairs
FROM pairs
GROUP BY site_a, site_b, offset_hours
ORDER BY site_a, site_b, n_pairs DESC""",
          "Rows that match on every field except the hour (same minute-of-hour, 0-14 hours apart; the date may differ),\n"
          "by site pair and signed offset (site_b time minus site_a time). Genuine repeats form a low background\n"
          "spread over many offsets (same_site = true shows it). A site pair with a big spike at ONE offset points to a\n"
          "site-level timezone shift; the fix is to shift that site's times before dedup, not to loosen the match.\n"
          "offset 0 is what the current rule already catches. Lower the sample percentage on the full table.")
        q("Midnight placeholders", f"""
SELECT
    data_partner_id AS site,
    count(*) AS n_rows,
    round(100.0 * sum(CASE WHEN {dt_col} IS NULL THEN 1 ELSE 0 END) / count(*), 2) AS pct_null_datetime,
    round(100.0 * sum(CASE WHEN date_format({dt_col}, 'HH:mm:ss.SSS') = '00:00:00.000' THEN 1 ELSE 0 END) / count(*), 3) AS pct_exact_midnight,
    round(100.0 * sum(CASE WHEN date_format({dt_col}, 'HH:mm') = '00:01' THEN 1 ELSE 0 END) / count(*), 3) AS pct_0001
FROM {table}
GROUP BY data_partner_id
ORDER BY pct_exact_midnight DESC""",
          "By site: share of rows with no datetime, at exactly 00:00:00.000, and at 00:01. If times were real,\n"
          "00:00 and 00:01 would be about equally common; a much larger midnight share means that site stores\n"
          "date-only values as midnight, which currently count as real times.")
        q("Sub-minute data merged by minute truncation", f"""
WITH by_site AS (
    SELECT
        CAST(data_partner_id AS STRING) AS site,
        count({dt_col}) AS n_with_datetime,
        sum(CASE WHEN date_format({dt_col}, 'ss.SSS') <> '00.000' THEN 1 ELSE 0 END) AS n_subminute
    FROM {table}
    GROUP BY data_partner_id
),
collisions AS (
    SELECT site, count(*) AS collision_groups, sum(n_rows) AS collision_rows
    FROM (
        SELECT site, count(*) AS n_rows
        FROM {M}
        WHERE datetime_norm IS NOT NULL
        GROUP BY site, {", ".join(key)}
        HAVING count(DISTINCT raw_datetime) > 1
    )
    GROUP BY site
)
SELECT
    b.site, b.n_with_datetime,
    round(100.0 * b.n_subminute / nullif(b.n_with_datetime, 0), 2) AS pct_subminute,
    coalesce(c.collision_groups, 0) AS same_site_collision_groups,
    coalesce(c.collision_rows, 0)   AS same_site_collision_rows
FROM by_site b LEFT JOIN collisions c ON b.site = c.site
ORDER BY pct_subminute DESC""",
          "By site: share of datetimes with nonzero seconds, and rule-1 groups where ONE site contributed two or\n"
          "more distinct raw timestamps in the same minute. Those are probably distinct readings that the minute\n"
          "truncation collapses.")
    else:
        q("Same-day repeats collapsed because datetime is not matched", f"""
WITH per_site AS (
    SELECT site, count(*) AS n_rows
    FROM {M}
    GROUP BY site, {", ".join(key)}
    HAVING count(DISTINCT date_trunc('MINUTE', raw_datetime)) > 1
)
SELECT site, count(*) AS groups_with_distinct_times, sum(n_rows) AS rows_in_those_groups
FROM per_site
GROUP BY site
ORDER BY groups_with_distinct_times DESC""",
          f"{dt_col} is not matched, so one site's rows on the same day with different times collapse into one.\n"
          "Counts rule-1 groups where ONE site sent two or more rows at different times (to the minute): probably the\n"
          "same thing genuinely recorded more than once that day. Sites that send no times show nothing here.")

    if has_value_num:
        other = [c for c in key if c != "value_as_number"]
        q("Float precision in value_as_number", f"""
WITH k AS (
    SELECT {concept}, count(*) AS groups_exact
    FROM (SELECT DISTINCT {", ".join(key)} FROM {M})
    GROUP BY {concept}
),
k6 AS (
    SELECT {concept}, count(*) AS groups_round6
    FROM (SELECT DISTINCT {", ".join(other)}, round(value_as_number, 6) AS v FROM {M})
    GROUP BY {concept}
),
k3 AS (
    SELECT {concept}, count(*) AS groups_round3
    FROM (SELECT DISTINCT {", ".join(other)}, round(value_as_number, 3) AS v FROM {M})
    GROUP BY {concept}
),
per_concept AS (
    SELECT k.{concept}, k.groups_exact,
        k.groups_exact - k6.groups_round6 AS merges_round6,
        k.groups_exact - k3.groups_round3 AS merges_round3
    FROM k JOIN k6 USING ({concept}) JOIN k3 USING ({concept})
)
SELECT * FROM (
    SELECT NULL AS {concept}, sum(groups_exact) AS groups_exact,
        sum(merges_round6) AS merges_round6, sum(merges_round3) AS merges_round3
    FROM per_concept
    UNION ALL
    SELECT * FROM (SELECT * FROM per_concept WHERE merges_round3 > 0 ORDER BY merges_round3 DESC LIMIT 25)
)
ORDER BY {concept} NULLS FIRST""",
          "Rule-1 group counts with exact values vs values rounded to 6 and 3 decimals (totals first, then the top\n"
          "concepts). Merges at 6 decimals are almost certainly float noise.")
        join_other = "\n        AND ".join(eq(c) for c in other)
        q("Rounding differences in value_as_number across sites", f"""
WITH digits AS (
    SELECT *, regexp_replace(CAST(try_cast(value_as_number AS DECIMAL(38, 10)) AS STRING), '0+$', '') AS v_str
    FROM {G}
    WHERE value_as_number IS NOT NULL AND value_as_number <> 0
      AND try_cast(value_as_number AS DECIMAL(38, 10)) IS NOT NULL
),
precision AS (
    SELECT *,
        CASE WHEN length(regexp_extract(v_str, '\\\\.(\\\\d*)$', 1)) > 0
             THEN length(regexp_extract(v_str, '\\\\.(\\\\d*)$', 1))
             ELSE -(length(regexp_extract(v_str, '^-?(\\\\d+)\\\\.', 1))
                    - length(regexp_replace(regexp_extract(v_str, '^-?(\\\\d+)\\\\.', 1), '0+$', '')))
        END AS places
    FROM digits
),
pairs AS (
    SELECT
        CASE WHEN a.places < b.places THEN a.value_as_number ELSE b.value_as_number END AS coarse_value,
        CASE WHEN a.places < b.places THEN b.value_as_number ELSE a.value_as_number END AS fine_value,
        CASE WHEN a.places < b.places THEN a.site_set ELSE b.site_set END AS coarse_site_set,
        CASE WHEN a.places < b.places THEN b.site_set ELSE a.site_set END AS fine_site_set,
        least(a.places, b.places) AS coarse_places,
        (a.places = b.places) AS same_precision
    FROM precision a JOIN precision b
        ON  {join_other}
    WHERE a.group_id < b.group_id
      AND size(array_intersect(a.site_set, b.site_set)) = 0
),
flagged AS (
    SELECT *,
        (NOT same_precision AND abs(sign(fine_value) * floor(abs(fine_value) * power(10, coarse_places) + 0.5 + 1e-9)
              / power(10, coarse_places) - coarse_value) <= 1e-9 * greatest(1, abs(coarse_value))) AS round_match,
        (NOT same_precision AND abs(sign(fine_value) * floor(abs(fine_value) * power(10, coarse_places) + 1e-9)
              / power(10, coarse_places) - coarse_value) <= 1e-9 * greatest(1, abs(coarse_value))) AS trunc_match
    FROM pairs
)
SELECT
    CASE WHEN grouping(coarse_site_set) = 1 THEN 'ALL' ELSE concat_ws(',', sort_array(coarse_site_set)) END AS coarse_sites,
    CASE WHEN grouping(fine_site_set) = 1 THEN 'ALL' ELSE concat_ws(',', sort_array(fine_site_set)) END   AS fine_sites,
    coarse_places,
    count(*)                                                         AS pairs_differing_only_on_value,
    sum(CASE WHEN round_match THEN 1 ELSE 0 END)                     AS matches_by_rounding,
    sum(CASE WHEN trunc_match AND NOT round_match THEN 1 ELSE 0 END) AS matches_by_truncation_only
FROM flagged
GROUP BY GROUPING SETS ((coarse_site_set, fine_site_set, coarse_places), ())
ORDER BY coarse_site_set IS NOT NULL, matches_by_rounding + matches_by_truncation_only DESC""",
          "Cross-site rule-1 groups that match on everything EXCEPT value_as_number: does the more precise value,\n"
          "rounded to the coarser value's precision, equal the coarser value (e.g. 5.14 vs 5.1)? Those are probably\n"
          "the same record stored at different precision; they are NOT merged today. The first row (sites = ALL) is\n"
          "the total. Precision (places): 5.14 -> 2, 5.1 -> 1, 1234 -> 0, 1200 -> -2. Trailing zeros are ambiguous\n"
          "(1200 may be exact), so coarse_places <= 0 is weaker evidence. Truncation (5.19 -> 5.1) is counted separately.\n"
          "Pairs with the same precision are genuinely different values.")

    norm_args = ",\n        ".join(n_.split(" AS ")[0] for n_ in norm)
    q("Within-site duplicates: single-site vs multi-site patients", f"""
WITH pts_in_multiple_sites AS (
    SELECT person_id FROM {table} GROUP BY person_id HAVING count(DISTINCT data_partner_id) >= 2
),
tagged AS (
    SELECT {a}.*, (pts.person_id IS NOT NULL) AS multi_site
    FROM {table} {a} LEFT JOIN pts_in_multiple_sites pts ON {a}.person_id = pts.person_id
),
within_site AS (
    SELECT multi_site, count(*) AS n_rows
    FROM tagged {a}
    GROUP BY {a}.multi_site, {a}.data_partner_id, {a}.person_id, {a}.{concept}, {a}.{date},
        {norm_args}
)
SELECT multi_site,
    sum(n_rows) AS rows_total,
    sum(n_rows) - count(*) AS within_site_duplicate_rows,
    round(100.0 * (sum(n_rows) - count(*)) / sum(n_rows), 3) AS pct_within_site_duplicates
FROM within_site
GROUP BY multi_site""",
      "Rows that are exact rule-1 duplicates WITHIN one site. Single-site patients are skipped by the dedup\n"
      "script, so their within-site duplicates stay; multi-site patients' are collapsed. Large single-site counts\n"
      "mean the two groups are treated differently.")
    return "".join(parts)




# ---------------------------------------------------------------- writing

STAMP = re.compile(r"^-- (Last Modified|Generated) +: .*$", re.M)


def write_if_changed(path, text):
    """Write text to path unless only the Last Modified / Generated stamp would change. Returns True if written."""
    if os.path.exists(path):
        old = open(path, encoding="utf-8").read()
        if STAMP.sub("", old) == STAMP.sub("", text):
            return False
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)
    return True


def main(argv=None):
    ap = argparse.ArgumentParser(description="Generate OMOP dedup scripts and diagnostics from the spec spreadsheet.")
    ap.add_argument("spec", help="the spec spreadsheet, downloaded as .xlsx")
    ap.add_argument("--out", default=".", help="repo folder to write into (default: current folder)")
    ap.add_argument("--date", help="date for Last Modified, e.g. 12/11/26 (default: today)")
    ap.add_argument("--tables", nargs="*", default=list(TABLE_INFO), help="tables to generate (default: all)")
    args = ap.parse_args(argv)
    today = datetime.date.today()
    modified = args.date or f"{today.month}/{today.day}/{today:%y}"
    try:
        configs = load_spec(args.spec, args.tables, modified)
    except SpecError as e:
        print(e, file=sys.stderr)
        return 1
    for table, cfg in configs.items():
        script = os.path.join(args.out, f"deduplicate_{table}.sql")
        diag = os.path.join(args.out, "diagnostics", f"{table}_diagnostics.sql")
        for path, text in ((script, build_script(table, cfg)), (diag, build_diagnostics(table, cfg))):
            print(("wrote     " if write_if_changed(path, text) else "unchanged ") + os.path.relpath(path, args.out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
