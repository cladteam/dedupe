-- ============================================================
-- Author         : Emily Pfaff
-- Generated      : 12/11/26
-- OMOP Version   : 5.3.1
-- OMOP Table     : measurement
-- Purpose        : Diagnostics for deduplicate_measurement.sql. Each query measures what one matching choice gains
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
CREATE OR REPLACE TEMP VIEW dx_meas_multi AS
WITH pts_in_multiple_sites AS (
    SELECT person_id FROM measurement
    GROUP BY person_id HAVING count(DISTINCT data_partner_id) >= 2
)
SELECT
    m.measurement_id, m.person_id, CAST(m.data_partner_id AS STRING) AS site,
    m.measurement_concept_id, m.measurement_date, m.measurement_datetime AS raw_datetime,
    date_trunc('MINUTE', m.measurement_datetime) AS datetime_norm,
    NULLIF(m.measurement_type_concept_id, 0) AS type_norm,
    NULLIF(m.operator_concept_id, 0) AS operator_norm,
    m.value_as_number,
    NULLIF(m.value_as_concept_id, 0) AS value_concept_norm,
    NULLIF(m.unit_concept_id, 0) AS unit_norm
FROM measurement m JOIN pts_in_multiple_sites pts ON m.person_id = pts.person_id;

--rule-1 groups, identical to exact_groups in the dedup script, plus a row count
CREATE OR REPLACE TEMP VIEW dx_meas_groups AS
SELECT
    person_id, measurement_concept_id, measurement_date, datetime_norm, type_norm, operator_norm,
    value_as_number, value_concept_norm, unit_norm,
    collect_set(site) AS site_set,
    MIN(measurement_id) AS group_id,
    count(*) AS n_rows
FROM dx_meas_multi
GROUP BY
    person_id, measurement_concept_id, measurement_date, datetime_norm, type_norm, operator_norm,
    value_as_number, value_concept_norm, unit_norm;

--absorption pairs (rule 2), exactly as in the dedup script, plus which fields each one fills in
--(with one overridable field the script uses a window; this pairwise form gives the same result)
CREATE OR REPLACE TEMP VIEW dx_meas_absorptions AS
SELECT
    d.group_id AS absorbed_group_id, w.group_id AS surviving_group_id,
    CASE WHEN d.type_norm IS NULL AND w.type_norm IS NOT NULL THEN 1 ELSE 0 END AS f_type_norm,
    CASE WHEN d.unit_norm IS NULL AND w.unit_norm IS NOT NULL THEN 1 ELSE 0 END AS f_unit_norm
FROM dx_meas_groups d JOIN dx_meas_groups w
    ON  d.person_id = w.person_id
    AND d.measurement_concept_id = w.measurement_concept_id
    AND d.measurement_date = w.measurement_date
    AND d.datetime_norm <=> w.datetime_norm
    AND d.operator_norm <=> w.operator_norm
    AND d.value_as_number <=> w.value_as_number
    AND d.value_concept_norm <=> w.value_concept_norm
WHERE (d.type_norm IS NULL OR d.type_norm = w.type_norm)
  AND (d.unit_norm IS NULL OR d.unit_norm = w.unit_norm)
  AND (   (d.type_norm IS NULL AND w.type_norm IS NOT NULL)
       OR (d.unit_norm IS NULL AND w.unit_norm IS NOT NULL));


-- ############################################################
-- D1. Impact of the overrides (rule 2)
-- ############################################################
--groups_after_override is the number of multi-site rows the dedup script keeps.
--absorbed_adding_new_site is what justifies the overrides: absorbed groups whose site is NOT already among
--their survivors' sites. fills_<field> counts absorbed groups where the override filled in that field; one
--absorption can fill several, so these can sum to more than the total.
WITH absorbed AS (SELECT DISTINCT absorbed_group_id FROM dx_meas_absorptions),
--for each absorbed group: how many FINAL survivors it is credited to, their sites, and the fields filled in
credit AS (
    SELECT a.absorbed_group_id,
        count(*) AS n_final_survivors,
        flatten(collect_list(g.site_set)) AS survivor_sites,
        max(f_type_norm) AS f_type_norm, max(f_unit_norm) AS f_unit_norm
    FROM dx_meas_absorptions a
    JOIN dx_meas_groups g ON a.surviving_group_id = g.group_id
    LEFT JOIN absorbed x ON a.surviving_group_id = x.absorbed_group_id
    WHERE x.absorbed_group_id IS NULL
    GROUP BY a.absorbed_group_id
),
detail AS (
    SELECT c.*, size(array_except(g.site_set, c.survivor_sites)) > 0 AS adds_new_site
    FROM credit c JOIN dx_meas_groups g ON g.group_id = c.absorbed_group_id
)
SELECT
    (SELECT sum(n_rows) FROM dx_meas_groups)                          AS multisite_rows,
    (SELECT count(*) FROM dx_meas_groups)                             AS groups_after_rule1,
    count(*)                                               AS groups_absorbed_by_override,
    (SELECT count(*) FROM dx_meas_groups) - count(*)                  AS groups_after_override,
    sum(CASE WHEN n_final_survivors > 1 THEN 1 ELSE 0 END) AS absorbed_ambiguous,
    sum(CASE WHEN adds_new_site THEN 1 ELSE 0 END)         AS absorbed_adding_new_site,
    sum(f_type_norm) AS fills_type,
    sum(f_unit_norm) AS fills_unit
