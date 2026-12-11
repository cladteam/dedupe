-- ============================================================
-- Author         : Emily Pfaff
-- Generated      : 12/11/26
-- OMOP Version   : 5.3.1
-- OMOP Table     : device_exposure
-- Purpose        : Diagnostics for deduplicate_device_exposure.sql. Each query measures what one matching choice gains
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
CREATE OR REPLACE TEMP VIEW dx_dev_multi AS
WITH pts_in_multiple_sites AS (
    SELECT person_id FROM device_exposure
    GROUP BY person_id HAVING count(DISTINCT data_partner_id) >= 2
)
SELECT
    dv.device_exposure_id, dv.person_id, CAST(dv.data_partner_id AS STRING) AS site,
    dv.device_concept_id, dv.device_exposure_start_date, dv.device_exposure_start_datetime AS raw_datetime,
    NULLIF(dv.device_type_concept_id, 0) AS type_norm,
    dv.quantity AS quantity_norm,
    trim(dv.unique_device_id) AS udi_norm
FROM device_exposure dv JOIN pts_in_multiple_sites pts ON dv.person_id = pts.person_id;

--rule-1 groups, identical to exact_groups in the dedup script, plus a row count
CREATE OR REPLACE TEMP VIEW dx_dev_groups AS
SELECT
    person_id, device_concept_id, device_exposure_start_date, type_norm, quantity_norm, udi_norm,
    collect_set(site) AS site_set,
    MIN(device_exposure_id) AS group_id,
    count(*) AS n_rows
FROM dx_dev_multi
GROUP BY
    person_id, device_concept_id, device_exposure_start_date, type_norm, quantity_norm, udi_norm;

--absorption pairs (rule 2), exactly as in the dedup script, plus which fields each one fills in
--(with one overridable field the script uses a window; this pairwise form gives the same result)
CREATE OR REPLACE TEMP VIEW dx_dev_absorptions AS
SELECT
    d.group_id AS absorbed_group_id, w.group_id AS surviving_group_id,
    CASE WHEN d.type_norm     IS NULL AND w.type_norm     IS NOT NULL THEN 1 ELSE 0 END AS f_type_norm,
    CASE WHEN d.quantity_norm IS NULL AND w.quantity_norm IS NOT NULL THEN 1 ELSE 0 END AS f_quantity_norm
FROM dx_dev_groups d JOIN dx_dev_groups w
    ON  d.person_id = w.person_id
    AND d.device_concept_id = w.device_concept_id
    AND d.device_exposure_start_date = w.device_exposure_start_date
    AND d.udi_norm <=> w.udi_norm
WHERE (d.type_norm     IS NULL OR d.type_norm     = w.type_norm)
  AND (d.quantity_norm IS NULL OR d.quantity_norm = w.quantity_norm)
  AND (   (d.type_norm     IS NULL AND w.type_norm     IS NOT NULL)
       OR (d.quantity_norm IS NULL AND w.quantity_norm IS NOT NULL));


-- ############################################################
-- D1. Impact of the overrides (rule 2)
-- ############################################################
--groups_after_override is the number of multi-site rows the dedup script keeps.
--absorbed_adding_new_site is what justifies the overrides: absorbed groups whose site is NOT already among
--their survivors' sites. fills_<field> counts absorbed groups where the override filled in that field; one
--absorption can fill several, so these can sum to more than the total.
WITH absorbed AS (SELECT DISTINCT absorbed_group_id FROM dx_dev_absorptions),
--for each absorbed group: how many FINAL survivors it is credited to, their sites, and the fields filled in
credit AS (
    SELECT a.absorbed_group_id,
        count(*) AS n_final_survivors,
        flatten(collect_list(g.site_set)) AS survivor_sites,
        max(f_type_norm) AS f_type_norm, max(f_quantity_norm) AS f_quantity_norm
    FROM dx_dev_absorptions a
    JOIN dx_dev_groups g ON a.surviving_group_id = g.group_id
    LEFT JOIN absorbed x ON a.surviving_group_id = x.absorbed_group_id
    WHERE x.absorbed_group_id IS NULL
    GROUP BY a.absorbed_group_id
),
detail AS (
    SELECT c.*, size(array_except(g.site_set, c.survivor_sites)) > 0 AS adds_new_site
    FROM credit c JOIN dx_dev_groups g ON g.group_id = c.absorbed_group_id
)
SELECT
    (SELECT sum(n_rows) FROM dx_dev_groups)                          AS multisite_rows,
    (SELECT count(*) FROM dx_dev_groups)                             AS groups_after_rule1,
    count(*)                                               AS groups_absorbed_by_override,
    (SELECT count(*) FROM dx_dev_groups) - count(*)                  AS groups_after_override,
    sum(CASE WHEN n_final_survivors > 1 THEN 1 ELSE 0 END) AS absorbed_ambiguous,
    sum(CASE WHEN adds_new_site THEN 1 ELSE 0 END)         AS absorbed_adding_new_site,
    sum(f_type_norm) AS fills_type,
    sum(f_quantity_norm) AS fills_quantity
FROM detail;


-- ############################################################
-- D2. Which sites send the rows that overrides absorb
-- ############################################################
--
SELECT site, count(*) AS absorbed_groups_with_site
FROM (SELECT DISTINCT absorbed_group_id FROM dx_dev_absorptions) a
JOIN dx_dev_groups g ON g.group_id = a.absorbed_group_id
LATERAL VIEW explode(g.site_set) e AS site
GROUP BY site
ORDER BY absorbed_groups_with_site DESC;


