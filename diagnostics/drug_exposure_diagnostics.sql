-- ============================================================
-- Author         : Emily Pfaff
-- Generated      : 12/11/26
-- OMOP Version   : 5.3.1
-- OMOP Table     : drug_exposure
-- Purpose        : Diagnostics for deduplicate_drug_exposure.sql. Each query measures what one matching choice gains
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
CREATE OR REPLACE TEMP VIEW dx_drug_multi AS
WITH pts_in_multiple_sites AS (
    SELECT person_id FROM drug_exposure
    GROUP BY person_id HAVING count(DISTINCT data_partner_id) >= 2
)
SELECT
    d.drug_exposure_id, d.person_id, CAST(d.data_partner_id AS STRING) AS site,
    d.drug_concept_id, d.drug_exposure_start_date, d.drug_exposure_start_datetime AS raw_datetime,
    date_trunc('MINUTE', d.drug_exposure_start_datetime) AS datetime_norm,
    NULLIF(d.drug_type_concept_id, 0) AS type_norm,
    d.quantity AS quantity_norm,
    d.refills AS refills_norm,
    d.days_supply AS days_norm,
    NULLIF(trim(d.sig), '') AS sig_norm,
    NULLIF(d.route_concept_id, 0) AS route_norm,
    NULLIF(trim(d.stop_reason), '') AS stop_norm,
    NULLIF(trim(d.lot_number), '') AS lot_norm
FROM drug_exposure d JOIN pts_in_multiple_sites pts ON d.person_id = pts.person_id;

--rule-1 groups, identical to exact_groups in the dedup script, plus a row count
CREATE OR REPLACE TEMP VIEW dx_drug_groups AS
SELECT
    person_id, drug_concept_id, drug_exposure_start_date, datetime_norm, type_norm, quantity_norm,
    refills_norm, days_norm, sig_norm, route_norm, stop_norm, lot_norm,
    collect_set(site) AS site_set,
    MIN(drug_exposure_id) AS group_id,
    count(*) AS n_rows
FROM dx_drug_multi
GROUP BY
    person_id, drug_concept_id, drug_exposure_start_date, datetime_norm, type_norm, quantity_norm,
    refills_norm, days_norm, sig_norm, route_norm, stop_norm, lot_norm;

--absorption pairs (rule 2), exactly as in the dedup script, plus which fields each one fills in
--(with one overridable field the script uses a window; this pairwise form gives the same result)
CREATE OR REPLACE TEMP VIEW dx_drug_absorptions AS
SELECT
    d.group_id AS absorbed_group_id, w.group_id AS surviving_group_id,
    CASE WHEN d.type_norm     IS NULL AND w.type_norm     IS NOT NULL THEN 1 ELSE 0 END AS f_type_norm,
    CASE WHEN d.quantity_norm IS NULL AND w.quantity_norm IS NOT NULL THEN 1 ELSE 0 END AS f_quantity_norm,
    CASE WHEN d.refills_norm  IS NULL AND w.refills_norm  IS NOT NULL THEN 1 ELSE 0 END AS f_refills_norm,
    CASE WHEN d.days_norm     IS NULL AND w.days_norm     IS NOT NULL THEN 1 ELSE 0 END AS f_days_norm,
    CASE WHEN d.sig_norm      IS NULL AND w.sig_norm      IS NOT NULL THEN 1 ELSE 0 END AS f_sig_norm,
    CASE WHEN d.route_norm    IS NULL AND w.route_norm    IS NOT NULL THEN 1 ELSE 0 END AS f_route_norm,
    CASE WHEN d.stop_norm     IS NULL AND w.stop_norm     IS NOT NULL THEN 1 ELSE 0 END AS f_stop_norm,
    CASE WHEN d.lot_norm      IS NULL AND w.lot_norm      IS NOT NULL THEN 1 ELSE 0 END AS f_lot_norm
FROM dx_drug_groups d JOIN dx_drug_groups w
    ON  d.person_id = w.person_id
    AND d.drug_concept_id = w.drug_concept_id
    AND d.drug_exposure_start_date = w.drug_exposure_start_date
    AND d.datetime_norm <=> w.datetime_norm
