-- ============================================================
-- Author         : Emily Pfaff
-- Date Created   : 9/21/26
-- Last Modified  : 12/11/26
-- OMOP Version   : 5.3.1
-- OMOP Table     : condition_occurrence
-- ============================================================
-- Prerequisites / Assumptions:
--   - The table contains data from multiple sites, and each site is identified by a number (data_partner_id) stored in the table
--   - Participants who are the same across multiple sites are already assigned the same person_id
--   - condition_occurrence_id is unique across the whole table, not just within a site
-- ============================================================
-- Duplicate rules:
--   1. Rows are exact duplicates if they match on person_id, condition_concept_id, condition_start_date,
--      condition_type_concept_id, and condition_status_concept_id. NULLs match NULLs on every field.
--      condition_start_datetime is not matched: rows on the same condition_start_date match whatever their times.
--      condition_concept_id must match exactly: rows at different levels of a concept hierarchy are never treated as
--      duplicates.
--      For condition_type_concept_id and condition_status_concept_id, 0 and NULL are treated as the same value.
--   2. A row is also a duplicate (and is absorbed) if it matches another row on every field except
--      condition_type_concept_id, and its condition_type_concept_id is unknown while the other row's is a real value.
--      The row with the real value survives, and the absorbed row's sites are added to its contributing_sites. If
--      there are several rows with different real values, the unknown row's sites are credited to all of them.
--      condition_status_concept_id has no override: an unknown value does NOT merge with a real one; both rows
--      survive.
-- ============================================================
--This may not be efficient to run as CTEs. If so, this can be broken up into multiple stages where each step
--produces an intermediate table to feed into the next step.

--AI Transparency Statement: These scripts were written with the assistance of Claude. Thorough, human-led unit tests
--will be completed and documented before these scripts are used in a production capacity.

--Find patients whose data is being sourced from multiple data partners
with pts_in_multiple_sites as (
	SELECT person_id
	FROM condition_occurrence
	GROUP BY person_id
	HAVING count(distinct data_partner_id) >= 2
),

--grab all condition_occurrence rows for those patients only
--normalize type and status so that 0 and NULL are both NULL
all_conds as (
	SELECT c.*,
		NULLIF(c.condition_type_concept_id, 0) AS type_norm,
		NULLIF(c.condition_status_concept_id, 0) AS status_norm
	FROM condition_occurrence c JOIN pts_in_multiple_sites pts ON c.person_id = pts.person_id
),

--collapse exact duplicates (rule 1), keeping the set of contributing sites for each group
--we arbitrarily select the min condition_occurrence_id to represent each group
exact_groups as (
    SELECT
        person_id, condition_concept_id, condition_start_date, type_norm, status_norm,
        collect_set(CAST(data_partner_id AS STRING)) AS site_set,
        MIN(condition_occurrence_id) AS group_id
    FROM all_conds
    GROUP BY
        person_id, condition_concept_id, condition_start_date, type_norm, status_norm
),

--apply the condition_type_concept_id override (rule 2)
--because condition_type_concept_id is the only field that can be overridden, a window over every other match field is enough;
--windows treat NULL = NULL in the partition, so nullable match fields compare correctly
override_resolution as (
    SELECT
        group_id, type_norm, site_set,
        MAX(CASE WHEN type_norm IS NOT NULL THEN 1 ELSE 0 END) OVER w AS has_real_value,
        --collect_list skips NULLs, so this only gathers sites from the unknown-value group (at most one per partition)
        flatten(collect_list(CASE WHEN type_norm IS NULL THEN site_set END) OVER w) AS unknown_value_sites
    FROM exact_groups
    WINDOW w AS (PARTITION BY
                 person_id, condition_concept_id, condition_start_date, status_norm)
),

--drop unknown-value groups that have a real-value counterpart, and credit their sites to the real-value groups
--note that this includes rows that were not themselves duplicated--it's just that the patient appears in more than one site
--those rows are identified by only having a single site in the "contributing_sites" column
dedup_groups as (
    SELECT
        group_id AS surviving_condition_occurrence_id,
        concat_ws(',', sort_array(array_distinct(
            CASE WHEN type_norm IS NOT NULL THEN concat(site_set, unknown_value_sites) ELSE site_set END
        ))) AS contributing_sites
    FROM override_resolution
    WHERE type_norm IS NOT NULL OR has_real_value = 0
),

--grab the full surviving rows back from condition_occurrence
deduped_rows as (
    SELECT c.*, g.contributing_sites
    FROM condition_occurrence c JOIN dedup_groups g
        ON c.condition_occurrence_id = g.surviving_condition_occurrence_id
),

--grab the rows that werent duped in the first place
untouched_rows as (
	SELECT
        c.*, CAST(c.data_partner_id AS STRING) AS contributing_sites
    FROM condition_occurrence c
    LEFT JOIN pts_in_multiple_sites pts ON c.person_id = pts.person_id
    WHERE pts.person_id IS NULL
)

--union all rows back together, making the full condition_occurrence table
SELECT * FROM deduped_rows
UNION ALL
SELECT * FROM untouched_rows
