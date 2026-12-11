-- ============================================================
-- Author         : Emily Pfaff
-- Date Created   : 12/8/26
-- Last Modified  : 12/11/26
-- OMOP Version   : 5.3.1
-- OMOP Table     : drug_exposure
-- ============================================================
-- Prerequisites / Assumptions:
--   - The table contains data from multiple sites, and each site is identified by a number (data_partner_id) stored in the table
--   - Participants who are the same across multiple sites are already assigned the same person_id
--   - drug_exposure_id is unique across the whole table, not just within a site
-- ============================================================
-- Duplicate rules:
--   1. Rows are exact duplicates if they match on person_id, drug_concept_id, drug_exposure_start_date,
--      drug_exposure_start_datetime (truncated to the minute), drug_type_concept_id, quantity, refills, days_supply,
--      sig, route_concept_id, stop_reason, and lot_number. NULLs match NULLs on every field.
--      Seconds and milliseconds are ignored. Datetimes must otherwise match exactly; the same record recorded in
--      different timezones at different sites will NOT be caught. Rows with no datetime (date only) only match other
--      rows with no datetime on the same date; a date-only row and a row with a datetime are never treated as
--      duplicates.
--      drug_concept_id must match exactly: rows at different levels of a concept hierarchy are never treated as
--      duplicates.
--      For drug_type_concept_id and route_concept_id, 0 and NULL are treated as the same value.
--      For sig, stop_reason, and lot_number, empty or whitespace-only text and NULL are treated as the same value
--      (text such as '0' is a real value).
--      For quantity, refills, and days_supply, only NULL means unknown: 0 is a real value.
--      Text (sig, stop_reason, and lot_number) is trimmed before matching; case is NOT changed.
--   2. A row is also a duplicate (and is absorbed) if it differs from another row ONLY on drug_type_concept_id,
--      quantity, refills, days_supply, sig, route_concept_id, stop_reason, and lot_number, and every field where they
--      differ is unknown in this row and a real value in the other row. The row with the real value(s) survives, and
--      the absorbed row's sites are added to its contributing_sites. If an absorbed row could match more than one
--      surviving row, its sites are credited to all of them. Chains resolve to the most complete row.
--   3. Rows that each have a real value where the other is unknown (e.g. X/unknown vs unknown/Y) do not absorb each
--      other and both survive.
-- ============================================================
--This may not be efficient to run as CTEs. If so, this can be broken up into multiple stages where each step
--produces an intermediate table to feed into the next step. exact_groups is the natural table to materialize,
--since the absorption self-join reads it twice.

--AI Transparency Statement: These scripts were written with the assistance of Claude. Thorough, human-led unit tests
--will be completed and documented before these scripts are used in a production capacity.

--Find patients whose data is being sourced from multiple data partners
with pts_in_multiple_sites as (
	SELECT person_id
	FROM drug_exposure
	GROUP BY person_id
	HAVING count(distinct data_partner_id) >= 2
),

--grab all drug_exposure rows for those patients only
--truncate datetime to the minute; normalize type and route so that 0 and NULL are both NULL; trim text, and normalize sig, stop, and lot so that blank text and NULL are both NULL
all_drugs as (
	SELECT d.*,
		date_trunc('MINUTE', d.drug_exposure_start_datetime) AS datetime_norm,
		NULLIF(d.drug_type_concept_id, 0) AS type_norm,
		d.quantity AS quantity_norm,
		d.refills AS refills_norm,
		d.days_supply AS days_norm,
		NULLIF(trim(d.sig), '') AS sig_norm,
		NULLIF(d.route_concept_id, 0) AS route_norm,
		NULLIF(trim(d.stop_reason), '') AS stop_norm,
		NULLIF(trim(d.lot_number), '') AS lot_norm
	FROM drug_exposure d JOIN pts_in_multiple_sites pts ON d.person_id = pts.person_id
),

--collapse exact duplicates (rule 1), keeping the set of contributing sites for each group
--we arbitrarily select the min drug_exposure_id to represent each group
exact_groups as (
    SELECT
        person_id, drug_concept_id, drug_exposure_start_date, datetime_norm, type_norm, quantity_norm,
        refills_norm, days_norm, sig_norm, route_norm, stop_norm, lot_norm,
        collect_set(CAST(data_partner_id AS STRING)) AS site_set,
        MIN(drug_exposure_id) AS group_id
    FROM all_drugs
    GROUP BY
        person_id, drug_concept_id, drug_exposure_start_date, datetime_norm, type_norm, quantity_norm,
        refills_norm, days_norm, sig_norm, route_norm, stop_norm, lot_norm
),

