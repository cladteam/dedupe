-- ============================================================
-- Author         : Emily Pfaff
-- Date Created   : 12/8/26
-- Last Modified  : 12/8/26
-- OMOP Version   : 5.3.1
-- OMOP Table     : procedure_occurrence
-- ============================================================
-- Prerequisites / Assumptions:
--   - The table contains data from multiple sites, and each site is identified by a number (data_partner_id) stored in the table
--   - Participants who are the same across multiple sites are already assigned the same person_id
--   - procedure_occurrence_id is unique across the whole table, not just within a site
-- ============================================================
-- Duplicate rules:
--   1. Rows are duplicates if they match on person_id, procedure_concept_id, procedure_date,
--      procedure_type_concept_id, modifier_concept_id, and quantity. NULLs match NULLs on every field.
--      For procedure_type_concept_id, modifier_concept_id, and quantity, 0 and NULL are treated as the same value.
--   2. procedure_datetime is ignored: the date alone is sufficient for procedures. This means the same procedure
--      done twice on one day, with the same type, modifier, and quantity, is collapsed into one row.
--   3. A row is also a duplicate (and is absorbed) if it matches another row on every field except
--      procedure_type_concept_id, and its type is unknown (0/NULL) while the other row's type is a real value.
--      The row with the real type survives, and the absorbed row's sites are added to its contributing_sites.
--      If there are several rows with different real types, the unknown-type row's sites are credited to all of them.
--      Modifier and quantity have no override: an unknown modifier or quantity does NOT merge with a real one.
-- ============================================================
--This may not be efficient to run as CTEs. If so, this can be broken up into multiple stages where each step
--produces an intermediate table to feed into the next step.

--AI Transparency Statement: These scripts were written with the assistance of Claude. Thorough, human-led unit tests
--will be completed and documented before these scripts are used in a production capacity.

--Find patients whose data is being sourced from multiple data partners
with pts_in_multiple_sites as (
	SELECT person_id
	FROM procedure_occurrence
	GROUP BY person_id
	HAVING count(distinct data_partner_id) >= 2
),

--grab all procedure rows for those patients only
--normalize type, modifier, and quantity so that 0 and NULL are both NULL
all_procs as (
	SELECT p.*,
		NULLIF(p.procedure_type_concept_id, 0) AS type_norm,
		NULLIF(p.modifier_concept_id, 0) AS modifier_norm,
		NULLIF(p.quantity, 0) AS quantity_norm
	FROM procedure_occurrence p JOIN pts_in_multiple_sites m ON p.person_id = m.person_id
),

--collapse exact duplicates (rules 1 and 2), keeping the set of contributing sites for each group
--we arbitrarily select the min procedure_occurrence_id to represent each group
exact_groups as (
    SELECT
        person_id, procedure_concept_id, procedure_date, type_norm, modifier_norm, quantity_norm,
        collect_set(CAST(data_partner_id AS STRING)) AS site_set,
        MIN(procedure_occurrence_id) AS group_id
    FROM all_procs
    GROUP BY person_id, procedure_concept_id, procedure_date, type_norm, modifier_norm, quantity_norm
),

--apply the type override (rule 3)
--because type is the only field that can be overridden, a window over every other match field is enough;
--no self-join is needed (same approach as the measurement script's unit override)
--windows treat NULL = NULL in the partition, so unknown modifier and quantity match each other correctly
type_resolution as (
    SELECT
        group_id, type_norm, site_set,
        MAX(CASE WHEN type_norm IS NOT NULL THEN 1 ELSE 0 END) OVER w AS has_real_type,
        --collect_list skips NULLs, so this only gathers sites from the unknown-type group (at most one per partition)
        flatten(collect_list(CASE WHEN type_norm IS NULL THEN site_set END) OVER w) AS unknown_type_sites
    FROM exact_groups
    WINDOW w AS (PARTITION BY person_id, procedure_concept_id, procedure_date, modifier_norm, quantity_norm)
),

--drop unknown-type groups that have a real-type counterpart, and credit their sites to the real-type groups
--note that this includes rows that were not themselves duplicated--it's just that the patient appears in more than one site
--those rows are identified by only having a single site in the "contributing_sites" column
dedup_groups as (
    SELECT
        group_id AS surviving_procedure_occurrence_id,
        concat_ws(',', sort_array(array_distinct(
            CASE WHEN type_norm IS NOT NULL THEN concat(site_set, unknown_type_sites) ELSE site_set END
        ))) AS contributing_sites
    FROM type_resolution
    WHERE type_norm IS NOT NULL OR has_real_type = 0
),

--grab the full surviving rows back from procedure_occurrence
deduped_rows as (
    SELECT p.*, g.contributing_sites
    FROM procedure_occurrence p JOIN dedup_groups g
        ON p.procedure_occurrence_id = g.surviving_procedure_occurrence_id
),

--grab the rows that werent duped in the first place
untouched_rows as (
	SELECT
        p.*, CAST(p.data_partner_id AS STRING) AS contributing_sites
    FROM procedure_occurrence p
    LEFT JOIN pts_in_multiple_sites m ON p.person_id = m.person_id
    WHERE m.person_id IS NULL
)

--union all rows back together, making the full procedure_occurrence table
SELECT * FROM deduped_rows
UNION ALL
SELECT * FROM untouched_rows
