-- ============================================================
-- Author         : Emily Pfaff
-- Date Created   : 12/7/26
-- OMOP Version   : 5.3.1
-- Purpose        : Diagnostics to run BEFORE committing to the dedup rules in
--                  deduplicate_measurement.sql and deduplicate_condition_occurrence.sql.
--                  Each query answers one open item from the handoff. Nothing here modifies data.
-- ============================================================
-- How to run:
--   - Run the SETUP block for a table first, then any of its numbered queries (each is a standalone cell).
--   - The setup objects are TEMP VIEWs for convenience. On billions of rows, change them to
--     CREATE OR REPLACE TABLE ... AS so they are computed once instead of on every query.
--   - Normalization matches the dedup scripts exactly (NULLIF(x, 0), date_trunc('MINUTE', ...)).
-- ============================================================


-- ############################################################
-- MEASUREMENT: SETUP
-- ############################################################

CREATE OR REPLACE TEMP VIEW dx_meas_multi AS
WITH pts_in_multiple_sites AS (
    SELECT person_id
    FROM measurement
    GROUP BY person_id
    HAVING count(DISTINCT data_partner_id) >= 2
)
SELECT
    m.measurement_id, m.person_id,
    CAST(m.data_partner_id AS STRING) AS site,
    m.measurement_date, m.measurement_concept_id, m.measurement_datetime,
    date_trunc('MINUTE', m.measurement_datetime) AS datetime_norm,
    NULLIF(m.operator_concept_id, 0) AS operator_norm,
    m.value_as_number,
    NULLIF(m.value_as_concept_id, 0) AS value_concept_norm,
    NULLIF(m.unit_concept_id, 0) AS unit_norm
FROM measurement m JOIN pts_in_multiple_sites p ON m.person_id = p.person_id;

--rule-1 groups, identical to exact_groups in the dedup script plus a row count
CREATE OR REPLACE TEMP VIEW dx_meas_groups AS
SELECT
    person_id, measurement_date, measurement_concept_id, datetime_norm, operator_norm,
    value_as_number, value_concept_norm, unit_norm,
    collect_set(site) AS site_set,
    count(*) AS n_rows
FROM dx_meas_multi
GROUP BY person_id, measurement_date, measurement_concept_id, datetime_norm, operator_norm,
    value_as_number, value_concept_norm, unit_norm;


-- ############################################################
-- M1. Impact of the unit override (rule 2)
-- ############################################################
--absorbed_adding_new_site is the number that justifies the override: absorbed groups whose site is NOT
--already among the real-unit survivors. If most absorbed groups come from a site that also sent the
--real-unit copy, the override mostly cleans up within-site redundancy rather than crediting new sites.
WITH r AS (
    SELECT
        unit_norm, site_set, n_rows,
        MAX(CASE WHEN unit_norm IS NOT NULL THEN 1 ELSE 0 END) OVER w AS has_real_unit,
        size(collect_set(unit_norm) OVER w) AS n_real_units,
        flatten(collect_list(CASE WHEN unit_norm IS NOT NULL THEN site_set END) OVER w) AS real_unit_sites
    FROM dx_meas_groups
    WINDOW w AS (PARTITION BY person_id, measurement_date, measurement_concept_id, datetime_norm,
                 operator_norm, value_as_number, value_concept_norm)
),
flagged AS (
    SELECT *, (unit_norm IS NULL AND has_real_unit = 1) AS absorbed FROM r
)
SELECT
    sum(n_rows)                                                        AS multisite_rows,
    count(*)                                                           AS groups_after_rule1,
    sum(CASE WHEN absorbed THEN 1 ELSE 0 END)                          AS groups_absorbed_by_override,
    count(*) - sum(CASE WHEN absorbed THEN 1 ELSE 0 END)               AS groups_after_rule2,
    sum(CASE WHEN unit_norm IS NULL THEN 1 ELSE 0 END)                 AS unknown_unit_groups,
    sum(CASE WHEN absorbed THEN n_rows ELSE 0 END)                     AS rows_absorbed,
    sum(CASE WHEN absorbed AND n_real_units > 1 THEN 1 ELSE 0 END)     AS absorbed_ambiguous_multi_unit,
    sum(CASE WHEN absorbed AND size(array_except(site_set, real_unit_sites)) > 0
             THEN 1 ELSE 0 END)                                        AS absorbed_adding_new_site
