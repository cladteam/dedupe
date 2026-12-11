-- ============================================================
-- Author         : Emily Pfaff
-- Date Created   : 12/11/26
-- Last Modified  : 12/11/26
-- OMOP Version   : 5.3.1
-- OMOP Table     : observation
-- ============================================================
-- Prerequisites / Assumptions:
--   - The table contains data from multiple sites, and each site is identified by a number (data_partner_id) stored in the table
--   - Participants who are the same across multiple sites are already assigned the same person_id
--   - observation_id is unique across the whole table, not just within a site
-- ============================================================
-- Duplicate rules:
--   1. Rows are exact duplicates if they match on person_id, observation_concept_id, observation_date,
--      observation_type_concept_id, qualifier_concept_id, value_as_number, value_as_string, value_as_concept_id, and
--      unit_concept_id. NULLs match NULLs on every field.
--      observation_datetime is not matched: rows on the same observation_date match whatever their times.
--      observation_concept_id must match exactly: rows at different levels of a concept hierarchy are never treated
--      as duplicates.
--      For observation_type_concept_id, qualifier_concept_id, value_as_concept_id, and unit_concept_id, 0 and NULL
--      are treated as the same value.
--      For value_as_string, empty or whitespace-only text and NULL are treated as the same value (text such as '0' is
--      a real value).
--      Text (value_as_string) is trimmed before matching; case is NOT changed.
--   2. A row is also a duplicate (and is absorbed) if it differs from another row ONLY on observation_type_concept_id
--      and unit_concept_id, and every field where they differ is unknown in this row and a real value in the other
--      row. The row with the real value(s) survives, and the absorbed row's sites are added to its
--      contributing_sites. If an absorbed row could match more than one surviving row, its sites are credited to all
--      of them. Chains resolve to the most complete row.
--   3. Rows that each have a real value where the other is unknown (e.g. X/unknown vs unknown/Y) do not absorb each
--      other and both survive.
--      qualifier_concept_id, value_as_string, and value_as_concept_id have no override: an unknown value does NOT
--      merge with a real one; both rows survive.
-- ============================================================
--This may not be efficient to run as CTEs. If so, this can be broken up into multiple stages where each step
--produces an intermediate table to feed into the next step. exact_groups is the natural table to materialize,
--since the absorption self-join reads it twice.

--AI Transparency Statement: These scripts were written with the assistance of Claude. Thorough, human-led unit tests
--will be completed and documented before these scripts are used in a production capacity.

--Find patients whose data is being sourced from multiple data partners
with pts_in_multiple_sites as (
	SELECT person_id
	FROM observation
	GROUP BY person_id
	HAVING count(distinct data_partner_id) >= 2
),

--grab all observation rows for those patients only
--normalize type, qualifier, value_concept, and unit so that 0 and NULL are both NULL; trim text, and normalize value_string so that blank text and NULL are both NULL
all_obs as (
	SELECT o.*,
		NULLIF(o.observation_type_concept_id, 0) AS type_norm,
		NULLIF(o.qualifier_concept_id, 0) AS qualifier_norm,
		NULLIF(trim(o.value_as_string), '') AS value_string_norm,
		NULLIF(o.value_as_concept_id, 0) AS value_concept_norm,
		NULLIF(o.unit_concept_id, 0) AS unit_norm
	FROM observation o JOIN pts_in_multiple_sites pts ON o.person_id = pts.person_id
),

--collapse exact duplicates (rule 1), keeping the set of contributing sites for each group
--we arbitrarily select the min observation_id to represent each group
exact_groups as (
    SELECT
        person_id, observation_concept_id, observation_date, type_norm, qualifier_norm, value_as_number,
        value_string_norm, value_concept_norm, unit_norm,
        collect_set(CAST(data_partner_id AS STRING)) AS site_set,
        MIN(observation_id) AS group_id
    FROM all_obs
    GROUP BY
        person_id, observation_concept_id, observation_date, type_norm, qualifier_norm, value_as_number,
        value_string_norm, value_concept_norm, unit_norm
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
    FROM (SELECT * FROM exact_groups WHERE type_norm IS NULL OR unit_norm IS NULL) d
    JOIN (SELECT * FROM exact_groups WHERE type_norm IS NOT NULL OR unit_norm IS NOT NULL) w
        ON  d.person_id = w.person_id
        AND d.observation_concept_id = w.observation_concept_id
        AND d.observation_date = w.observation_date
        AND d.qualifier_norm <=> w.qualifier_norm
        AND d.value_as_number <=> w.value_as_number
        AND d.value_string_norm <=> w.value_string_norm
        AND d.value_concept_norm <=> w.value_concept_norm
    --every field that is known in d must match w...
    WHERE (d.type_norm IS NULL OR d.type_norm = w.type_norm)
      AND (d.unit_norm IS NULL OR d.unit_norm = w.unit_norm)
    --...and w must fill in at least one field that is unknown in d
      AND (   (d.type_norm IS NULL AND w.type_norm IS NOT NULL)
           OR (d.unit_norm IS NULL AND w.unit_norm IS NOT NULL))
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
        g.group_id AS surviving_observation_id,
        concat_ws(',', sort_array(array_distinct(
            concat(g.site_set, coalesce(s.absorbed_site_set, CAST(array() AS ARRAY<STRING>)))
        ))) AS contributing_sites
    FROM exact_groups g
    LEFT JOIN absorbed_groups x ON g.group_id = x.absorbed_group_id
    LEFT JOIN absorbed_sites s ON g.group_id = s.surviving_group_id
    WHERE x.absorbed_group_id IS NULL
),

--grab the full surviving rows back from observation
deduped_rows as (
    SELECT o.*, g.contributing_sites
    FROM observation o JOIN dedup_groups g
        ON o.observation_id = g.surviving_observation_id
),

--grab the rows that werent duped in the first place
untouched_rows as (
	SELECT
        o.*, CAST(o.data_partner_id AS STRING) AS contributing_sites
    FROM observation o
    LEFT JOIN pts_in_multiple_sites pts ON o.person_id = pts.person_id
    WHERE pts.person_id IS NULL
)

--union all rows back together, making the full observation table
SELECT * FROM deduped_rows
UNION ALL
SELECT * FROM untouched_rows
