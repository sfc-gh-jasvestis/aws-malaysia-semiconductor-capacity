-- ============================================================================
-- 06_INTELLIGENCE.SQL - search, anomaly detection, semantic view, agent,
-- live-telemetry alert and on-demand refresh DAG.
-- Run with snowflake/run_intelligence.py (substitutes checked __DEMO_DB__ /
-- __DEMO_WH__ / __ALERT_EMAIL__). Requires 00-05, plus 08 (Snowflake only) or
-- aws/setup_aws.py (AWS build) for RAW.LIVE_TELEMETRY.
-- Alerts and tasks are created SUSPENDED; run them with EXECUTE ALERT / EXECUTE TASK.
-- ============================================================================
USE DATABASE __DEMO_DB__;
CREATE SCHEMA IF NOT EXISTS SEARCH;
CREATE SCHEMA IF NOT EXISTS APP;

-- ---------- Synthetic capacity-constraint SOP corpus (clearly synthetic SOPs) ----------
CREATE OR REPLACE TABLE SEARCH.CAPACITY_DOCS AS
WITH causes AS (
  SELECT DISTINCT r.ROOT_CAUSE, g.CATEGORY
  FROM RAW.GROUP_DAILY r JOIN RAW.TOOL_GROUPS g ON g.ID = r.ENTITY_ID
  WHERE r.ROOT_CAUSE IS NOT NULL AND r.CONSTRAINT_COUNT > 0
)
SELECT
  'SOP-' || LPAD(ROW_NUMBER() OVER (ORDER BY CATEGORY, ROOT_CAUSE)::VARCHAR, 3, '0') AS DOC_ID,
  'SOP' AS DOC_TYPE,
  CATEGORY,
  ROOT_CAUSE,
  CATEGORY || ' - ' || ROOT_CAUSE || ' capacity response' AS TITLE,
  'Synthetic demo SOP. Process step: ' || CATEGORY || '. Constraint cause: ' || ROOT_CAUSE || '. '
  || 'Step 1: log the constraint in the dispatch system, re-sequence the queue by committed ship date and notify the area capacity planner. '
  || 'Step 2: ' || CASE
       WHEN ROOT_CAUSE ILIKE '%scanner%' OR ROOT_CAUSE ILIKE '%beamline%' OR ROOT_CAUSE ILIKE '%unscheduled%' THEN 'move qualified recipes to the backup chambers in the group and request an equipment engineer estimate for return to production.'
       WHEN ROOT_CAUSE ILIKE '%reticle%' THEN 'check reticle location and inspection status, and pull forward lots that use reticles already on the tool.'
       WHEN ROOT_CAUSE ILIKE '%overlay%' THEN 'run the overlay qualification wafers, release the tool for non-critical layers first and hold critical layers until results pass.'
       WHEN ROOT_CAUSE ILIKE '%seasoning%' OR ROOT_CAUSE ILIKE '%clean%' THEN 'compare the seasoning or clean duration with the planned window and split the next PM so that one chamber stays in production.'
       WHEN ROOT_CAUSE ILIKE '%hot-lot%' THEN 'limit hot lots to the agreed share of group capacity and confirm priority changes with the planning lead.'
       WHEN ROOT_CAUSE ILIKE '%precursor%' OR ROOT_CAUSE ILIKE '%slurry%' THEN 'confirm chemical stock and delivery time with the materials team and switch to the qualified alternate supply line if available.'
       WHEN ROOT_CAUSE ILIKE '%pad%' THEN 'stagger pad changes across polishers so that no more than one polisher in the group is down at a time.'
       WHEN ROOT_CAUSE ILIKE '%furnace%' THEN 'build full furnace batches from the queue, and release a partial batch only when committed lots would otherwise miss their date.'
       WHEN ROOT_CAUSE ILIKE '%power%' THEN 'confirm facility power status, follow the restart sequence and requalify tools before dispatch resumes.'
       ELSE 'inspect the affected tool, record the lost hours and escalate to the area manager if recovery exceeds one shift.'
     END
  || ' Step 3: if the throughput gap stays above 5% or the queue exceeds 250 wafers after recovery, raise the group to the daily capacity review. '
  || 'Step 4: record the root cause, lost tool hours and the wafer-move shortfall in the capacity log.' AS CONTENT
FROM causes;

CREATE OR REPLACE CORTEX SEARCH SERVICE SEARCH.CAPACITY_SOP_SEARCH
  ON CONTENT
  ATTRIBUTES CATEGORY, ROOT_CAUSE
  WAREHOUSE = __DEMO_WH__
  TARGET_LAG = '7 days'
AS (SELECT DOC_ID, TITLE, CATEGORY, ROOT_CAUSE, CONTENT FROM SEARCH.CAPACITY_DOCS);