WHERE (d.type_norm     IS NULL OR d.type_norm     = w.type_norm)
  AND (d.quantity_norm IS NULL OR d.quantity_norm = w.quantity_norm)
  AND (d.refills_norm  IS NULL OR d.refills_norm  = w.refills_norm)
  AND (d.days_norm     IS NULL OR d.days_norm     = w.days_norm)
  AND (d.sig_norm      IS NULL OR d.sig_norm      = w.sig_norm)
  AND (d.route_norm    IS NULL OR d.route_norm    = w.route_norm)
  AND (d.stop_norm     IS NULL OR d.stop_norm     = w.stop_norm)
  AND (d.lot_norm      IS NULL OR d.lot_norm      = w.lot_norm)
  AND (   (d.type_norm     IS NULL AND w.type_norm     IS NOT NULL)
       OR (d.quantity_norm IS NULL AND w.quantity_norm IS NOT NULL)
       OR (d.refills_norm  IS NULL AND w.refills_norm  IS NOT NULL)
       OR (d.days_norm     IS NULL AND w.days_norm     IS NOT NULL)
       OR (d.sig_norm      IS NULL AND w.sig_norm      IS NOT NULL)
       OR (d.route_norm    IS NULL AND w.route_norm    IS NOT NULL)
       OR (d.stop_norm     IS NULL AND w.stop_norm     IS NOT NULL)
       OR (d.lot_norm      IS NULL AND w.lot_norm      IS NOT NULL));


-- ############################################################
-- D1. Impact of the overrides (rule 2)
-- ############################################################
--groups_after_override is the number of multi-site rows the dedup script keeps.
--absorbed_adding_new_site is what justifies the overrides: absorbed groups whose site is NOT already among
--their survivors' sites. fills_<field> counts absorbed groups where the override filled in that field; one
--absorption can fill several, so these can sum to more than the total.
WITH absorbed AS (SELECT DISTINCT absorbed_group_id FROM dx_drug_absorptions),
--for each absorbed group: how many FINAL survivors it is credited to, their sites, and the fields filled in
credit AS (
    SELECT a.absorbed_group_id,
        count(*) AS n_final_survivors,
        flatten(collect_list(g.site_set)) AS survivor_sites,
        max(f_type_norm) AS f_type_norm, max(f_quantity_norm) AS f_quantity_norm, max(f_refills_norm) AS f_refills_norm, max(f_days_norm) AS f_days_norm, max(f_sig_norm) AS f_sig_norm, max(f_route_norm) AS f_route_norm, max(f_stop_norm) AS f_stop_norm, max(f_lot_norm) AS f_lot_norm
    FROM dx_drug_absorptions a
    JOIN dx_drug_groups g ON a.surviving_group_id = g.group_id
    LEFT JOIN absorbed x ON a.surviving_group_id = x.absorbed_group_id
    WHERE x.absorbed_group_id IS NULL
    GROUP BY a.absorbed_group_id
),
detail AS (
    SELECT c.*, size(array_except(g.site_set, c.survivor_sites)) > 0 AS adds_new_site
    FROM credit c JOIN dx_drug_groups g ON g.group_id = c.absorbed_group_id
)
SELECT
    (SELECT sum(n_rows) FROM dx_drug_groups)                          AS multisite_rows,
    (SELECT count(*) FROM dx_drug_groups)                             AS groups_after_rule1,
    count(*)                                               AS groups_absorbed_by_override,
    (SELECT count(*) FROM dx_drug_groups) - count(*)                  AS groups_after_override,
    sum(CASE WHEN n_final_survivors > 1 THEN 1 ELSE 0 END) AS absorbed_ambiguous,
    sum(CASE WHEN adds_new_site THEN 1 ELSE 0 END)         AS absorbed_adding_new_site,
    sum(f_type_norm) AS fills_type,
    sum(f_quantity_norm) AS fills_quantity,
    sum(f_refills_norm) AS fills_refills,
    sum(f_days_norm) AS fills_days,
    sum(f_sig_norm) AS fills_sig,
    sum(f_route_norm) AS fills_route,
    sum(f_stop_norm) AS fills_stop,
    sum(f_lot_norm) AS fills_lot
FROM detail;


-- ############################################################
-- D2. Which sites send the rows that overrides absorb
-- ############################################################
--
SELECT site, count(*) AS absorbed_groups_with_site
FROM (SELECT DISTINCT absorbed_group_id FROM dx_drug_absorptions) a
JOIN dx_drug_groups g ON g.group_id = a.absorbed_group_id
LATERAL VIEW explode(g.site_set) e AS site
GROUP BY site
ORDER BY absorbed_groups_with_site DESC;


