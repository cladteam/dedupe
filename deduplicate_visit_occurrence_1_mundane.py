from pyspark.sql import functions as F
from pyspark.sql.functions import * 

@transform_pandas(
    Output(rid="ri.foundry.main.dataset.c8cf58e2-7444-44da-b097-4c13749a5f79"),
    filtered_visit_occurrence_table=Input(rid="ri.foundry.main.dataset.92939247-0a1f-42fc-bef7-ce065370e908"),
    visit_concept_name_dictionary_with_count=Input(rid="ri.foundry.main.dataset.4b2ba378-79aa-4943-8a7e-059790b33404")
)
def deduplication_of_visit_occurrence_table(filtered_visit_occurrence_table, visit_concept_name_dictionary_with_count):
    ## input is the visit_occurrence table
    df_visit = filtered_visit_occurrence_table
    
    ## Add one more layer for the merging regarding the visit_count
    df_heir = visit_concept_name_dictionary_with_count
    ## remove visit_concept_name Null or "No matching concept"
    df_heir = df_heir.filter(F.col("visit_concept_name").isNotNull())\
                        .filter(F.col("visit_concept_name") != "No matching concept")
    ## join the overall_visit_count to the visit_occurrence table. 
    df_join = df_visit.join(df_heir, "visit_concept_name", "left")
    
    ## Set the heirarchy by the order of inpatient hospitalization, ED, and the rest
    df_join = df_join.withColumn(
        "inpatient_priority",
            F.when(F.col("visit_concept_name") == "Inpatient Hospital", lit(1))
            .when(F.col("visit_concept_name") == "Inpatient Visit", lit(2))
            .when(F.col("visit_concept_name") == "Emergency Room and Inpatient Visit", lit(3))
            .when(F.col("visit_concept_name") == "Emergency Room - Hospital", lit(4))
            .when(F.col("visit_concept_name") == "Emergency Room Visit", lit(5))
            .otherwise(lit(6))
            )

    ## Here we are trying to prevent edge cases where two visits' end or start timestamps are just couple seconds apart. 
    ## solution for here is to round the seconds into the closest minute; make two columns - one is "visit_start_datetime_round_to_min" and "visit_end_datetime_round_to_min"
    df_join = df_join.withColumn(
        "visit_start_datetime_round_to_min", 
        (F.round(F.unix_timestamp("visit_start_datetime") / 60) * 60).cast("timestamp")
        ).withColumn(
        "visit_end_datetime_round_to_min", 
        (F.round(F.unix_timestamp("visit_end_datetime") / 60) * 60).cast("timestamp")
        )

    ## Mundane merge with "person_id", "visit_start_datetime", and "visit_end_datetime"
    df_merged = df_join.groupBy("person_id", "visit_start_datetime_round_to_min", "visit_end_datetime_round_to_min").agg(
        ## decide which visit_occurrence_id to be the anchor for the mundane merge.        
        F.min(
            F.struct(
            F.col("inpatient_priority"), ## Tier1. Inpatient > ED > rest
            (-F.coalesce(F.col("overall_visit_count"), F.lit(0))).alias("neg_count"), ## Tier 2. among "rest" higher overall count will win. 
            F.col("visit_occurrence_id") ## Tier 3. whichever smallest visit_occurrence_id will win
            )
        # check the example at the bottom
        )["visit_occurrence_id"].alias("anchor_visit_occurrence_id"),
        ## collect the list of the visit_occurrence_id after the mundane merge.
        F.collect_list("visit_occurrence_id").alias("All_visits"),
        ## count how many visits attached to this anchor
        F.countDistinct(F.col("visit_occurrence_id")).alias("count_of_visits"),
        ## check all the combination of "visit_concept_name" and "source"
        F.collect_set("visit_concept_name").alias("visit_concepts"),
        ## count how many unique "visit_concept_name" in the mundane merge.
        F.countDistinct(F.col("visit_concept_name")).cast("integer").alias("count_unique_visit_concept_name")
    )

    ## join the original visit_concept_name for the "anchor_visit_occurrence_id"
    df_merged = df_merged.join(
        df_visit.selectExpr("visit_occurrence_id as anchor_visit_occurrence_id", "visit_concept_name"),
        on = "anchor_visit_occurrence_id",
        how = "left"
    )

    return df_merged

    ### Heriarchical mundane merge examples; how struct create the tier system. 
    # Example 1.
        # 1234	{"inpatient_priority":6,"neg_count":-21963601,"visit_occurrence_id":1234}
        # 1235	{"inpatient_priority":1,"neg_count":-5146928,"visit_occurrence_id":1235}
        # this case "1235" will be the anchor_visit_occurrence_id by the tier 1. 
    # Example 2.
        # 1234	{"inpatient_priority":6,"neg_count":-21963601,"visit_occurrence_id":1234}
        # 1236	{"inpatient_priority":6,"neg_count":-29778029,"visit_occurrence_id":1236}
        ## This case "1236" will be the anchor_visit_occurrence_id by the tier 2.
    # Example 3. 
        # 1234	{"inpatient_priority":6,"neg_count":-21963601,"visit_occurrence_id":1234}
        # 1237	{"inpatient_priority":6,"neg_count":-21963601,"visit_occurrence_id":1237}
        ## this case "1234" will be the anchor_visit_occurrence_id by the tier 3. 