-- ---------- Throughput gap anomaly detection (train first 75 days, detect last 15) ----------
CREATE OR REPLACE VIEW ML.THROUGHPUT_GAP_SERIES AS
SELECT ENTITY_ID, EVENT_DATE::TIMESTAMP_NTZ AS TS, THROUGHPUT_GAP_PCT::FLOAT AS THROUGHPUT_GAP
FROM RAW.GROUP_DAILY;
CREATE OR REPLACE VIEW ML.THROUGHPUT_GAP_TRAIN AS
SELECT * FROM ML.THROUGHPUT_GAP_SERIES WHERE TS < (SELECT DATEADD(day, -15, MAX(TS)) FROM ML.THROUGHPUT_GAP_SERIES);
CREATE OR REPLACE VIEW ML.THROUGHPUT_GAP_DETECT AS
SELECT * FROM ML.THROUGHPUT_GAP_SERIES WHERE TS >= (SELECT DATEADD(day, -15, MAX(TS)) FROM ML.THROUGHPUT_GAP_SERIES);

CREATE OR REPLACE SNOWFLAKE.ML.ANOMALY_DETECTION ML.THROUGHPUT_GAP_ANOMALY_MODEL(
  INPUT_DATA => SYSTEM$REFERENCE('VIEW', 'ML.THROUGHPUT_GAP_TRAIN'),
  SERIES_COLNAME => 'ENTITY_ID', TIMESTAMP_COLNAME => 'TS', TARGET_COLNAME => 'THROUGHPUT_GAP',
  LABEL_COLNAME => '');

CREATE OR REPLACE TABLE ML.THROUGHPUT_GAP_ANOMALIES AS
SELECT SERIES::VARCHAR AS ENTITY_ID, TS::DATE AS EVENT_DATE, Y AS THROUGHPUT_GAP, FORECAST AS EXPECTED,
       LOWER_BOUND, UPPER_BOUND, IS_ANOMALY, PERCENTILE
FROM TABLE(ML.THROUGHPUT_GAP_ANOMALY_MODEL!DETECT_ANOMALIES(
  INPUT_DATA => SYSTEM$REFERENCE('VIEW', 'ML.THROUGHPUT_GAP_DETECT'),
  SERIES_COLNAME => 'ENTITY_ID', TIMESTAMP_COLNAME => 'TS', TARGET_COLNAME => 'THROUGHPUT_GAP'));