-- ############################################################
-- D3. Which fields keep cross-site rows apart
-- ############################################################
--Blocks = person_id + drug_concept_id + drug_exposure_start_date + datetime_norm: the rows that COULD be the same record, reported by 2+ sites.
--For each match field: how many of those blocks hold two or more different REAL values (unknowns are not
--counted). A field with a high count is what stops cross-site rows from merging. For the type concept,
--remember that each site's ETL assigns it, so a copied record can arrive with different types.
WITH blocks AS (
    SELECT
        size(array_distinct(flatten(collect_list(site_set)))) AS n_sites,
        size(collect_set(type_norm)) AS n_type_norm,
        size(collect_set(quantity_norm)) AS n_quantity_norm,
        size(collect_set(refills_norm)) AS n_refills_norm,
        size(collect_set(days_norm)) AS n_days_norm,
        size(collect_set(sig_norm)) AS n_sig_norm,
        size(collect_set(route_norm)) AS n_route_norm,
        size(collect_set(stop_norm)) AS n_stop_norm,
        size(collect_set(lot_norm)) AS n_lot_norm
    FROM dx_drug_groups
    GROUP BY person_id, drug_concept_id, drug_exposure_start_date, datetime_norm
)
SELECT
    count(*) AS blocks_reported_by_2plus_sites,
    sum(CASE WHEN n_type_norm > 1 THEN 1 ELSE 0 END) AS conflicting_drug_type_concept_id,
    sum(CASE WHEN n_quantity_norm > 1 THEN 1 ELSE 0 END) AS conflicting_quantity,
    sum(CASE WHEN n_refills_norm > 1 THEN 1 ELSE 0 END) AS conflicting_refills,
    sum(CASE WHEN n_days_norm > 1 THEN 1 ELSE 0 END) AS conflicting_days_supply,
    sum(CASE WHEN n_sig_norm > 1 THEN 1 ELSE 0 END) AS conflicting_sig,
    sum(CASE WHEN n_route_norm > 1 THEN 1 ELSE 0 END) AS conflicting_route_concept_id,
    sum(CASE WHEN n_stop_norm > 1 THEN 1 ELSE 0 END) AS conflicting_stop_reason,
    sum(CASE WHEN n_lot_norm > 1 THEN 1 ELSE 0 END) AS conflicting_lot_number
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
    FROM dx_drug_groups
    GROUP BY person_id, drug_concept_id, drug_exposure_start_date, datetime_norm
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
WITH absorbed AS (SELECT DISTINCT absorbed_group_id FROM dx_drug_absorptions),
survivors AS (
    SELECT g.* FROM dx_drug_groups g LEFT JOIN absorbed x ON g.group_id = x.absorbed_group_id
    WHERE x.absorbed_group_id IS NULL
)
SELECT
    count(*) AS crossed_pairs_both_survive,
    sum(CASE WHEN size(array_intersect(a.site_set, b.site_set)) = 0 THEN 1 ELSE 0 END) AS from_disjoint_sites
FROM survivors a JOIN survivors b
    ON  a.person_id = b.person_id
    AND a.drug_concept_id = b.drug_concept_id
    AND a.drug_exposure_start_date = b.drug_exposure_start_date
    AND a.datetime_norm <=> b.datetime_norm
    AND a.group_id < b.group_id