FROM flagged;

--M1b. Which sites send the unknown-unit rows that get absorbed
WITH r AS (
    SELECT
        unit_norm, site_set,
        MAX(CASE WHEN unit_norm IS NOT NULL THEN 1 ELSE 0 END) OVER w AS has_real_unit
    FROM dx_meas_groups
    WINDOW w AS (PARTITION BY person_id, measurement_date, measurement_concept_id, datetime_norm,
                 operator_norm, value_as_number, value_concept_norm)
)
SELECT site, count(*) AS absorbed_groups_with_site
FROM r LATERAL VIEW explode(site_set) s AS site
WHERE unit_norm IS NULL AND has_real_unit = 1
GROUP BY site
ORDER BY absorbed_groups_with_site DESC;


-- ############################################################
-- M2. What exact-datetime matching gives up: cross-site hour offsets
-- ############################################################
--Pairs rows that match on everything except the hour (same minute-of-hour, 0-14 hours apart), and counts them
--by site pair and signed offset (site_b time minus site_a time).
--How to read it: genuine repeats at the same minute in a different hour form a low background spread over
--many offsets (same_site = true rows show that background). A site pair with a big spike at ONE offset
--(e.g. -5 or -4 all year, or both, flipping with DST) points to a site-level timezone shift. If you find
--one, the fix is to shift that site's datetimes before dedup, not to loosen the match.
--offset 0 rows are what the current rule already catches, for scale.
--Cost: this is a self-join; set the sample percentage below lower (e.g. 5) on the full table.
WITH s AS (
    SELECT *
    FROM dx_meas_multi
    WHERE datetime_norm IS NOT NULL
      AND (value_as_number IS NOT NULL OR value_concept_norm IS NOT NULL)
      AND pmod(hash(person_id), 100) < 100   -- sample percentage of persons
),
pairs AS (
    SELECT
        a.site AS site_a, b.site AS site_b,
        CAST((unix_timestamp(b.datetime_norm) - unix_timestamp(a.datetime_norm)) / 3600 AS INT) AS offset_hours
    FROM s a JOIN s b
        ON  a.person_id = b.person_id
        AND a.measurement_concept_id = b.measurement_concept_id
        AND a.value_as_number <=> b.value_as_number
        AND a.value_concept_norm <=> b.value_concept_norm
        AND a.unit_norm <=> b.unit_norm
        AND a.operator_norm <=> b.operator_norm
        AND minute(a.datetime_norm) = minute(b.datetime_norm)
    WHERE (a.site < b.site OR (a.site = b.site AND a.measurement_id < b.measurement_id))
      AND abs(unix_timestamp(b.datetime_norm) - unix_timestamp(a.datetime_norm)) <= 14 * 3600
)
SELECT site_a, site_b, (site_a = site_b) AS same_site, offset_hours, count(*) AS n_pairs
FROM pairs
GROUP BY site_a, site_b, offset_hours
ORDER BY site_a, site_b, n_pairs DESC;


-- ############################################################
-- M3. Midnight placeholders
-- ############################################################
--By site: share of rows with no datetime, at exactly 00:00:00.000, and at 00:01 (any second).
--If times were real, 00:00 and 00:01 would be about equally common. A midnight share many times the
--00:01 share means that site stores date-only measurements as midnight.
SELECT
    data_partner_id AS site,
    count(*) AS n_rows,
    round(100.0 * sum(CASE WHEN measurement_datetime IS NULL THEN 1 ELSE 0 END) / count(*), 2) AS pct_null_datetime,
    round(100.0 * sum(CASE WHEN date_format(measurement_datetime, 'HH:mm:ss.SSS') = '00:00:00.000'
                           THEN 1 ELSE 0 END) / count(*), 3) AS pct_exact_midnight,
    round(100.0 * sum(CASE WHEN date_format(measurement_datetime, 'HH:mm') = '00:01'
                           THEN 1 ELSE 0 END) / count(*), 3) AS pct_0001,
    round(sum(CASE WHEN date_format(measurement_datetime, 'HH:mm:ss.SSS') = '00:00:00.000' THEN 1 ELSE 0 END)
          / nullif(sum(CASE WHEN date_format(measurement_datetime, 'HH:mm') = '00:01' THEN 1 ELSE 0 END), 0), 1)
          AS midnight_to_0001_ratio