-- ---------- Semantic view ----------
CREATE OR REPLACE SEMANTIC VIEW APP.CAPACITY_ANALYTICS
  TABLES (
    tgroups AS CURATED.PERFORMANCE_SUMMARY PRIMARY KEY (ENTITY_ID)
      COMMENT = 'One row per fab tool group, 90-day totals',
    risk AS ML.CONSTRAINT_RISK_SCORES PRIMARY KEY (ENTITY_ID)
      COMMENT = 'Latest next-7-day capacity constraint probability per tool group',
    causes AS CURATED.CONSTRAINT_CAUSES PRIMARY KEY (ROOT_CAUSE)
      COMMENT = 'Capacity constraints by root cause, 90 days',
    daily AS CURATED.TREND_ANALYSIS PRIMARY KEY (METRIC_DATE)
      COMMENT = 'Network-wide totals per day'
  )
  RELATIONSHIPS (risk_group AS risk (ENTITY_ID) REFERENCES tgroups)
  FACTS (
    tgroups.moves_f AS WAFER_MOVES,
    tgroups.committed_f AS COMMITTED_MOVES,
    tgroups.arrivals_f AS WIP_ARRIVALS,
    tgroups.queue_f AS QUEUE_HOURS,
    tgroups.constraints_f AS CONSTRAINT_COUNT,
    tgroups.downtime_hours_f AS DOWNTIME_HOURS,
    tgroups.operating_hours_f AS OPERATING_HOURS,
    tgroups.planned_hours_f AS PLANNED_HOURS,
    risk.constraint_prob_f AS CONSTRAINT_PROB_7D,
    causes.cause_constraints_f AS CONSTRAINT_COUNT,
    causes.cause_shortfall_f AS MOVES_SHORTFALL,
    causes.cause_hours_f AS DOWNTIME_HOURS,
    daily.day_moves_f AS WAFER_MOVES,
    daily.day_committed_f AS COMMITTED_MOVES,
    daily.day_constraints_f AS CONSTRAINT_COUNT
  )
  DIMENSIONS (
    tgroups.group_id AS ENTITY_ID WITH SYNONYMS = ('entities', 'tool group', 'toolset', 'equipment group'),
    tgroups.group_name AS ENTITY_NAME,
    tgroups.site AS REGION WITH SYNONYMS = ('fab', 'site', 'region', 'city') COMMENT = 'Malaysian city of the fab (fictional fabs)',
    tgroups.group_type AS CATEGORY WITH SYNONYMS = ('process step', 'area', 'module') COMMENT = 'Photolithography, Plasma Etch, Thin Film, CMP, or Diffusion and Implant',
    risk.risk_band AS RISK_BAND COMMENT = 'High >= 0.5, Medium >= 0.25, else Low',
    risk.scored_as_of AS SCORED_AS_OF,
    causes.root_cause AS ROOT_CAUSE,
    daily.metric_date AS METRIC_DATE
  )
  METRICS (
    tgroups.group_count AS COUNT(tgroups.group_id) WITH SYNONYMS = ('number of entities', 'entity count', 'number of tool groups'),
    tgroups.overall_moves_attainment_pct AS 100 * SUM(tgroups.moves_f) / NULLIF(SUM(tgroups.committed_f), 0)
      COMMENT = 'Wafer moves completed / wafer moves committed in the plan',
    tgroups.total_wafer_moves AS SUM(tgroups.moves_f),
    tgroups.capacity_constraints AS SUM(tgroups.constraints_f) WITH SYNONYMS = ('constraints', 'capacity events', 'bottleneck events'),
    tgroups.avg_queue_hours_per_wafer AS SUM(tgroups.queue_f) / NULLIF(SUM(tgroups.arrivals_f), 0)
      COMMENT = 'Queue hours per wafer arriving at the group',
    tgroups.total_wip_arrivals AS SUM(tgroups.arrivals_f) WITH SYNONYMS = ('arrivals', 'wafers arriving', 'WIP'),
    tgroups.group_availability_pct AS 100 * SUM(tgroups.operating_hours_f) / NULLIF(SUM(tgroups.planned_hours_f), 0),
    tgroups.total_lost_hours AS SUM(tgroups.downtime_hours_f),
    risk.avg_constraint_prob AS AVG(risk.constraint_prob_f),
    causes.cause_constraints AS SUM(causes.cause_constraints_f),
    causes.cause_moves_shortfall AS SUM(causes.cause_shortfall_f),
    causes.cause_lost_hours AS SUM(causes.cause_hours_f),
    daily.daily_moves_attainment_pct AS 100 * SUM(daily.day_moves_f) / NULLIF(SUM(daily.day_committed_f), 0),
    daily.daily_constraints AS SUM(daily.day_constraints_f)
  )
  COMMENT = 'Synthetic Malaysia wafer-fab capacity analytics (demo)';

-- ---------- Cortex Agent ----------
CREATE OR REPLACE AGENT APP.CAPACITY_AGENT
  COMMENT = 'Capacity assistant over a synthetic network of Malaysian wafer-fab tool groups'
  FROM SPECIFICATION
$$
models:
  orchestration: claude-sonnet-4-5
instructions:
  response: "Answer only from tool results. State that data is synthetic. Give tool group IDs and numbers with units."
  orchestration: "Use capacity_analyst for moves attainment, capacity constraints, queue hours, WIP arrivals, tool groups, fabs, risk and root causes. Use sop_search for constraint response procedures."
tools:
  - tool_spec:
      type: cortex_analyst_text_to_sql
      name: capacity_analyst
      description: "Moves attainment, capacity constraints, queue hours per wafer, WIP arrivals, tool availability, root causes and constraint-risk scores"
  - tool_spec:
      type: cortex_search
      name: sop_search
      description: "Synthetic capacity-response SOPs by process step and cause"
tool_resources:
  capacity_analyst:
    semantic_view: __DEMO_DB__.APP.CAPACITY_ANALYTICS
    execution_environment:
      type: warehouse
      warehouse: __DEMO_WH__
  sop_search:
    name: __DEMO_DB__.SEARCH.CAPACITY_SOP_SEARCH
    max_results: 3
    id_column: DOC_ID
    title_column: TITLE
$$;

-- ---------- Live-telemetry alert ----------
CREATE TABLE IF NOT EXISTS APP.ALERT_LOG (
  ALERTED_AT TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(), GROUP_ID VARCHAR,
  EVENT_TS TIMESTAMP_NTZ, THROUGHPUT_GAP_PCT FLOAT, QUEUE_WAFERS FLOAT, SOP_HINT VARCHAR);

CREATE OR REPLACE NOTIFICATION INTEGRATION MY_SEMICONDUCTOR_CAPACITY_EMAIL_INT
  TYPE = EMAIL ENABLED = TRUE ALLOWED_RECIPIENTS = ('__ALERT_EMAIL__');

CREATE OR REPLACE PROCEDURE APP.LOG_LIVE_ALARMS()
RETURNS NUMBER
LANGUAGE SQL
EXECUTE AS OWNER
AS
$$
DECLARE
  n NUMBER;