WHERE (a.type_norm     IS NULL OR b.type_norm     IS NULL OR a.type_norm     = b.type_norm)
  AND (a.quantity_norm IS NULL OR b.quantity_norm IS NULL OR a.quantity_norm = b.quantity_norm)
  AND (a.refills_norm  IS NULL OR b.refills_norm  IS NULL OR a.refills_norm  = b.refills_norm)
  AND (a.days_norm     IS NULL OR b.days_norm     IS NULL OR a.days_norm     = b.days_norm)
  AND (a.sig_norm      IS NULL OR b.sig_norm      IS NULL OR a.sig_norm      = b.sig_norm)
  AND (a.route_norm    IS NULL OR b.route_norm    IS NULL OR a.route_norm    = b.route_norm)
  AND (a.stop_norm     IS NULL OR b.stop_norm     IS NULL OR a.stop_norm     = b.stop_norm)
  AND (a.lot_norm      IS NULL OR b.lot_norm      IS NULL OR a.lot_norm      = b.lot_norm);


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
    FROM dx_drug_groups
    GROUP BY person_id, drug_concept_id, drug_exposure_start_date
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
    SELECT * FROM dx_drug_multi
    WHERE datetime_norm IS NOT NULL
      AND pmod(hash(person_id), 100) < 100   -- sample percentage of persons
),
pairs AS (
    SELECT a.site AS site_a, b.site AS site_b,
        CAST((unix_timestamp(b.datetime_norm) - unix_timestamp(a.datetime_norm)) / 3600 AS INT) AS offset_hours
    FROM s a JOIN s b
        ON  a.person_id = b.person_id
        AND a.drug_concept_id = b.drug_concept_id
        AND minute(a.datetime_norm) = minute(b.datetime_norm)
        AND a.type_norm <=> b.type_norm
        AND a.quantity_norm <=> b.quantity_norm
        AND a.refills_norm <=> b.refills_norm
        AND a.days_norm <=> b.days_norm
        AND a.sig_norm <=> b.sig_norm
        AND a.route_norm <=> b.route_norm
        AND a.stop_norm <=> b.stop_norm
        AND a.lot_norm <=> b.lot_norm
    WHERE (a.site < b.site OR (a.site = b.site AND a.drug_exposure_id < b.drug_exposure_id))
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
    round(100.0 * sum(CASE WHEN drug_exposure_start_datetime IS NULL THEN 1 ELSE 0 END) / count(*), 2) AS pct_null_datetime,
    round(100.0 * sum(CASE WHEN date_format(drug_exposure_start_datetime, 'HH:mm:ss.SSS') = '00:00:00.000' THEN 1 ELSE 0 END) / count(*), 3) AS pct_exact_midnight,
    round(100.0 * sum(CASE WHEN date_format(drug_exposure_start_datetime, 'HH:mm') = '00:01' THEN 1 ELSE 0 END) / count(*), 3) AS pct_0001
FROM drug_exposure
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
        count(drug_exposure_start_datetime) AS n_with_datetime,
        sum(CASE WHEN date_format(drug_exposure_start_datetime, 'ss.SSS') <> '00.000' THEN 1 ELSE 0 END) AS n_subminute
    FROM drug_exposure
    GROUP BY data_partner_id
),
collisions AS (
    SELECT site, count(*) AS collision_groups, sum(n_rows) AS collision_rows
    FROM (
        SELECT site, count(*) AS n_rows
        FROM dx_drug_multi
        WHERE datetime_norm IS NOT NULL
        GROUP BY site, person_id, drug_concept_id, drug_exposure_start_date, datetime_norm, type_norm, quantity_norm, refills_norm, days_norm, sig_norm, route_norm, stop_norm, lot_norm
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
-- D10. Within-site duplicates: single-site vs multi-site patients
-- ############################################################
--Rows that are exact rule-1 duplicates WITHIN one site. Single-site patients are skipped by the dedup
--script, so their within-site duplicates stay; multi-site patients' are collapsed. Large single-site counts
--mean the two groups are treated differently.
WITH pts_in_multiple_sites AS (
    SELECT person_id FROM drug_exposure GROUP BY person_id HAVING count(DISTINCT data_partner_id) >= 2
),
tagged AS (
    SELECT d.*, (pts.person_id IS NOT NULL) AS multi_site
    FROM drug_exposure d LEFT JOIN pts_in_multiple_sites pts ON d.person_id = pts.person_id
),
within_site AS (
    SELECT multi_site, count(*) AS n_rows
    FROM tagged d
    GROUP BY d.multi_site, d.data_partner_id, d.person_id, d.drug_concept_id, d.drug_exposure_start_date,
        date_trunc('MINUTE', d.drug_exposure_start_datetime),
        NULLIF(d.drug_type_concept_id, 0),
        d.quantity,
        d.refills,
        d.days_supply,
        NULLIF(trim(d.sig), ''),
        NULLIF(d.route_concept_id, 0),
        NULLIF(trim(d.stop_reason), ''),
        NULLIF(trim(d.lot_number), '')
)
SELECT multi_site,
    sum(n_rows) AS rows_total,
    sum(n_rows) - count(*) AS within_site_duplicate_rows,
    round(100.0 * (sum(n_rows) - count(*)) / sum(n_rows), 3) AS pct_within_site_duplicates
FROM within_site
GROUP BY multi_site;
