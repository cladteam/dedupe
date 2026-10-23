# dedupe
Code to deduplicate rows in OMOP


## Deduplication of visit occurrence table

There will be two step deduplication process for visit-occurrence table.

### 1. Mundane merge deduplication

Mundane merge deduplication will collapse between two or multiple visits by following three columns from the visit-occurrence table. 
    - person_id
    - visit_start_datetime
    - visit_end_datetime

At the end of the mundane merge process we will be able to get the list of the "anchor_visit_occurrence_id" which has three tier system (tie-breaker) to decide where the duplicate visits merge to.

1. First tier: Prioritize non-outpatient visits
    For this matter we prioritize inpatient hospitalization over emergency department visit and any outpatient visit. So if there are multiple visits with multiple visit-types having same visit-start-datetime and visit-end-datetime from same participants then we prioritize the anchor as of inpatient visit. 
    
    First tier priority: Inpatient visit > Emergency department visit > any outpatient visits.

    Example for tier 1.
    Let's say there are two visits (1234, 1235) from same participant (person_id) and visit_start/end_datetime. The visit 1234 is an outpatient visit ("inpatient_priority" is 6) and the visit 1235 is an inpatient visit with "inpatient_pirority" score 1 as following. 
    
    1234	{"inpatient_priority":6,"neg_count":-21963601,"visit_occurrence_id":1234}
    
    1235	{"inpatient_priority":1,"neg_count":-5146928,"visit_occurrence_id":1235}
    
    For this case "1235" will be the anchor_visit_occurrence_id by the tier 1; Inpatient visit over the outpatient visit.  

2. Second tier: Prioritize more common visit type
    If there are multiple visits tied at the first tier then we will priorotize the visit_concept_name that is more common in the data. 

    Example for tier 2.
    Let's say there are two visits (1234, 1236) from same participant (person_id) and visit_start/end_datetime. When visit 1234 and 1236 have same score in "inpatient_priority" with 6 then we are going to compare the second tier. For this we had to compute total number of records for each visit_concept_name to check the commonality of each visit_concept_name. This case, total number of the records from visit_concept_name from visit 1234 is 21,963,601 and 29,778,029 for the visit 1236. 
    
    1234	{"inpatient_priority":6,"neg_count":-21963601,"visit_occurrence_id":1234}
    
    1236	{"inpatient_priority":6,"neg_count":-29778029,"visit_occurrence_id":1236}
    
    For this case "1236" will be the anchor_visit_occurrence_id by the tier 2; more common visit_concept_name over the less common one. 

3. Third tier: Just a tie breaker
    If there are multiple visits tied at the first and second then we will the minimum number among those visit_occurrence_id and use as of anchor

    Example for tier 3. 

    1234	{"inpatient_priority":6,"neg_count":-21963601,"visit_occurrence_id":1234}
    
    1237	{"inpatient_priority":6,"neg_count":-21963601,"visit_occurrence_id":1237}

    this case "1234" will be the anchor_visit_occurrence_id by the tier 3. 


### 2. Macrovisit
The defintion and logic of Macrovisit are from [Leese et al., 2023](https://academic.oup.com/jamia/article-abstract/30/6/1125/7136721). 