FROM detail;


-- ############################################################
-- D2. Which sites send the rows that overrides absorb
-- ############################################################
--
SELECT site, count(*) AS absorbed_groups_with_site
FROM (SELECT DISTINCT absorbed_group_id FROM dx_meas_absorptions) a
JOIN dx_meas_groups g ON g.group_id = a.absorbed_group_id
LATERAL VIEW explode(g.site_set) e AS site
GROUP BY site
ORDER BY absorbed_groups_with_site DESC;


-- ############################################################
-- D3. Which fields keep cross-site rows apart
-- ############################################################
--Blocks = person_id + measurement_concept_id + measurement_date + datetime_norm: the rows that COULD be the same record, reported by 2+ sites.
--For each match field: how many of those blocks hold two or more different REAL values (unknowns are not
--counted). A field with a high count is what stops cross-site rows from merging. For the type concept,
--remember that each site's ETL assigns it, so a copied record can arrive with different types.
WITH blocks AS (
    SELECT
        size(array_distinct(flatten(collect_list(site_set)))) AS n_sites,
        size(collect_set(type_norm)) AS n_type_norm,
        size(collect_set(operator_norm)) AS n_operator_norm,
        size(collect_set(value_as_number)) AS n_value_as_number,
        size(collect_set(value_concept_norm)) AS n_value_concept_norm,
        size(collect_set(unit_norm)) AS n_unit_norm
    FROM dx_meas_groups
    GROUP BY person_id, measurement_concept_id, measurement_date, datetime_norm
)
SELECT
    count(*) AS blocks_reported_by_2plus_sites,
    sum(CASE WHEN n_type_norm > 1 THEN 1 ELSE 0 END) AS conflicting_measurement_type_concept_id,
    sum(CASE WHEN n_operator_norm > 1 THEN 1 ELSE 0 END) AS conflicting_operator_concept_id,
    sum(CASE WHEN n_value_as_number > 1 THEN 1 ELSE 0 END) AS conflicting_value_as_number,
    sum(CASE WHEN n_value_concept_norm > 1 THEN 1 ELSE 0 END) AS conflicting_value_as_concept_id,
    sum(CASE WHEN n_unit_norm > 1 THEN 1 ELSE 0 END) AS conflicting_unit_concept_id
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
    FROM dx_meas_groups
    GROUP BY person_id, measurement_concept_id, measurement_date, datetime_norm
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
WITH absorbed AS (SELECT DISTINCT absorbed_group_id FROM dx_meas_absorptions),
survivors AS (
    SELECT g.* FROM dx_meas_groups g LEFT JOIN absorbed x ON g.group_id = x.absorbed_group_id
    WHERE x.absorbed_group_id IS NULL
)
SELECT
    count(*) AS crossed_pairs_both_survive,
    sum(CASE WHEN size(array_intersect(a.site_set, b.site_set)) = 0 THEN 1 ELSE 0 END) AS from_disjoint_sites
FROM survivors a JOIN survivors b
    ON  a.person_id = b.person_id
    AND a.measurement_concept_id = b.measurement_concept_id
    AND a.measurement_date = b.measurement_date
    AND a.datetime_norm <=> b.datetime_norm
    AND a.operator_norm <=> b.operator_norm
    AND a.value_as_number <=> b.value_as_number
    AND a.value_concept_norm <=> b.value_concept_norm
    AND a.group_id < b.group_id