-- ############################################################
-- D3. Which fields keep cross-site rows apart
-- ############################################################
--Blocks = person_id + device_concept_id + device_exposure_start_date: the rows that COULD be the same record, reported by 2+ sites.
--For each match field: how many of those blocks hold two or more different REAL values (unknowns are not
--counted). A field with a high count is what stops cross-site rows from merging. For the type concept,
--remember that each site's ETL assigns it, so a copied record can arrive with different types.
WITH blocks AS (
    SELECT
        size(array_distinct(flatten(collect_list(site_set)))) AS n_sites,
        size(collect_set(type_norm)) AS n_type_norm,
        size(collect_set(quantity_norm)) AS n_quantity_norm,
        size(collect_set(udi_norm)) AS n_udi_norm
    FROM dx_dev_groups
    GROUP BY person_id, device_concept_id, device_exposure_start_date
)
SELECT
    count(*) AS blocks_reported_by_2plus_sites,
    sum(CASE WHEN n_type_norm > 1 THEN 1 ELSE 0 END) AS conflicting_device_type_concept_id,
    sum(CASE WHEN n_quantity_norm > 1 THEN 1 ELSE 0 END) AS conflicting_quantity,
    sum(CASE WHEN n_udi_norm > 1 THEN 1 ELSE 0 END) AS conflicting_unique_device_id
FROM blocks
WHERE n_sites >= 2;


-- ############################################################
-- D4. Most common conflicting type combinations, with names
-- ############################################################
--Needs the OMOP concept table for names.
WITH blocks AS (
    SELECT
        array_sort(collect_set(type_norm)) AS real_types,
        array_distinct(flatten(collect_list(site_set))) AS sites
    FROM dx_dev_groups
    GROUP BY person_id, device_concept_id, device_exposure_start_date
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
ORDER BY e.n_blocks DESC;


-- ############################################################
-- D5. Crossed unknowns (rule 3): compatible pairs that both survive
-- ############################################################
--Pairs of surviving groups that never conflict on a real value, but where neither fills in everything
--the other is missing (e.g. one has X but not Y, the other Y but not X). If this is large, rule 3 is
--leaving many cross-site duplicates in.
WITH absorbed AS (SELECT DISTINCT absorbed_group_id FROM dx_dev_absorptions),
survivors AS (
    SELECT g.* FROM dx_dev_groups g LEFT JOIN absorbed x ON g.group_id = x.absorbed_group_id
    WHERE x.absorbed_group_id IS NULL
)
SELECT
    count(*) AS crossed_pairs_both_survive,
    sum(CASE WHEN size(array_intersect(a.site_set, b.site_set)) = 0 THEN 1 ELSE 0 END) AS from_disjoint_sites
FROM survivors a JOIN survivors b
    ON  a.person_id = b.person_id
    AND a.device_concept_id = b.device_concept_id
    AND a.device_exposure_start_date = b.device_exposure_start_date
    AND a.udi_norm <=> b.udi_norm
    AND a.group_id < b.group_id
WHERE (a.type_norm     IS NULL OR b.type_norm     IS NULL OR a.type_norm     = b.type_norm)
  AND (a.quantity_norm IS NULL OR b.quantity_norm IS NULL OR a.quantity_norm = b.quantity_norm);


-- ############################################################
-- D6. Same-day repeats collapsed because datetime is not matched
-- ############################################################
--device_exposure_start_datetime is not matched, so one site's rows on the same day with different times collapse into one.
--Counts rule-1 groups where ONE site sent two or more rows at different times (to the minute): probably the
--same thing genuinely recorded more than once that day. Sites that send no times show nothing here.
WITH per_site AS (
    SELECT site, count(*) AS n_rows
    FROM dx_dev_multi
    GROUP BY site, person_id, device_concept_id, device_exposure_start_date, type_norm, quantity_norm, udi_norm
    HAVING count(DISTINCT date_trunc('MINUTE', raw_datetime)) > 1
)
SELECT site, count(*) AS groups_with_distinct_times, sum(n_rows) AS rows_in_those_groups
FROM per_site
GROUP BY site
ORDER BY groups_with_distinct_times DESC;


-- ############################################################
-- D7. Within-site duplicates: single-site vs multi-site patients
-- ############################################################
--Rows that are exact rule-1 duplicates WITHIN one site. Single-site patients are skipped by the dedup
--script, so their within-site duplicates stay; multi-site patients' are collapsed. Large single-site counts
--mean the two groups are treated differently.
WITH pts_in_multiple_sites AS (
    SELECT person_id FROM device_exposure GROUP BY person_id HAVING count(DISTINCT data_partner_id) >= 2
),
tagged AS (
    SELECT dv.*, (pts.person_id IS NOT NULL) AS multi_site
    FROM device_exposure dv LEFT JOIN pts_in_multiple_sites pts ON dv.person_id = pts.person_id
),
within_site AS (
    SELECT multi_site, count(*) AS n_rows
    FROM tagged dv
    GROUP BY dv.multi_site, dv.data_partner_id, dv.person_id, dv.device_concept_id, dv.device_exposure_start_date,
        NULLIF(dv.device_type_concept_id, 0),
        dv.quantity,
        trim(dv.unique_device_id)
)
SELECT multi_site,
    sum(n_rows) AS rows_total,
    sum(n_rows) - count(*) AS within_site_duplicate_rows,
    round(100.0 * (sum(n_rows) - count(*)) / sum(n_rows), 3) AS pct_within_site_duplicates
FROM within_site
GROUP BY multi_site;
