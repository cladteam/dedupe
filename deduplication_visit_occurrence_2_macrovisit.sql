

@transform_pandas(
    Output(rid="ri.foundry.main.dataset.a2460425-af97-499d-a1ef-b047e8f88157"),
    merging_intervals=Input(rid="ri.foundry.main.dataset.591a6ab4-3904-404c-8ffc-15ff5620d243"),
    mundane_merged_visit_occurrence=Input(rid="ri.foundry.main.dataset.0e5c3d2b-cfc1-4edb-81bb-52a976efbf60")
)
with merging_intervals as (
    SELECT
        macrovisit_id,
        person_id,
        macrovisit_start_date,
        macrovisit_end_date
    from
        merging_intervals
)
SELECT  
        v.person_id,
        v.data_partner_id,
        v.visit_occurrence_id,
        v.visit_concept_id,
        merging_intervals.macrovisit_id,
        merging_intervals.macrovisit_start_date,
        merging_intervals.macrovisit_end_date
FROM mundane_merged_visit_occurrence v
LEFT JOIN merging_intervals
ON v.person_id = merging_intervals.person_id
AND v.visit_start_date >= merging_intervals.macrovisit_start_date
AND v.visit_start_date <= merging_intervals.macrovisit_end_date 

@transform_pandas(
    Output(rid="ri.foundry.main.dataset.4b4116b6-4826-4b7f-89d4-827c545103bd"),
    mundane_merged_visit_occurrence=Input(rid="ri.foundry.main.dataset.0e5c3d2b-cfc1-4edb-81bb-52a976efbf60")
)
-- Selects any inpatient (IP) visit by the codes below, 
-- Any OP visit that is exactly 1 day --deprecated
-- Any ER visit that is >= 1 day  --updated to >=2 days
--  These are assumed to be IP visits.
-- These visits will be assembled into the scaffold of the macrovisit.

    -- 262	Emergency Room and Inpatient Visit	
    -- 8717	Inpatient Hospital
    -- 9201	Inpatient Visit		
    -- 32037	Intensive Care	
    -- 581379	Inpatient Critical Care Facility	

    -- inpatient visit, inpatient hospital, emergency room and intensive care

    -- non-inpatient visits that are also referenced
    -- 9203 Emergency room
    -- 9202 Outpatient visit
    -- 581385 Observation room
    -- 8676 Nursing facility
    -- 8756 Outpatient hospital

SELECT *     

FROM mundane_merged_visit_occurrence

WHERE  
    
    -- we only use visits with defined start and end dates in the scaffold
    -- visits with a start date but lacking an end date can still be joined in with the OTHER visits
    -- at the end

    (visit_start_date IS NOT NULL AND visit_end_date IS NOT NULL)

    -- Doc Brown warned us never to time travel
    AND visit_start_date <= visit_end_date
    
    AND

    -- Visit Types that are allowed to be part of the macrovisit scaffold
    (
        -- Any inpatient visit
        visit_concept_id in (9201, 8717, 262, 32037, 581379)
        
      --  OR

        -- A one day Outpatient visit 
        -- It was decided that a 1-day OP visit could be an Overnight procedure
        -- But the very long OP visits are likely an administrative concept and don't reflect actual hospital stays
        -- PJL deprecated this inclusion 6/17/2022
       -- (visit_concept_id = 9202 AND DATEDIFF(visit_end_date,visit_start_date) = 1)

        OR

        -- ER visit >= 2 days
        -- updated from >=1 day to >=2 days PJL 6/19/2022
        (visit_concept_id = 9203 AND DATEDIFF(visit_end_date,visit_start_date) >= 2)

        OR
        --Observation room >=2 days
        (visit_concept_id = 581385 AND DATEDIFF(visit_end_date,visit_start_date) >= 2)

        OR
        --Outpatient Hospital >=2 days
        (visit_concept_id = 8756 AND DATEDIFF(visit_end_date,visit_start_date) >= 2)
    )

@transform_pandas(
    Output(rid="ri.foundry.main.dataset.591a6ab4-3904-404c-8ffc-15ff5620d243"),
    inpatient_microvisits=Input(rid="ri.foundry.main.dataset.4b4116b6-4826-4b7f-89d4-827c545103bd")
)
WITH a AS
(
    SELECT  person_id,
            visit_start_date,
            -- end date of current visit
            visit_end_date,
            -- max end date we've seen so far for this person, ordered by start date
            MAX(visit_end_date) OVER (PARTITION BY person_id ORDER by visit_start_date) AS max_end_date, 
            RANK() OVER (PARTITION BY person_id ORDER by visit_start_date) AS rank_value
    FROM inpatient_microvisits

),

-- Put a gap anytime the current visit starts AFTER the max end date of the last group of visits
b AS
(
    SELECT  *,
            CASE 
                WHEN visit_start_date <= LAG(max_end_date) OVER (PARTITION BY person_id ORDER by visit_start_date) THEN 0
                ELSE 1
            END AS gap
    FROM a
),

-- the SUM(gaps) defines a unique number for each  macrovisit 
c AS
(
    SELECT *,
        SUM(gap) OVER (PARTITION BY person_id ORDER by visit_start_date) AS group_number
        FROM b
)

SELECT  person_id,
        group_number,
        MIN(visit_start_date) AS macrovisit_start_date,
        MAX(visit_end_date)   AS macrovisit_end_date,
        CONCAT(person_id, '_', group_number, '_', ABS(HASH(MIN(visit_start_date)))) AS macrovisit_id

FROM c
GROUP BY person_id, group_number
ORDER BY person_id, group_number

@transform_pandas(
    Output(rid="ri.foundry.main.dataset.15ba3279-a0db-438f-aaca-3f8c5c4ee241"),
    initial_macrovisits_with_microvisits=Input(rid="ri.foundry.main.dataset.a2460425-af97-499d-a1ef-b047e8f88157"),
    mundane_merged_visit_occurrence=Input(rid="ri.foundry.main.dataset.0e5c3d2b-cfc1-4edb-81bb-52a976efbf60")
)
SELECT DISTINCT
        v.*,
        m.macrovisit_id,
        m.macrovisit_start_date,
        m.macrovisit_end_date
FROM mundane_merged_visit_occurrence v
LEFT JOIN  initial_macrovisits_with_microvisits m
ON v.visit_occurrence_id = m.visit_occurrence_id