WHERE (a.type_norm IS NULL OR b.type_norm IS NULL OR a.type_norm = b.type_norm)
  AND (a.unit_norm IS NULL OR b.unit_norm IS NULL OR a.unit_norm = b.unit_norm);


-- ############################################################
-- D6. Date-only rows next to timed rows
-- ############################################################
--Same person + concept + date, reported by 2+ sites, where one site sent no datetime and another did.
--These never merge under the current rules.
WITH blocks AS (
    SELECT
        max(CASE WHEN datetime_norm IS NULL THEN 1 ELSE 0 END) AS has_date_only,
        max(CASE WHEN datetime_norm IS NOT NULL THEN 1 ELSE 0 END) AS has_timed,
        size(array_distinct(flatten(collect_list(site_set)))) AS n_sites
    FROM dx_meas_groups
    GROUP BY person_id, measurement_concept_id, measurement_date
)
SELECT
    sum(CASE WHEN n_sites >= 2 THEN 1 ELSE 0 END) AS blocks_reported_by_2plus_sites,
    sum(CASE WHEN n_sites >= 2 AND has_date_only = 1 AND has_timed = 1 THEN 1 ELSE 0 END) AS blocks_mixing_date_only_and_timed
FROM blocks;


-- ############################################################
-- D7. Cross-site hour offsets (timezone check)
-- ############################################################
--Rows that match on every field except the hour (same minute-of-hour, 0-14 hours apart; the date may differ),
--by site pair and signed offset (site_b time minus site_a time). Genuine repeats form a low background
--spread over many offsets (same_site = true shows it). A site pair with a big spike at ONE offset points to a
--site-level timezone shift; the fix is to shift that site's times before dedup, not to loosen the match.
--offset 0 is what the current rule already catches. Lower the sample percentage on the full table.
WITH s AS (
    SELECT * FROM dx_meas_multi
    WHERE datetime_norm IS NOT NULL
      AND pmod(hash(person_id), 100) < 100   -- sample percentage of persons
),
pairs AS (
    SELECT a.site AS site_a, b.site AS site_b,
        CAST((unix_timestamp(b.datetime_norm) - unix_timestamp(a.datetime_norm)) / 3600 AS INT) AS offset_hours
    FROM s a JOIN s b
        ON  a.person_id = b.person_id
        AND a.measurement_concept_id = b.measurement_concept_id
        AND minute(a.datetime_norm) = minute(b.datetime_norm)
        AND a.type_norm <=> b.type_norm
        AND a.operator_norm <=> b.operator_norm
        AND a.value_as_number <=> b.value_as_number
        AND a.value_concept_norm <=> b.value_concept_norm
        AND a.unit_norm <=> b.unit_norm
    WHERE (a.site < b.site OR (a.site = b.site AND a.measurement_id < b.measurement_id))
      AND abs(unix_timestamp(b.datetime_norm) - unix_timestamp(a.datetime_norm)) <= 14 * 3600
)
SELECT site_a, site_b, (site_a = site_b) AS same_site, offset_hours, count(*) AS n_pairs
FROM pairs
GROUP BY site_a, site_b, offset_hours
ORDER BY site_a, site_b, n_pairs DESC;


-- ############################################################
-- D8. Midnight placeholders
-- ############################################################
--By site: share of rows with no datetime, at exactly 00:00:00.000, and at 00:01. If times were real,
--00:00 and 00:01 would be about equally common; a much larger midnight share means that site stores
--date-only values as midnight, which currently count as real times.
SELECT
    data_partner_id AS site,
    count(*) AS n_rows,
    round(100.0 * sum(CASE WHEN measurement_datetime IS NULL THEN 1 ELSE 0 END) / count(*), 2) AS pct_null_datetime,
    round(100.0 * sum(CASE WHEN date_format(measurement_datetime, 'HH:mm:ss.SSS') = '00:00:00.000' THEN 1 ELSE 0 END) / count(*), 3) AS pct_exact_midnight,
    round(100.0 * sum(CASE WHEN date_format(measurement_datetime, 'HH:mm') = '00:01' THEN 1 ELSE 0 END) / count(*), 3) AS pct_0001
FROM measurement
GROUP BY data_partner_id
ORDER BY pct_exact_midnight DESC;


