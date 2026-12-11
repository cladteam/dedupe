-- ============================================================
-- Author         : Emily Pfaff
-- Date Created   : 12/8/26
-- OMOP Version   : 5.3.1
-- Purpose        : Diagnostics for deduplicate_drug_exposure.sql. Read-only.
--                  Run SETUP first, then any numbered query. On billions of rows, change the temp views
--                  to CREATE OR REPLACE TABLE ... AS so they are computed once.
--                  Normalization matches the dedup script exactly.
-- ============================================================

-- SETUP
CREATE OR REPLACE TEMP VIEW dx_drug_multi AS
WITH pts_in_multiple_sites AS (
    SELECT person_id FROM drug_exposure
    GROUP BY person_id HAVING count(DISTINCT data_partner_id) >= 2
)
SELECT
    d.drug_exposure_id, d.person_id, CAST(d.data_partner_id AS STRING) AS site,
    d.drug_concept_id, d.drug_exposure_start_date,
    date_trunc('MINUTE', d.drug_exposure_start_datetime) AS datetime_norm,
    NULLIF(d.drug_type_concept_id, 0) AS type_norm,
    NULLIF(trim(d.stop_reason), '') AS stop_norm,
    d.refills AS refills_norm,
    NULLIF(d.quantity, 0) AS quantity_norm,
    NULLIF(d.days_supply, 0) AS days_norm,
    NULLIF(trim(d.sig), '') AS sig_norm,
    NULLIF(d.route_concept_id, 0) AS route_norm,
    NULLIF(trim(d.lot_number), '') AS lot_norm
FROM drug_exposure d JOIN pts_in_multiple_sites p ON d.person_id = p.person_id;

CREATE OR REPLACE TEMP VIEW dx_drug_groups AS
SELECT
    person_id, drug_concept_id, drug_exposure_start_date, datetime_norm,
    type_norm, stop_norm, refills_norm, quantity_norm, days_norm, sig_norm, route_norm, lot_norm,
    collect_set(site) AS site_set,
    MIN(drug_exposure_id) AS group_id,
    count(*) AS n_rows
FROM dx_drug_multi
GROUP BY person_id, drug_concept_id, drug_exposure_start_date, datetime_norm,
    type_norm, stop_norm, refills_norm, quantity_norm, days_norm, sig_norm, route_norm, lot_norm;

--the absorption pairs, exactly as in the dedup script, plus which fields each one fills in
CREATE OR REPLACE TEMP VIEW dx_drug_absorptions AS
SELECT
    d.group_id AS absorbed_group_id, w.group_id AS surviving_group_id,
    CASE WHEN d.type_norm     IS NULL AND w.type_norm     IS NOT NULL THEN 1 ELSE 0 END AS f_type,
    CASE WHEN d.stop_norm     IS NULL AND w.stop_norm     IS NOT NULL THEN 1 ELSE 0 END AS f_stop,
    CASE WHEN d.refills_norm  IS NULL AND w.refills_norm  IS NOT NULL THEN 1 ELSE 0 END AS f_refills,
    CASE WHEN d.quantity_norm IS NULL AND w.quantity_norm IS NOT NULL THEN 1 ELSE 0 END AS f_quantity,
    CASE WHEN d.days_norm     IS NULL AND w.days_norm     IS NOT NULL THEN 1 ELSE 0 END AS f_days,
    CASE WHEN d.sig_norm      IS NULL AND w.sig_norm      IS NOT NULL THEN 1 ELSE 0 END AS f_sig,
    CASE WHEN d.route_norm    IS NULL AND w.route_norm    IS NOT NULL THEN 1 ELSE 0 END AS f_route,
    CASE WHEN d.lot_norm      IS NULL AND w.lot_norm      IS NOT NULL THEN 1 ELSE 0 END AS f_lot
FROM dx_drug_groups d JOIN dx_drug_groups w
    ON  d.person_id = w.person_id
    AND d.drug_concept_id = w.drug_concept_id
    AND d.drug_exposure_start_date = w.drug_exposure_start_date
    AND d.datetime_norm <=> w.datetime_norm
