-- ============================================================
-- Author         : Emily Pfaff
-- Date Created   : 9/21/26
-- Last Modified  : 9/21/26
-- OMOP Version   : 5.3.1
-- OMOP Table     : condition_occurrence
-- ============================================================
-- Prerequisites / Assumptions:
--   - The table contains data from multiple sites, and each site is identified by a number (data_partner_id) stored in the table
--   - Participants who are the same across multiple sites are already assigned the same person_id
-- ============================================================
--This may not be efficient to run as CTEs. If so, this can be broken up into multiple stages where each step
--produces an intermediate table to feed into the next step. 

--Find patients whose data is being sourced from multiple data partners 
with pts_in_multiple_sites as (
	SELECT person_id, count(distinct data_partner_id) as pt_ct
	FROM condition_occurrence
	GROUP BY person_id
	HAVING count(distinct data_partner_id) >= 2
),

--grab all condition rows for those patients only
get_all_conds as (
	SELECT m.*
	FROM condition_occurrence m JOIN pts_in_multiple_sites p ON m.person_id = p.person_id
),

--aggregate all duplicated rows but retain where the duplicates came from in an array
--we arbitrarily select the min condition_occurrence_id to survive the de-duping, but we keep track of the original site sources
dedup_groups as (
    SELECT
        person_id, condition_start_date, condition_concept_id, condition_type_concept_id, condition_status_concept_id, COUNT(DISTINCT data_partner_id) AS num_sites,
        concat_ws(',', sort_array(collect_set(CAST(data_partner_id AS STRING)))) AS contributing_sites, MIN(condition_occurrence_id) AS surviving_condition_occurrence_id
    FROM get_all_conds
    GROUP BY person_id, condition_start_date, condition_concept_id, condition_type_concept_id, condition_status_concept_id
),

--grab the full surviving rows back from condition_occurrence 
--note that this includes rows that were not themselves duplicated--it's just that the patient appears in more than one site
--those rows are identified by only having a single site in the "contributing_sites" column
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