-- ############################################################
-- D9. Sub-minute data merged by minute truncation
-- ############################################################
--By site: share of datetimes with nonzero seconds, and rule-1 groups where ONE site contributed two or
--more distinct raw timestamps in the same minute. Those are probably distinct readings that the minute
--truncation collapses.
WITH by_site AS (
    SELECT
        CAST(data_partner_id AS STRING) AS site,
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
        GROUP BY site, person_id, measurement_concept_id, measurement_date, datetime_norm, type_norm, operator_norm, value_as_number, value_concept_norm, unit_norm
        HAVING count(DISTINCT raw_datetime) > 1
    )
    GROUP BY site
)
SELECT
    b.site, b.n_with_datetime,
    round(100.0 * b.n_subminute / nullif(b.n_with_datetime, 0), 2) AS pct_subminute,
    coalesce(c.collision_groups, 0) AS same_site_collision_groups,
    coalesce(c.collision_rows, 0)   AS same_site_collision_rows
FROM by_site b LEFT JOIN collisions c ON b.site = c.site
ORDER BY pct_subminute DESC;


-- ############################################################
-- D10. Float precision in value_as_number
-- ############################################################
--Rule-1 group counts with exact values vs values rounded to 6 and 3 decimals (totals first, then the top
--concepts). Merges at 6 decimals are almost certainly float noise.
WITH k AS (
    SELECT measurement_concept_id, count(*) AS groups_exact
    FROM (SELECT DISTINCT person_id, measurement_concept_id, measurement_date, datetime_norm, type_norm, operator_norm, value_as_number, value_concept_norm, unit_norm FROM dx_meas_multi)
    GROUP BY measurement_concept_id
),
k6 AS (
    SELECT measurement_concept_id, count(*) AS groups_round6
    FROM (SELECT DISTINCT person_id, measurement_concept_id, measurement_date, datetime_norm, type_norm, operator_norm, value_concept_norm, unit_norm, round(value_as_number, 6) AS v FROM dx_meas_multi)
    GROUP BY measurement_concept_id
),
k3 AS (
    SELECT measurement_concept_id, count(*) AS groups_round3
    FROM (SELECT DISTINCT person_id, measurement_concept_id, measurement_date, datetime_norm, type_norm, operator_norm, value_concept_norm, unit_norm, round(value_as_number, 3) AS v FROM dx_meas_multi)
    GROUP BY measurement_concept_id
),
per_concept AS (
    SELECT k.measurement_concept_id, k.groups_exact,
        k.groups_exact - k6.groups_round6 AS merges_round6,
        k.groups_exact - k3.groups_round3 AS merges_round3
    FROM k JOIN k6 USING (measurement_concept_id) JOIN k3 USING (measurement_concept_id)
)
SELECT * FROM (
    SELECT NULL AS measurement_concept_id, sum(groups_exact) AS groups_exact,
        sum(merges_round6) AS merges_round6, sum(merges_round3) AS merges_round3
    FROM per_concept
    UNION ALL
    SELECT * FROM (SELECT * FROM per_concept WHERE merges_round3 > 0 ORDER BY merges_round3 DESC LIMIT 25)
)
ORDER BY measurement_concept_id NULLS FIRST;


