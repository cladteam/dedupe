-- ============================================================
-- Author         : Emily Pfaff
-- Date Created   : 12/8/26
-- OMOP Version   : 5.3.1
-- Purpose        : Diagnostics for deduplicate_procedure_occurrence.sql. Read-only.
--                  Run SETUP first, then any numbered query. On billions of rows, change the temp view
--                  to CREATE OR REPLACE TABLE ... AS so it is computed once.
-- ============================================================

-- SETUP: the same groups the dedup script builds, with row counts and raw datetimes kept for diagnostics
CREATE OR REPLACE TEMP VIEW dx_proc_groups AS
WITH pts_in_multiple_sites AS (
    SELECT person_id FROM procedure_occurrence
    GROUP BY person_id HAVING count(DISTINCT data_partner_id) >= 2
)
SELECT
    p.person_id, p.procedure_concept_id, p.procedure_date,
    NULLIF(p.procedure_type_concept_id, 0) AS type_norm,
    NULLIF(p.modifier_concept_id, 0) AS modifier_norm,
    NULLIF(p.quantity, 0) AS quantity_norm,
    collect_set(CAST(p.data_partner_id AS STRING)) AS site_set,
    MIN(p.procedure_occurrence_id) AS group_id,
    count(*) AS n_rows
FROM procedure_occurrence p JOIN pts_in_multiple_sites m ON p.person_id = m.person_id
GROUP BY p.person_id, p.procedure_concept_id, p.procedure_date,
    NULLIF(p.procedure_type_concept_id, 0), NULLIF(p.modifier_concept_id, 0), NULLIF(p.quantity, 0);


-- ############################################################
-- P0. Impact of the type override (rule 3)
-- ############################################################
--absorbed_adding_new_site is the number that justifies the override: absorbed groups whose site is NOT
--already among the real-type survivors.
WITH r AS (
    SELECT
        type_norm, site_set, n_rows,
        MAX(CASE WHEN type_norm IS NOT NULL THEN 1 ELSE 0 END) OVER w AS has_real_type,
        size(collect_set(type_norm) OVER w) AS n_real_types,
        flatten(collect_list(CASE WHEN type_norm IS NOT NULL THEN site_set END) OVER w) AS real_type_sites
    FROM dx_proc_groups
    WINDOW w AS (PARTITION BY person_id, procedure_concept_id, procedure_date, modifier_norm, quantity_norm)
),
flagged AS (SELECT *, (type_norm IS NULL AND has_real_type = 1) AS absorbed FROM r)
SELECT
    sum(n_rows)                                                        AS multisite_rows,
    count(*)                                                           AS groups_after_exact_match,
    sum(CASE WHEN absorbed THEN 1 ELSE 0 END)                          AS groups_absorbed_by_override,
    count(*) - sum(CASE WHEN absorbed THEN 1 ELSE 0 END)               AS groups_after_override,
    sum(CASE WHEN absorbed AND n_real_types > 1 THEN 1 ELSE 0 END)     AS absorbed_ambiguous_multi_type,
    sum(CASE WHEN absorbed AND size(array_except(site_set, real_type_sites)) > 0
             THEN 1 ELSE 0 END)                                        AS absorbed_adding_new_site
FROM flagged;


-- ############################################################
-- P1. Same-day repeats collapsed because datetime is ignored
-- ############################################################
--Groups where ONE site sent two or more rows at different times (to the minute) on the same day.
--Those are probably the procedure genuinely done more than once that day (e.g. repeat imaging),
--and the dedup collapses them. Sites that send no times will show nothing here even if they have repeats.
WITH pts_in_multiple_sites AS (
    SELECT person_id FROM procedure_occurrence
    GROUP BY person_id HAVING count(DISTINCT data_partner_id) >= 2
),
per_site AS (
    SELECT p.data_partner_id AS site, count(*) AS n_rows
    FROM procedure_occurrence p JOIN pts_in_multiple_sites m ON p.person_id = m.person_id
    GROUP BY p.data_partner_id, p.person_id, p.procedure_concept_id, p.procedure_date,
        NULLIF(p.procedure_type_concept_id, 0), NULLIF(p.modifier_concept_id, 0), NULLIF(p.quantity, 0)
    HAVING count(DISTINCT date_trunc('MINUTE', p.procedure_datetime)) > 1
)
SELECT site, count(*) AS groups_with_distinct_times, sum(n_rows) AS rows_in_those_groups
FROM per_site
GROUP BY site
ORDER BY groups_with_distinct_times DESC;


