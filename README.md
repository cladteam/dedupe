# OMOP multi-site deduplication

Code to deduplicate an OMOP CDM 5.3.1 instance that pools data from many sites. Each row carries the `data_partner_id` of the site that sent it, and patients seen at more than one site already share a `person_id`. When the same record reaches the pooled data through more than one site, these scripts collapse the copies into one row and record which sites contributed it. A duplicate here means **the same source record arriving through more than one site**, not the same clinical event recorded independently at two sites. 

## What's in the repository

| Path | What it is |
| --- | --- |
| `deduplicate_condition_occurrence.sql`<br>`deduplicate_procedure_occurrence.sql`<br>`deduplicate_drug_exposure.sql`<br>`deduplicate_measurement.sql`<br>`deduplicate_observation.sql`<br>`deduplicate_device_exposure.sql` | Dedup scripts for the clinical event tables (Spark SQL, Databricks). Generated from the spec. |
| `diagnostics/<table>_diagnostics.sql` | Read-only queries that measure what each matching choice gains or gives up on real data. Generated from the spec. |
| `generator/` | `generate_dedup.py`, which writes the scripts and diagnostics from the spec spreadsheet, and its README. |
| `deduplicate_visit_occurrence_1_mundane.py`<br>`deduplication_visit_occurrence_2_macrovisit.sql`<br>`Documentation/visit.md` | Visit deduplication (Palantir Foundry). Built separately, with its own approach; see [Visit occurrence deduplication](#visit-occurrence-deduplication). |

## Clinical-table dedup scripts

### Assumptions

- The table holds data from multiple sites, each identified by `data_partner_id`.
- Patients seen at more than one site are already assigned the same `person_id`.
- The table's primary key (for example `measurement_id`) is unique across the whole table, not just within a site.

### How a row is matched

Only patients with rows from two or more sites in the table are deduplicated. Everyone else's rows pass through untouched.

Matching happens in two steps:

1. **Exact matching.** Rows that agree on every match column for that table collapse into one group. Where the spec says so, 0 and NULL (or blank text and NULL) count as the same value. Text is trimmed before comparing.
2. **Overrides.** For columns marked overridable, a group whose value is unknown is absorbed by an otherwise identical group that has a real value. The real-value group survives and is credited with both groups' sites. If the unknown group matches several real values, its sites are credited to all of them. 

The match columns differ by table. The header of each script lists its exact rules. 

### Output

Each script returns the full table, with the same columns plus `contributing_sites`, a sorted, comma-separated list of the sites that reported the row:

- **Surviving row.** For each duplicate group, the surviving row is (arbitrarily) the one with the lowest primary key. Its other columns (end dates, visit, provider, source values) are that row's values as stored.
- **Non-duplicated rows of multi-site patients.** These come through with a single site in `contributing_sites`.
- **Single-site patients' rows.** These pass through untouched, with their own site in `contributing_sites`.

Each script is one query built from CTEs. On very large tables, materialize `exact_groups` (and the steps after it) as intermediate tables.

## Changing the rules

The rules live in the spec spreadsheet, "OMOP dedup spec: all domains". It has one column per table, so a decision can be compared across domains. Don't edit the SQL by hand. Change the spreadsheet, download it as .xlsx, and regenerate:

```
python generator/generate_dedup.py "path/to/spec.xlsx" --out .
```

The generator checks every cell, refuses options it doesn't implement yet, and only rewrites files whose SQL changed. See [`generator/README.md`](generator/README.md).

## Diagnostics

The files in `diagnostics/` are gut checks; they should be run on real data. Each query reports how much a matching choice matters, so the choice can be confirmed or revisited. Each table's file includes only the checks that apply to it. Across the tables, they cover:

- How much the overrides do, and which sites send the rows they absorb.
- Which match columns most often keep rows from different sites apart, including the most common conflicting type concepts.
- Crossed unknowns that both survive.
- For tables matched on datetime:
  - Date-only rows next to timed rows.
  - Cross-site hour offsets (a timezone check).
  - Midnight placeholders.
  - Distinct readings merged by minute truncation.
- For tables matched on date only: same-day repeats that get merged.
- For tables with `value_as_number`:
  - Float precision.
  - Rounding differences between sites (5.14 vs 5.1).
- Within-site duplicates for single-site vs multi-site patients.

Run the SETUP block of a file first, then any numbered query. The setup objects are temp views. On large tables, change them to tables so they are computed once.

## AI Transparency

These scripts were written with the assistance of Claude. Thorough, human-led unit tests will be completed and documented before these scripts are used in a production capacity.

During development, every script was run by Claude in local Spark against synthetic edge cases derived from the spec (198 cases across the six tables). Those cases cover exact matches, 0/NULL handling, each override, crossed and ambiguous unknowns, override chains, datetime handling, text trimming and pass-through of single-site patients. They're a starting point for the formal unit tests and are not yet in this repository.

## Known limitations

- **Timezone shifts.** The same record sent with times in different timezones is not merged where datetimes are matched. The timezone diagnostic shows whether a site needs its times corrected before dedup.
- **Midnight times.** 00:00 is treated as a real time, not as a date-only placeholder.
- **Exact values.** `value_as_number` must match exactly. Rounding differences between sites are measured, not merged.
- **Concept hierarchy.** Rows at different levels of a concept hierarchy (an ingredient vs a clinical drug) never match.
- **Single-site patients.** Their within-site duplicates are not collapsed.
- **Surviving row.** The choice of survivor is arbitrary (lowest ID).
- **Visit references.** Clinical rows' `visit_occurrence_id` values are not remapped to deduplicated visits.

## Visit occurrence deduplication

The visit scripts were built separately from the clinical-table scripts. They are written as Palantir Foundry Code Workbook transforms: `@transform_pandas` functions wired to Foundry dataset IDs. They will not run as-is on Databricks, and they are not generated from the spec. `Documentation/visit.md` describes them in more detail.