-- ############################################################
-- D11. Rounding differences in value_as_number across sites
-- ############################################################
--Cross-site rule-1 groups that match on everything EXCEPT value_as_number: does the more precise value,
--rounded to the coarser value's precision, equal the coarser value (e.g. 5.14 vs 5.1)? Those are probably
--the same record stored at different precision; they are NOT merged today. The first row (sites = ALL) is
--the total. Precision (places): 5.14 -> 2, 5.1 -> 1, 1234 -> 0, 1200 -> -2. Trailing zeros are ambiguous
--(1200 may be exact), so coarse_places <= 0 is weaker evidence. Truncation (5.19 -> 5.1) is counted separately.
--Pairs with the same precision are genuinely different values.
WITH digits AS (
    SELECT *, regexp_replace(CAST(try_cast(value_as_number AS DECIMAL(38, 10)) AS STRING), '0+$', '') AS v_str
    FROM dx_meas_groups
    WHERE value_as_number IS NOT NULL AND value_as_number <> 0
      AND try_cast(value_as_number AS DECIMAL(38, 10)) IS NOT NULL
),
precision AS (
    SELECT *,
        CASE WHEN length(regexp_extract(v_str, '\\.(\\d*)$', 1)) > 0
             THEN length(regexp_extract(v_str, '\\.(\\d*)$', 1))
             ELSE -(length(regexp_extract(v_str, '^-?(\\d+)\\.', 1))
                    - length(regexp_replace(regexp_extract(v_str, '^-?(\\d+)\\.', 1), '0+$', '')))
        END AS places
    FROM digits
),
pairs AS (
    SELECT
        CASE WHEN a.places < b.places THEN a.value_as_number ELSE b.value_as_number END AS coarse_value,
        CASE WHEN a.places < b.places THEN b.value_as_number ELSE a.value_as_number END AS fine_value,
        CASE WHEN a.places < b.places THEN a.site_set ELSE b.site_set END AS coarse_site_set,
        CASE WHEN a.places < b.places THEN b.site_set ELSE a.site_set END AS fine_site_set,
        least(a.places, b.places) AS coarse_places,
        (a.places = b.places) AS same_precision
    FROM precision a JOIN precision b
        ON  a.person_id = b.person_id
        AND a.measurement_concept_id = b.measurement_concept_id
        AND a.measurement_date = b.measurement_date
        AND a.datetime_norm <=> b.datetime_norm
        AND a.type_norm <=> b.type_norm
        AND a.operator_norm <=> b.operator_norm
        AND a.value_concept_norm <=> b.value_concept_norm
        AND a.unit_norm <=> b.unit_norm
    WHERE a.group_id < b.group_id
      AND size(array_intersect(a.site_set, b.site_set)) = 0
),
flagged AS (
    SELECT *,
        (NOT same_precision AND abs(sign(fine_value) * floor(abs(fine_value) * power(10, coarse_places) + 0.5 + 1e-9)
              / power(10, coarse_places) - coarse_value) <= 1e-9 * greatest(1, abs(coarse_value))) AS round_match,
        (NOT same_precision AND abs(sign(fine_value) * floor(abs(fine_value) * power(10, coarse_places) + 1e-9)
              / power(10, coarse_places) - coarse_value) <= 1e-9 * greatest(1, abs(coarse_value))) AS trunc_match
    FROM pairs
)
SELECT
    CASE WHEN grouping(coarse_site_set) = 1 THEN 'ALL' ELSE concat_ws(',', sort_array(coarse_site_set)) END AS coarse_sites,
    CASE WHEN grouping(fine_site_set) = 1 THEN 'ALL' ELSE concat_ws(',', sort_array(fine_site_set)) END   AS fine_sites,
    coarse_places,
    count(*)                                                         AS pairs_differing_only_on_value,
    sum(CASE WHEN round_match THEN 1 ELSE 0 END)                     AS matches_by_rounding,
    sum(CASE WHEN trunc_match AND NOT round_match THEN 1 ELSE 0 END) AS matches_by_truncation_only
FROM flagged
GROUP BY GROUPING SETS ((coarse_site_set, fine_site_set, coarse_places), ())
ORDER BY coarse_site_set IS NOT NULL, matches_by_rounding + matches_by_truncation_only DESC;


-- ############################################################
-- D12. Within-site duplicates: single-site vs multi-site patients
-- ############################################################
--Rows that are exact rule-1 duplicates WITHIN one site. Single-site patients are skipped by the dedup
--script, so their within-site duplicates stay; multi-site patients' are collapsed. Large single-site counts
--mean the two groups are treated differently.
WITH pts_in_multiple_sites AS (
    SELECT person_id FROM measurement GROUP BY person_id HAVING count(DISTINCT data_partner_id) >= 2
),
tagged AS (
    SELECT m.*, (pts.person_id IS NOT NULL) AS multi_site
    FROM measurement m LEFT JOIN pts_in_multiple_sites pts ON m.person_id = pts.person_id
),
within_site AS (
    SELECT multi_site, count(*) AS n_rows
    FROM tagged m
    GROUP BY m.multi_site, m.data_partner_id, m.person_id, m.measurement_concept_id, m.measurement_date,
        date_trunc('MINUTE', m.measurement_datetime),
        NULLIF(m.measurement_type_concept_id, 0),
        NULLIF(m.operator_concept_id, 0),
        m.value_as_number,
        NULLIF(m.value_as_concept_id, 0),
        NULLIF(m.unit_concept_id, 0)
)
SELECT multi_site,
    sum(n_rows) AS rows_total,
    sum(n_rows) - count(*) AS within_site_duplicate_rows,
    round(100.0 * (sum(n_rows) - count(*)) / sum(n_rows), 3) AS pct_within_site_duplicates
FROM within_site
GROUP BY multi_site;
