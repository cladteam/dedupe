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
--   1. Rows are exact duplicates if they match on person_id, condition_start_date, condition_concept_id,
--      condition_type_concept_id, and condition_status_concept_id. For type and status, 0 and NULL
--      are treated as the same "unknown" value.
--   2. A row is also a duplicate (and is absorbed) if it differs from another row ONLY on type and/or status,
--      and every field where they differ is unknown (0/NULL) in this row and a real value in the other row.
--      The row with the real value(s) survives, and the absorbed row's sites are added to its contributing_sites.
--      If an absorbed row could match more than one surviving row (e.g. its type is unknown and two other rows
--      have different real types), its sites are credited to all of them.
--   3. Rows that each have a real value where the other is unknown (e.g. type=X/status=0 vs type=0/status=Y)
--      do not absorb each other and both survive.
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

--grab all condition rows for those patients only
--normalize type and status so that 0 and NULL are both NULL ("unknown")
get_all_conds as (
	SELECT m.*,
		NULLIF(m.condition_type_concept_id, 0) AS type_norm,
		NULLIF(m.condition_status_concept_id, 0) AS status_norm
	FROM condition_occurrence m JOIN pts_in_multiple_sites p ON m.person_id = p.person_id
),

--collapse exact duplicates (rule 1), keeping the set of contributing sites for each group
--we arbitrarily select the min condition_occurrence_id to represent each group
exact_groups as (
    SELECT
        person_id, condition_start_date, condition_concept_id, type_norm, status_norm,
        collect_set(CAST(data_partner_id AS STRING)) AS site_set,
        MIN(condition_occurrence_id) AS group_id
    FROM get_all_conds
    GROUP BY person_id, condition_start_date, condition_concept_id, type_norm, status_norm
),

--find groups that should be absorbed into another group (rule 2)
--this is a self-join, but only within the same person + start date + condition concept,
--so each block is tiny and this is nothing like a full cartesian product
--both sides are pre-filtered: only a group with at least one unknown field can be absorbed, and only a group
--with at least one known field can absorb. The absorbable side is usually a small fraction of the table,
--so Spark may be able to broadcast it instead of shuffling both sides.
absorptions as (
    SELECT
        d.group_id AS absorbed_group_id,
        w.group_id AS surviving_group_id,
        d.site_set AS absorbed_site_set
    FROM (SELECT * FROM exact_groups WHERE type_norm IS NULL OR status_norm IS NULL) d
    JOIN (SELECT * FROM exact_groups WHERE type_norm IS NOT NULL OR status_norm IS NOT NULL) w
        ON  d.person_id = w.person_id
        AND d.condition_start_date = w.condition_start_date
        AND d.condition_concept_id = w.condition_concept_id
    --every field that is known in d must match w...
    WHERE (d.type_norm IS NULL OR d.type_norm = w.type_norm)
      AND (d.status_norm IS NULL OR d.status_norm = w.status_norm)
    --...and w must fill in at least one field that is unknown in d
      AND (   (d.type_norm IS NULL AND w.type_norm IS NOT NULL)
           OR (d.status_norm IS NULL AND w.status_norm IS NOT NULL))
),

absorbed_groups as (
    SELECT DISTINCT absorbed_group_id FROM absorptions
),

--sites each surviving group picks up from the groups it absorbs
--(a group absorbed by a group that is itself absorbed is also matched directly to the final survivor,
--so chains like 0/0 -> X/0 -> X/Y are credited correctly)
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
        g.group_id AS surviving_condition_occurrence_id,
        concat_ws(',', sort_array(array_distinct(
            concat(g.site_set, coalesce(s.absorbed_site_set, CAST(array() AS ARRAY<STRING>)))
        ))) AS contributing_sites
    FROM exact_groups g
    LEFT JOIN absorbed_groups x ON g.group_id = x.absorbed_group_id
    LEFT JOIN absorbed_sites s ON g.group_id = s.surviving_group_id
    WHERE x.absorbed_group_id IS NULL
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
    LEFT JOIN pts_in_multiple_sites p ON c.person_id = p.person_id
    WHERE p.person_id IS NULL
)

--union all rows back together, making the full condition_occurrence table
SELECT * FROM deduped_rows
UNION ALL
SELECT * FROM untouched_rows