WHERE (d.type_norm     IS NULL OR d.type_norm     = w.type_norm)
  AND (d.stop_norm     IS NULL OR d.stop_norm     = w.stop_norm)
  AND (d.refills_norm  IS NULL OR d.refills_norm  = w.refills_norm)
  AND (d.quantity_norm IS NULL OR d.quantity_norm = w.quantity_norm)
  AND (d.days_norm     IS NULL OR d.days_norm     = w.days_norm)
  AND (d.sig_norm      IS NULL OR d.sig_norm      = w.sig_norm)
  AND (d.route_norm    IS NULL OR d.route_norm    = w.route_norm)
  AND (d.lot_norm      IS NULL OR d.lot_norm      = w.lot_norm)
  AND (   (d.type_norm     IS NULL AND w.type_norm     IS NOT NULL)
       OR (d.stop_norm     IS NULL AND w.stop_norm     IS NOT NULL)
       OR (d.refills_norm  IS NULL AND w.refills_norm  IS NOT NULL)
       OR (d.quantity_norm IS NULL AND w.quantity_norm IS NOT NULL)
       OR (d.days_norm     IS NULL AND w.days_norm     IS NOT NULL)
       OR (d.sig_norm      IS NULL AND w.sig_norm      IS NOT NULL)
       OR (d.route_norm    IS NULL AND w.route_norm    IS NOT NULL)
       OR (d.lot_norm      IS NULL AND w.lot_norm      IS NOT NULL));