-- ############################################################
-- P2. What an override on modifier / quantity would add (only type is overridden today)
-- ############################################################
--Counts groups that would be absorbed ONLY if unknown (0/NULL) modifier or quantity were also overridden,
--on top of today's type override, using the same logic as the condition script.
--The fills_ columns can sum to more than the total: one override can fill several fields.
--If these numbers are large, the same procedure is surviving twice when one site leaves a field blank.
WITH absorptions AS (
    SELECT d.group_id AS absorbed_group_id, d.site_set,
        flatten(collect_list(w.site_set)) AS survivor_sites,
        max(CASE WHEN d.modifier_norm IS NULL AND w.modifier_norm IS NOT NULL THEN 1 ELSE 0 END) AS fills_modifier,
        max(CASE WHEN d.quantity_norm IS NULL AND w.quantity_norm IS NOT NULL THEN 1 ELSE 0 END) AS fills_quantity
    FROM (SELECT * FROM dx_proc_groups
          WHERE type_norm IS NULL OR modifier_norm IS NULL OR quantity_norm IS NULL) d
    JOIN dx_proc_groups w
        ON  d.person_id = w.person_id
        AND d.procedure_date = w.procedure_date
        AND d.procedure_concept_id = w.procedure_concept_id
    WHERE (d.type_norm IS NULL OR d.type_norm = w.type_norm)
      AND (d.modifier_norm IS NULL OR d.modifier_norm = w.modifier_norm)
      AND (d.quantity_norm IS NULL OR d.quantity_norm = w.quantity_norm)
      AND (   (d.type_norm IS NULL AND w.type_norm IS NOT NULL)
           OR (d.modifier_norm IS NULL AND w.modifier_norm IS NOT NULL)
           OR (d.quantity_norm IS NULL AND w.quantity_norm IS NOT NULL))
    GROUP BY d.group_id, d.site_set
)
SELECT
    (SELECT count(*) FROM dx_proc_groups)                                     AS groups_after_exact_match,
    count(*)                                                                  AS extra_groups_absorbed,
    sum(fills_modifier)                                                       AS override_fills_modifier,
    sum(fills_quantity)                                                       AS override_fills_quantity,
    sum(CASE WHEN size(array_except(site_set, survivor_sites)) > 0 THEN 1 ELSE 0 END) AS adding_a_new_site
FROM absorptions
WHERE fills_modifier = 1 OR fills_quantity = 1;


-- ############################################################
-- P3. Quantity NULL vs 1
-- ############################################################
--Many ETLs leave quantity NULL when it is 1. Counts blocks where one group has quantity 0/NULL and another
--has quantity exactly 1, with everything else equal and at least two sites involved. These stay separate today.
WITH blocks AS (
    SELECT
        max(CASE WHEN quantity_norm IS NULL THEN 1 ELSE 0 END) AS has_null_qty,
        max(CASE WHEN quantity_norm = 1 THEN 1 ELSE 0 END)     AS has_qty_1,
        size(array_distinct(flatten(collect_list(site_set))))  AS n_sites
    FROM dx_proc_groups
    GROUP BY person_id, procedure_concept_id, procedure_date, type_norm, modifier_norm
)
SELECT count(*) AS blocks_with_null_and_1_qty_across_sites
FROM blocks
WHERE has_null_qty = 1 AND has_qty_1 = 1 AND n_sites >= 2;


-- ############################################################
-- P4. Same procedure, same day, different real type concepts across sites
-- ############################################################
WITH blocks AS (
    SELECT
        array_sort(collect_set(type_norm)) AS real_types,
        array_distinct(flatten(collect_list(site_set))) AS sites
    FROM dx_proc_groups
    GROUP BY person_id, procedure_date, procedure_concept_id
)
SELECT
    sum(CASE WHEN size(sites) >= 2 THEN 1 ELSE 0 END)                           AS blocks_reported_by_2plus_sites,
    sum(CASE WHEN size(sites) >= 2 AND size(real_types) >= 2 THEN 1 ELSE 0 END) AS blocks_with_conflicting_types,
    round(100.0 * sum(CASE WHEN size(sites) >= 2 AND size(real_types) >= 2 THEN 1 ELSE 0 END)
          / nullif(sum(CASE WHEN size(sites) >= 2 THEN 1 ELSE 0 END), 0), 2)      AS pct_conflicting
FROM blocks;