FROM measurement
GROUP BY data_partner_id
ORDER BY pct_exact_midnight DESC;

--M3b. How many more rule-1 merges you would get by treating exact midnight as date-only (NULL)
--(this pass is site-agnostic; if M3 shows only some sites use placeholders, restrict the CASE to those sites)
WITH keyed AS (
    SELECT *,
        CASE WHEN date_format(datetime_norm, 'HH:mm') = '00:00' THEN NULL ELSE datetime_norm END AS datetime_midnight_null
    FROM dx_meas_multi
),
current_key AS (
    SELECT 1 FROM keyed
    GROUP BY person_id, measurement_date, measurement_concept_id, datetime_norm, operator_norm,
        value_as_number, value_concept_norm, unit_norm
),
midnight_key AS (
    SELECT 1 FROM keyed
    GROUP BY person_id, measurement_date, measurement_concept_id, datetime_midnight_null, operator_norm,
        value_as_number, value_concept_norm, unit_norm
)
SELECT
    (SELECT count(*) FROM current_key)  AS groups_current,
    (SELECT count(*) FROM midnight_key) AS groups_midnight_as_date_only,
    (SELECT count(*) FROM current_key) - (SELECT count(*) FROM midnight_key) AS additional_merges;


-- ############################################################
-- M4. Sub-minute data merged by minute truncation
-- ############################################################
--By site: share of datetimes with nonzero seconds/milliseconds, and the number of rule-1 groups where
--ONE site contributed two or more distinct raw timestamps. Those are probably distinct readings
--(e.g. device vitals) that truncation would collapse.
WITH by_site AS (
    SELECT
        data_partner_id AS site,
        count(measurement_datetime) AS n_with_datetime,
        sum(CASE WHEN date_format(measurement_datetime, 'ss.SSS') <> '00.000' THEN 1 ELSE 0 END) AS n_subminute
    FROM measurement
    GROUP BY data_partner_id
),
collisions AS (
    SELECT site, count(*) AS collision_groups, sum(n_rows) AS collision_rows
    FROM (
        SELECT site, count(*) AS n_rows
        FROM dx_meas_multi
        WHERE datetime_norm IS NOT NULL
        GROUP BY site, person_id, measurement_date, measurement_concept_id, datetime_norm, operator_norm,
            value_as_number, value_concept_norm, unit_norm
        HAVING count(DISTINCT measurement_datetime) > 1
    )
    GROUP BY site
)
SELECT
    b.site, b.n_with_datetime,
    round(100.0 * b.n_subminute / nullif(b.n_with_datetime, 0), 2) AS pct_subminute,
    coalesce(c.collision_groups, 0) AS same_site_collision_groups,
    coalesce(c.collision_rows, 0)   AS same_site_collision_rows
FROM by_site b LEFT JOIN collisions c ON CAST(b.site AS STRING) = c.site
ORDER BY pct_subminute DESC;


-- ############################################################
-- M5. Float precision in value_as_number
-- ############################################################
--Rule-1 group counts with exact values vs values rounded to 6 and 3 decimals.
--Merges at 6 decimals are almost certainly float noise (safe to fix by rounding in the key).
--Extra merges at 3 decimals need a look at the concepts below before adopting.
WITH k AS (
    SELECT measurement_concept_id,
        count(*) AS groups_exact
    FROM (SELECT DISTINCT person_id, measurement_date, measurement_concept_id, datetime_norm, operator_norm,
              value_as_number, value_concept_norm, unit_norm FROM dx_meas_multi)
    GROUP BY measurement_concept_id
),
k6 AS (
    SELECT measurement_concept_id, count(*) AS groups_round6
    FROM (SELECT DISTINCT person_id, measurement_date, measurement_concept_id, datetime_norm, operator_norm,
              round(value_as_number, 6) AS v, value_concept_norm, unit_norm FROM dx_meas_multi)
    GROUP BY measurement_concept_id
),
k3 AS (
    SELECT measurement_concept_id, count(*) AS groups_round3
    FROM (SELECT DISTINCT person_id, measurement_date, measurement_concept_id, datetime_norm, operator_norm,
              round(value_as_number, 3) AS v, value_concept_norm, unit_norm FROM dx_meas_multi)
    GROUP BY measurement_concept_id
),
per_concept AS (
    SELECT k.measurement_concept_id, k.groups_exact,
        k.groups_exact - k6.groups_round6 AS merges_round6,
        k.groups_exact - k3.groups_round3 AS merges_round3
    FROM k JOIN k6 USING (measurement_concept_id) JOIN k3 USING (measurement_concept_id)
)
--totals first (concept_id NULL), then the top concepts by merges at 3 decimals
SELECT * FROM (
    SELECT NULL AS measurement_concept_id, sum(groups_exact) AS groups_exact,
        sum(merges_round6) AS merges_round6, sum(merges_round3) AS merges_round3
    FROM per_concept
    UNION ALL
    SELECT * FROM (SELECT * FROM per_concept WHERE merges_round3 > 0 ORDER BY merges_round3 DESC LIMIT 25)
)
ORDER BY measurement_concept_id NULLS FIRST;