--find groups that should be absorbed into another group (rule 2)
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
    FROM (SELECT * FROM exact_groups WHERE type_norm IS NULL OR quantity_norm IS NULL OR refills_norm IS NULL OR days_norm IS NULL OR sig_norm IS NULL OR route_norm IS NULL OR stop_norm IS NULL OR lot_norm IS NULL) d
    JOIN (SELECT * FROM exact_groups WHERE type_norm IS NOT NULL OR quantity_norm IS NOT NULL OR refills_norm IS NOT NULL OR days_norm IS NOT NULL OR sig_norm IS NOT NULL OR route_norm IS NOT NULL OR stop_norm IS NOT NULL OR lot_norm IS NOT NULL) w
        ON  d.person_id = w.person_id
        AND d.drug_concept_id = w.drug_concept_id
        AND d.drug_exposure_start_date = w.drug_exposure_start_date
        AND d.datetime_norm <=> w.datetime_norm
    --every field that is known in d must match w...
    WHERE (d.type_norm     IS NULL OR d.type_norm     = w.type_norm)
      AND (d.quantity_norm IS NULL OR d.quantity_norm = w.quantity_norm)
      AND (d.refills_norm  IS NULL OR d.refills_norm  = w.refills_norm)
      AND (d.days_norm     IS NULL OR d.days_norm     = w.days_norm)
      AND (d.sig_norm      IS NULL OR d.sig_norm      = w.sig_norm)
      AND (d.route_norm    IS NULL OR d.route_norm    = w.route_norm)
      AND (d.stop_norm     IS NULL OR d.stop_norm     = w.stop_norm)
      AND (d.lot_norm      IS NULL OR d.lot_norm      = w.lot_norm)
    --...and w must fill in at least one field that is unknown in d
      AND (   (d.type_norm     IS NULL AND w.type_norm     IS NOT NULL)
           OR (d.quantity_norm IS NULL AND w.quantity_norm IS NOT NULL)
           OR (d.refills_norm  IS NULL AND w.refills_norm  IS NOT NULL)
           OR (d.days_norm     IS NULL AND w.days_norm     IS NOT NULL)
           OR (d.sig_norm      IS NULL AND w.sig_norm      IS NOT NULL)
           OR (d.route_norm    IS NULL AND w.route_norm    IS NOT NULL)
           OR (d.stop_norm     IS NULL AND w.stop_norm     IS NOT NULL)
           OR (d.lot_norm      IS NULL AND w.lot_norm      IS NOT NULL))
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
--note that this includes rows that were not themselves duplicated--it's just that the patient appears in more than one site
--those rows are identified by only having a single site in the "contributing_sites" column
dedup_groups as (
    SELECT
        g.group_id AS surviving_drug_exposure_id,
        concat_ws(',', sort_array(array_distinct(
            concat(g.site_set, coalesce(s.absorbed_site_set, CAST(array() AS ARRAY<STRING>)))
        ))) AS contributing_sites
    FROM exact_groups g
    LEFT JOIN absorbed_groups x ON g.group_id = x.absorbed_group_id
    LEFT JOIN absorbed_sites s ON g.group_id = s.surviving_group_id
    WHERE x.absorbed_group_id IS NULL
),

--grab the full surviving rows back from drug_exposure
deduped_rows as (
    SELECT d.*, g.contributing_sites
    FROM drug_exposure d JOIN dedup_groups g
        ON d.drug_exposure_id = g.surviving_drug_exposure_id
),

--grab the rows that werent duped in the first place
untouched_rows as (
	SELECT
        d.*, CAST(d.data_partner_id AS STRING) AS contributing_sites
    FROM drug_exposure d
    LEFT JOIN pts_in_multiple_sites pts ON d.person_id = pts.person_id
    WHERE pts.person_id IS NULL
)

--union all rows back together, making the full drug_exposure table
SELECT * FROM deduped_rows
UNION ALL
SELECT * FROM untouched_rows