BEGIN
  INSERT INTO APP.ALERT_LOG (GROUP_ID, EVENT_TS, THROUGHPUT_GAP_PCT, QUEUE_WAFERS, SOP_HINT)
    SELECT t.GROUP_ID, t.EVENT_TS, t.THROUGHPUT_GAP_PCT, t.QUEUE_WAFERS,
           'Check ' || tg.CATEGORY || ' SOPs; current risk band ' || COALESCE(r.RISK_BAND, 'n/a')
    FROM RAW.LIVE_TELEMETRY t
    JOIN RAW.TOOL_GROUPS tg ON tg.ID = t.GROUP_ID
    LEFT JOIN ML.CONSTRAINT_RISK_SCORES r ON r.ENTITY_ID = t.GROUP_ID
    WHERE t.STATUS = 'ALARM'
      AND NOT EXISTS (SELECT 1 FROM APP.ALERT_LOG l WHERE l.GROUP_ID = t.GROUP_ID AND l.EVENT_TS = t.EVENT_TS);
  n := SQLROWCOUNT;
  IF (n > 0) THEN
    CALL SYSTEM$SEND_EMAIL('MY_SEMICONDUCTOR_CAPACITY_EMAIL_INT', '__ALERT_EMAIL__',
      '[Demo] Malaysia fab tool-group alarm',
      'New live-telemetry alarms logged in APP.ALERT_LOG: ' || :n || '. Data is synthetic.');
  END IF;
  RETURN n;
END;
$$;

CREATE OR REPLACE ALERT APP.LIVE_ALARM_ALERT
  WAREHOUSE = __DEMO_WH__
  SCHEDULE = '5 MINUTE'
  IF (EXISTS (
    SELECT 1 FROM RAW.LIVE_TELEMETRY t
    WHERE t.STATUS = 'ALARM'
      AND NOT EXISTS (SELECT 1 FROM APP.ALERT_LOG l WHERE l.GROUP_ID = t.GROUP_ID AND l.EVENT_TS = t.EVENT_TS)))
  THEN CALL APP.LOG_LIVE_ALARMS();

-- ---------- On-demand refresh DAG (suspended; run with EXECUTE TASK APP.TASK_REFRESH_CURATED) ----------
CREATE OR REPLACE PROCEDURE APP.REFRESH_CURATED()
RETURNS VARCHAR
LANGUAGE SQL
EXECUTE AS OWNER
AS
$$
BEGIN
  ALTER DYNAMIC TABLE CURATED.PERFORMANCE_SUMMARY REFRESH;
  ALTER DYNAMIC TABLE CURATED.TREND_ANALYSIS REFRESH;
  ALTER DYNAMIC TABLE CURATED.CONSTRAINT_CAUSES REFRESH;
  ALTER DYNAMIC TABLE CURATED.KPI_SUMMARY REFRESH;
  RETURN 'refreshed';
END;
$$;

CREATE OR REPLACE TASK APP.TASK_REFRESH_CURATED
  WAREHOUSE = __DEMO_WH__
AS
  CALL APP.REFRESH_CURATED();

CREATE OR REPLACE TASK APP.TASK_RESCORE_RISK
  WAREHOUSE = __DEMO_WH__
  AFTER APP.TASK_REFRESH_CURATED
AS
  CREATE OR REPLACE TABLE ML.CONSTRAINT_RISK_SCORES COPY GRANTS AS
  WITH latest AS (
    SELECT * FROM ML.CONSTRAINT_FEATURES QUALIFY ROW_NUMBER() OVER (PARTITION BY ENTITY_ID ORDER BY EVENT_DATE DESC) = 1
  ), p AS (
    SELECT ENTITY_ID, EVENT_DATE,
           ML.CONSTRAINT_RISK_MODEL!PREDICT(INPUT_DATA => OBJECT_CONSTRUCT(
             'CATEGORY', CATEGORY, 'AGE_YEARS', AGE_YEARS, 'THROUGHPUT_GAP_PCT', THROUGHPUT_GAP_PCT,
             'QUEUE_WAFERS', QUEUE_WAFERS, 'THROUGHPUT_GAP_7D', THROUGHPUT_GAP_7D, 'CONSTRAINTS_30D', CONSTRAINTS_30D)) AS PRED
    FROM latest
  )
  SELECT ENTITY_ID, EVENT_DATE AS SCORED_AS_OF, ROUND(PRED:probability:CONSTRAINED::FLOAT, 4) AS CONSTRAINT_PROB_7D,
         CASE WHEN PRED:probability:CONSTRAINED::FLOAT >= 0.5 THEN 'High'
              WHEN PRED:probability:CONSTRAINED::FLOAT >= 0.25 THEN 'Medium' ELSE 'Low' END AS RISK_BAND,
         CURRENT_TIMESTAMP() AS SCORED_AT
  FROM p;