-- ############################################################
-- M6. Uniform dedup: what single-site patients would lose
-- ############################################################
--Rows that are exact rule-1 duplicates WITHIN a site. Compare single-site patients (skipped today)
--with multi-site patients (collapsed today). If single-site counts are non-trivial, the two populations
--are being treated differently.
WITH pts_in_multiple_sites AS (
    SELECT person_id FROM measurement GROUP BY person_id HAVING count(DISTINCT data_partner_id) >= 2
),
tagged AS (
    SELECT m.*, (p.person_id IS NOT NULL) AS multi_site,
        date_trunc('MINUTE', m.measurement_datetime) AS datetime_norm
    FROM measurement m LEFT JOIN pts_in_multiple_sites p ON m.person_id = p.person_id
),
within_site AS (
    SELECT multi_site, count(*) AS n_rows
    FROM tagged
    GROUP BY multi_site, data_partner_id, person_id, measurement_date, measurement_concept_id, datetime_norm,
        NULLIF(operator_concept_id, 0), value_as_number, NULLIF(value_as_concept_id, 0), NULLIF(unit_concept_id, 0)
)
SELECT multi_site,
    sum(n_rows) AS rows_total,
    sum(n_rows) - count(*) AS within_site_duplicate_rows,
    round(100.0 * (sum(n_rows) - count(*)) / sum(n_rows), 3) AS pct_within_site_duplicates
FROM within_site
GROUP BY multi_site;


-- ############################################################
-- CONDITION_OCCURRENCE: SETUP
-- ############################################################

CREATE OR REPLACE TEMP VIEW dx_cond_groups AS
WITH pts_in_multiple_sites AS (
    SELECT person_id
    FROM condition_occurrence
    GROUP BY person_id
    HAVING count(DISTINCT data_partner_id) >= 2
)
SELECT
    c.person_id, c.condition_start_date, c.condition_concept_id,
    NULLIF(c.condition_type_concept_id, 0) AS type_norm,
    NULLIF(c.condition_status_concept_id, 0) AS status_norm,
    collect_set(CAST(c.data_partner_id AS STRING)) AS site_set,
    MIN(c.condition_occurrence_id) AS group_id,
    count(*) AS n_rows
FROM condition_occurrence c JOIN pts_in_multiple_sites p ON c.person_id = p.person_id
GROUP BY c.person_id, c.condition_start_date, c.condition_concept_id,
    NULLIF(c.condition_type_concept_id, 0), NULLIF(c.condition_status_concept_id, 0);