@transform_pandas(
    Output(rid="ri.foundry.main.dataset.92939247-0a1f-42fc-bef7-ce065370e908"),
    visit_occurrence=Input(rid="ri.foundry.main.dataset.4647670a-8397-4284-934a-05da1095034f")
)
def filtered_visit_occurrence_table(visit_occurrence):
    # First, we filter data_partner_id that we wanted to process the deduplication. 
    list_of_dp = [700, 800, 900] ## I need to change this list with the new data-partner-id
    df = visit_occurrence.filter(F.col("data_partner_id").isin(list_of_dp))
    # Add column called "source" by the data_partner_id
    df = df.withColumn("source", F.when(F.col("data_partner_id") == 700, lit("v7"))
                                    .when(F.col("data_partner_id") == 800, lit("v8"))
                                        .when(F.col("data_partner_id") == 900, lit("v9")).otherwise(lit(None)))

    return df

@transform_pandas(
    Output(rid="ri.foundry.main.dataset.0e5c3d2b-cfc1-4edb-81bb-52a976efbf60"),
    deduplication_of_visit_occurrence_table=Input(rid="ri.foundry.main.dataset.c8cf58e2-7444-44da-b097-4c13749a5f79"),
    filtered_visit_occurrence_table=Input(rid="ri.foundry.main.dataset.92939247-0a1f-42fc-bef7-ce065370e908")
)
def mundane_merged_visit_occurrence(deduplication_of_visit_occurrence_table, filtered_visit_occurrence_table):
    df_merged = deduplication_of_visit_occurrence_table.selectExpr("anchor_visit_occurrence_id as visit_occurrence_id","person_id","visit_start_datetime","visit_end_datetime")
    
    ## grab the original visit_occurrence table and join information to the mundane_merged_visit_occurrence table
    mundane_merged_visit_occurrence = df_merged.join(filtered_visit_occurrence_table, ["visit_occurrence_id","person_id","visit_start_datetime","visit_end_datetime"], "inner")

    return mundane_merged_visit_occurrence

@transform_pandas(
    Output(rid="ri.foundry.main.dataset.4b2ba378-79aa-4943-8a7e-059790b33404"),
    filtered_visit_occurrence_table=Input(rid="ri.foundry.main.dataset.92939247-0a1f-42fc-bef7-ce065370e908")
)
def visit_concept_name_dictionary_with_count(filtered_visit_occurrence_table):
    df = filtered_visit_occurrence_table
    ## count overall visit_concept_name and make hierarchical_dictionary_for_deduplication
    df_count = df.groupBy("visit_concept_name").agg(F.count("visit_occurrence_id").cast("integer").alias("overall_visit_count"))

    return df_count