-- ############################################################
-- DR1. Impact of the overrides (rule 2)
-- ############################################################
--fills_<field> = absorbed groups where the override filled in that field (one absorption can fill several,
--so these can sum to more than the total). absorbed_adding_new_site is what justifies the override.
WITH absorbed AS (SELECT DISTINCT absorbed_group_id FROM dx_drug_absorptions),
--for each absorbed group: the fields it gets filled on, how many FINAL survivors it is credited to, and their sites
credit AS (
    SELECT a.absorbed_group_id,
        count(*) AS n_final_survivors,
        flatten(collect_list(g.site_set)) AS survivor_sites,
        max(f_type) f_type, max(f_stop) f_stop, max(f_refills) f_refills, max(f_quantity) f_quantity,
        max(f_days) f_days, max(f_sig) f_sig, max(f_route) f_route, max(f_lot) f_lot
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
    (SELECT sum(n_rows) FROM dx_drug_groups)                               AS multisite_rows,
    (SELECT count(*) FROM dx_drug_groups)                                  AS groups_after_rule1,
    count(*)                                                               AS groups_absorbed_by_override,
    (SELECT count(*) FROM dx_drug_groups) - count(*)                       AS groups_after_rule2,
    sum(CASE WHEN n_final_survivors > 1 THEN 1 ELSE 0 END)                 AS absorbed_ambiguous,
    sum(CASE WHEN adds_new_site THEN 1 ELSE 0 END)                         AS absorbed_adding_new_site,
    sum(f_type) fills_type, sum(f_stop) fills_stop_reason, sum(f_refills) fills_refills,
    sum(f_quantity) fills_quantity, sum(f_days) fills_days_supply, sum(f_sig) fills_sig,
    sum(f_route) fills_route, sum(f_lot) fills_lot_number
FROM detail;


-- ############################################################
-- DR2. Which fields keep cross-site rows apart
-- ############################################################
--Blocks = person + drug + start date + datetime (the rows that COULD be the same exposure), reported by 2+ sites.
--For each field: how many of those blocks contain two or more different REAL values. A field with a high count
--is stopping merges. Free-text fields (sig, stop_reason) are the ones to watch: different wording of the same
--instruction counts as a conflict.
WITH blocks AS (
    SELECT
        size(array_distinct(flatten(collect_list(site_set)))) AS n_sites,
        size(collect_set(type_norm)) AS n_type, size(collect_set(stop_norm)) AS n_stop,
        size(collect_set(refills_norm)) AS n_refills, size(collect_set(quantity_norm)) AS n_quantity,
        size(collect_set(days_norm)) AS n_days, size(collect_set(sig_norm)) AS n_sig,
        size(collect_set(route_norm)) AS n_route, size(collect_set(lot_norm)) AS n_lot
    FROM dx_drug_groups
    GROUP BY person_id, drug_concept_id, drug_exposure_start_date, datetime_norm
)
SELECT
    count(*) AS blocks_reported_by_2plus_sites,
    sum(CASE WHEN n_type > 1 THEN 1 ELSE 0 END)     AS conflicting_type,
    sum(CASE WHEN n_stop > 1 THEN 1 ELSE 0 END)     AS conflicting_stop_reason,
    sum(CASE WHEN n_refills > 1 THEN 1 ELSE 0 END)  AS conflicting_refills,
    sum(CASE WHEN n_quantity > 1 THEN 1 ELSE 0 END) AS conflicting_quantity,
    sum(CASE WHEN n_days > 1 THEN 1 ELSE 0 END)     AS conflicting_days_supply,
    sum(CASE WHEN n_sig > 1 THEN 1 ELSE 0 END)      AS conflicting_sig,
    sum(CASE WHEN n_route > 1 THEN 1 ELSE 0 END)    AS conflicting_route,
    sum(CASE WHEN n_lot > 1 THEN 1 ELSE 0 END)      AS conflicting_lot_number
FROM blocks
WHERE n_sites >= 2;


-- ############################################################
-- DR3. Crossed unknowns (rule 3): compatible pairs that both survive
-- ############################################################
--Pairs of surviving groups in the same block that never conflict on a real value, but where neither fills in
--everything the other is missing (e.g. one has route but no sig, the other has sig but no route).
--With eight overridable fields this can be common; if it is, rule 3 is leaving many cross-site duplicates in.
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
  AND (a.stop_norm     IS NULL OR b.stop_norm     IS NULL OR a.stop_norm     = b.stop_norm)
  AND (a.refills_norm  IS NULL OR b.refills_norm  IS NULL OR a.refills_norm  = b.refills_norm)
  AND (a.quantity_norm IS NULL OR b.quantity_norm IS NULL OR a.quantity_norm = b.quantity_norm)
  AND (a.days_norm     IS NULL OR b.days_norm     IS NULL OR a.days_norm     = b.days_norm)
  AND (a.sig_norm      IS NULL OR b.sig_norm      IS NULL OR a.sig_norm      = b.sig_norm)
  AND (a.route_norm    IS NULL OR b.route_norm    IS NULL OR a.route_norm    = b.route_norm)
  AND (a.lot_norm      IS NULL OR b.lot_norm      IS NULL OR a.lot_norm      = b.lot_norm);


-- ############################################################
-- DR4. Date-only rows next to timed rows
-- ############################################################
--Same person + drug + start date, reported by 2+ sites, where one site sent no datetime and another did.
--These never merge under the current rules (date-only rows match only date-only rows). Dispensing records are
--often date-only while administrations carry a time, so check drug_type alongside this.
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
-- DR5. Cross-site hour offsets (the timezone check, as in measurement M2)
-- ############################################################
--Rows with the same person + drug at the same minute-of-hour, 0-14 hours apart, by site pair and signed offset
--(site_b time minus site_a time). A spike at one offset for one site pair suggests a timezone shift at a site.
--Matching here is on drug only, ignoring the other fields, to find candidates. Set the sample percentage lower
--on the full table: this is a self-join.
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
    WHERE (a.site < b.site OR (a.site = b.site AND a.drug_exposure_id < b.drug_exposure_id))
      AND abs(unix_timestamp(b.datetime_norm) - unix_timestamp(a.datetime_norm)) <= 14 * 3600
)
SELECT site_a, site_b, (site_a = site_b) AS same_site, offset_hours, count(*) AS n_pairs
FROM pairs
GROUP BY site_a, site_b, offset_hours
ORDER BY site_a, site_b, n_pairs DESC;