-- ############################################################
-- C1. Impact of the type/status override (rules 2 and 3)
-- ############################################################
WITH absorptions AS (
    SELECT d.group_id AS absorbed_group_id, w.group_id AS surviving_group_id
    FROM (SELECT * FROM dx_cond_groups WHERE type_norm IS NULL OR status_norm IS NULL) d
    JOIN dx_cond_groups w
        ON  d.person_id = w.person_id
        AND d.condition_start_date = w.condition_start_date
        AND d.condition_concept_id = w.condition_concept_id
    WHERE (d.type_norm IS NULL OR d.type_norm = w.type_norm)
      AND (d.status_norm IS NULL OR d.status_norm = w.status_norm)
      AND (   (d.type_norm IS NULL AND w.type_norm IS NOT NULL)
           OR (d.status_norm IS NULL AND w.status_norm IS NOT NULL))
),
absorbed AS (SELECT DISTINCT absorbed_group_id FROM absorptions),
--for each absorbed group: how many FINAL survivors it is credited to, and their combined sites
credit AS (
    SELECT a.absorbed_group_id,
        count(*) AS n_final_survivors,
        flatten(collect_list(g.site_set)) AS survivor_sites
    FROM absorptions a
    JOIN dx_cond_groups g ON a.surviving_group_id = g.group_id
    LEFT JOIN absorbed x ON a.surviving_group_id = x.absorbed_group_id
    WHERE x.absorbed_group_id IS NULL
    GROUP BY a.absorbed_group_id
),
detail AS (
    SELECT g.*, c.n_final_survivors,
        size(array_except(g.site_set, c.survivor_sites)) > 0 AS adds_new_site
    FROM dx_cond_groups g JOIN credit c ON g.group_id = c.absorbed_group_id
),
--rule 3: X/unknown next to unknown/Y, both surviving
crossed AS (
    SELECT count(*) AS n
    FROM dx_cond_groups a JOIN dx_cond_groups b
        ON  a.person_id = b.person_id
        AND a.condition_start_date = b.condition_start_date
        AND a.condition_concept_id = b.condition_concept_id
    LEFT JOIN absorbed xa ON a.group_id = xa.absorbed_group_id
    LEFT JOIN absorbed xb ON b.group_id = xb.absorbed_group_id
    WHERE a.type_norm IS NOT NULL AND a.status_norm IS NULL
      AND b.type_norm IS NULL AND b.status_norm IS NOT NULL
      AND xa.absorbed_group_id IS NULL AND xb.absorbed_group_id IS NULL
)
SELECT
    (SELECT sum(n_rows) FROM dx_cond_groups)                                  AS multisite_rows,
    (SELECT count(*) FROM dx_cond_groups)                                     AS groups_after_rule1,
    (SELECT count(*) FROM detail)                                             AS groups_absorbed_by_override,
    (SELECT count(*) FROM dx_cond_groups) - (SELECT count(*) FROM detail)     AS groups_after_rule2,
    (SELECT count(*) FROM detail WHERE type_norm IS NULL AND status_norm IS NOT NULL) AS absorbed_type_unknown,
    (SELECT count(*) FROM detail WHERE type_norm IS NOT NULL AND status_norm IS NULL) AS absorbed_status_unknown,
    (SELECT count(*) FROM detail WHERE type_norm IS NULL AND status_norm IS NULL)     AS absorbed_both_unknown,
    (SELECT count(*) FROM detail WHERE n_final_survivors > 1)                 AS absorbed_ambiguous,
    (SELECT count(*) FROM detail WHERE adds_new_site)                         AS absorbed_adding_new_site,
    (SELECT n FROM crossed)                                                   AS crossed_pairs_both_survive;


-- ############################################################
-- C2. Same diagnosis, same day, different real type concepts
-- ############################################################
--Because condition_type_concept_id is in the match key, a diagnosis that one site reports as, say,
--an encounter diagnosis and another as a problem list entry is NOT merged. This measures how often
--that happens across sites. Blocks = person + start date + condition concept.
WITH blocks AS (
    SELECT
        person_id, condition_start_date, condition_concept_id,
        array_sort(collect_set(type_norm)) AS real_types,
        array_distinct(flatten(collect_list(site_set))) AS sites
    FROM dx_cond_groups
    GROUP BY person_id, condition_start_date, condition_concept_id
)
SELECT
    sum(CASE WHEN size(sites) >= 2 THEN 1 ELSE 0 END)                           AS blocks_reported_by_2plus_sites,
    sum(CASE WHEN size(sites) >= 2 AND size(real_types) >= 2 THEN 1 ELSE 0 END) AS blocks_with_conflicting_types,
    round(100.0 * sum(CASE WHEN size(sites) >= 2 AND size(real_types) >= 2 THEN 1 ELSE 0 END)
          / nullif(sum(CASE WHEN size(sites) >= 2 THEN 1 ELSE 0 END), 0), 2)      AS pct_conflicting
FROM blocks;

--C2b. The most common conflicting type combinations, with names
WITH blocks AS (
    SELECT
        array_sort(collect_set(type_norm)) AS real_types,
        array_distinct(flatten(collect_list(site_set))) AS sites
    FROM dx_cond_groups
    GROUP BY person_id, condition_start_date, condition_concept_id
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
