-- ============================================================
-- Author         : Emily Pfaff
-- Date Created   : 10/29/26
-- Last Modified  : 10/29/26
-- OMOP Version   : 5.3.1
-- OMOP Table     : measurement
-- ============================================================
-- Prerequisites / Assumptions:
--   - The table contains data from multiple sites, and each site is identified by a number (data_partner_id) stored in the table
--   - Participants who are the same across multiple sites are already assigned the same person_id
--   - measurement_id is unique across the whole table, not just within a site
-- ============================================================
-- Duplicate rules:
--   1. Rows are exact duplicates if they match on person_id, measurement_date, measurement_concept_id,
--      measurement_datetime (truncated to the minute), operator_concept_id, value_as_number,
--      value_as_concept_id, and unit_concept_id. NULLs match NULLs on every field.
--      Seconds and milliseconds are ignored because most sites set them to 0.
--      Datetimes must otherwise match exactly. Because the source timezone is unknown, the same measurement
--      recorded in different timezones at different sites will NOT be caught; this is a deliberate choice
--      to avoid merging genuinely separate measurements.
--      Rows with no datetime (date only) only match other rows with no datetime on the same date; a date-only row
--      and a row with a datetime are never treated as duplicates.
--      For operator_concept_id, value_as_concept_id, and unit_concept_id, 0 and NULL are treated as the same value.
--   2. A row is also a duplicate (and is absorbed) if it matches another row on every field except
--      unit_concept_id, and its unit is unknown (0/NULL) while the other row's unit is a real value.
--      The row with the real unit survives, and the absorbed row's sites are added to its contributing_sites.
--      If there are several rows with different real units, the unknown-unit row's sites are credited to all of them.
-- ============================================================
--This may not be efficient to run as CTEs. If so, this can be broken up into multiple stages where each step
--produces an intermediate table to feed into the next step.

--AI Transparency Statement: These scripts were written with the assistance of Claude. Thorough, human-led unit tests
--will be completed and documented before these scripts are used in a production capacity.

--Find patients whose data is being sourced from multiple data partners
with pts_in_multiple_sites as (
	SELECT person_id
	FROM measurement
	GROUP BY person_id
	HAVING count(distinct data_partner_id) >= 2
),

--grab all measurement rows for those patients only
--truncate datetime to the minute, and normalize operator, value concept, and unit so that 0 and NULL are both NULL
all_meas as (
	SELECT m.*,
		date_trunc('MINUTE', m.measurement_datetime) AS datetime_norm,
		NULLIF(m.operator_concept_id, 0) AS operator_norm,
		NULLIF(m.value_as_concept_id, 0) AS value_concept_norm,
		NULLIF(m.unit_concept_id, 0) AS unit_norm
	FROM measurement m JOIN pts_in_multiple_sites p ON m.person_id = p.person_id
),

--collapse exact duplicates (rule 1), keeping the set of contributing sites for each group
--we arbitrarily select the min measurement_id to represent each group
exact_groups as (
    SELECT
        person_id, measurement_date, measurement_concept_id, datetime_norm, operator_norm,
        value_as_number, value_concept_norm, unit_norm,
        collect_set(CAST(data_partner_id AS STRING)) AS site_set,
        MIN(measurement_id) AS group_id
    FROM all_meas
    GROUP BY person_id, measurement_date, measurement_concept_id, datetime_norm, operator_norm,
        value_as_number, value_concept_norm, unit_norm
),

--apply the unit override (rule 2)
--because unit is the only field that can be overridden, a window over every other match field is enough;
--windows treat NULL = NULL in the partition, so nullable fields like value_as_number and datetime match correctly
unit_resolution as (
    SELECT
        group_id, unit_norm, site_set,
        MAX(CASE WHEN unit_norm IS NOT NULL THEN 1 ELSE 0 END) OVER w AS has_real_unit,
        --collect_list skips NULLs, so this only gathers sites from the unknown-unit group (at most one per partition)
        flatten(collect_list(CASE WHEN unit_norm IS NULL THEN site_set END) OVER w) AS unknown_unit_sites
    FROM exact_groups
    WINDOW w AS (PARTITION BY person_id, measurement_date, measurement_concept_id, datetime_norm,
                 operator_norm, value_as_number, value_concept_norm)
),

--drop unknown-unit groups that have a real-unit counterpart, and credit their sites to the real-unit groups
--note that this includes rows that were not themselves duplicated--it's just that the patient appears in more than one site
--those rows are identified by only having a single site in the "contributing_sites" column
dedup_groups as (
    SELECT
        group_id AS surviving_measurement_id,
        concat_ws(',', sort_array(array_distinct(
            CASE WHEN unit_norm IS NOT NULL THEN concat(site_set, unknown_unit_sites) ELSE site_set END
        ))) AS contributing_sites
    FROM unit_resolution
    WHERE unit_norm IS NOT NULL OR has_real_unit = 0
),

--grab the full surviving rows back from measurement
deduped_rows as (
    SELECT m.*, g.contributing_sites
    FROM measurement m JOIN dedup_groups g
        ON m.measurement_id = g.surviving_measurement_id
),

--grab the rows that werent duped in the first place
untouched_rows as (
	SELECT
        m.*, CAST(m.data_partner_id AS STRING) AS contributing_sites
    FROM measurement m
    LEFT JOIN pts_in_multiple_sites p ON m.person_id = p.person_id
    WHERE p.person_id IS NULL
)

--union all rows back together, making the full measurement table
SELECT * FROM deduped_rows
UNION ALL
SELECT * FROM untouched_rows
