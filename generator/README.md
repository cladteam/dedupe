# Dedup script generator

`generate_dedup.py` writes every `deduplicate_<table>.sql` script in this repo, and its `diagnostics/<table>_diagnostics.sql` file, from the dedup spec spreadsheet ("OMOP dedup spec: all domains"). The spreadsheet is the source of truth: change a decision there, then regenerate, rather than editing the SQL by hand.

Tables covered: condition_occurrence, procedure_occurrence, drug_exposure, measurement, observation, device_exposure (OMOP CDM 5.3.1).

## Run it

1. Make the change in the spec Sheet, then download it as .xlsx.
2. From the repo folder:

   ```
   pip install openpyxl
   python generator/generate_dedup.py "path/to/OMOP dedup spec all domains.xlsx" --out .
   ```

3. Review the changes with `git diff` before committing.

Options:

- `--tables measurement drug_exposure` generates only those tables.
- `--date 12/11/26` sets the Last Modified date. The default is today.

A file is only rewritten when its SQL actually changes. A file that's unchanged apart from the date is left alone, so `git diff` shows only real changes.

## What it checks first

Every cell on the Match columns and Policies sheets is checked before anything is written. If anything is wrong, the generator lists every problem by sheet, row and table, then exits without writing any files. It checks for:

- A blank cell.
- An unrecognized setting.
- A "—" where the table has the column, or a setting where it doesn't.
- A required field that isn't set as required. The primary key and data_partner_id must be "Not matched"; person_id, the main concept and the start date must be "Exact".
- The Start datetime row disagreeing with the Start datetime precision policy.
- A missing row for any 5.3.1 column.
- An option the generator does not implement yet (see below).

## What it implements

Match column settings:

| Setting | SQL |
| --- | --- |
| Exact | Compared as stored. Text follows the text policy. |
| Exact; 0/blank = NULL | `NULLIF(x, 0)`. For text, blank or whitespace-only counts as NULL. |
| Override; 0/blank/NULL unknown | Normalized as above. An unknown value is absorbed by an otherwise identical row with a real value. |
| Override; NULL only unknown | Numbers: 0 is a real value. Text: blank still counts as unknown. Overridable. |
| Not matched | Ignored when matching. |

How overrides are built depends on how many fields can override:

- **None:** grouping only.
- **One:** a window.
- **Two or more:** a self-join limited to the fields that can't override.

Policies:

- **Start datetime precision:** Not matched, Minute, Hour or Day.
- **Text values:** Trim; case kept, Trim; ignore case, or Exact as stored.

Every other policy must be set to the option the scripts implement today:

- Which patients are deduplicated: Multi-site only
- Date-only rows next to rows with a time: Never merge
- Times of exactly 00:00: Real time
- Crossed unknowns: Both survive
- Unknown row matches several real rows: Credit all
- Extra concept IDs that count as unknown: None
- Surviving row: Lowest ID
- Fill survivor's NULL non-match columns: No
- Column-specific survivor rules: None
- Write normalized values back: No
- Output an ID crosswalk: No
- Remap visit/provider IDs: No
- Extra output columns: None

Choosing any other option stops the run with "not implemented in the generator yet". That option needs to be added to the generator first.

## Adding a table

Add an entry to `TABLE_INFO` (names, alias, CTE name, created date) and to `CDM_COLUMNS` (the table's 5.3.1 columns), and give the table a column on both spec sheets.
