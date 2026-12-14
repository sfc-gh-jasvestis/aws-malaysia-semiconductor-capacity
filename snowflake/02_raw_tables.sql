-- Synthetic group-day observations for wafer-fab tool groups (the sets of
-- identical tools that share one process step). Nothing is seeded as a
-- prediction. Randomness is HASH-seeded, so every rebuild is reproducible:
-- per-group age and constraint propensity, wear between PM windows, missed PM,
-- a committed-moves plan that tightens over the window, category-weighted
-- constraint causes, and two site-wide utility power dips. Fabs, tool groups
-- and customers are fictional.
USE DATABASE IDENTIFIER($DEMO_DB);
USE SCHEMA RAW;
USE WAREHOUSE IDENTIFIER($DEMO_WH);

CREATE TABLE RAW.TOOL_GROUPS AS
WITH group_seq AS (
  SELECT ROW_NUMBER() OVER (ORDER BY SEQ4()) - 1 AS GROUP_INDEX
  FROM TABLE(GENERATOR(ROWCOUNT => 24))
), draws AS (
  SELECT GROUP_INDEX,
         MOD(ABS(HASH(GROUP_INDEX, 'mysc-cap-age')), 1000000) / 1e6 AS U_AGE,
         MOD(ABS(HASH(GROUP_INDEX, 'mysc-cap-rate')), 1000000) / 1e6 AS U_RATE,
         MOD(ABS(HASH(GROUP_INDEX, 'mysc-cap-pm')), 1000000) / 1e6 AS U_PM,
         MOD(ABS(HASH(GROUP_INDEX, 'mysc-cap-discipline')), 1000000) / 1e6 AS U_DISCIPLINE,
         MOD(ABS(HASH(GROUP_INDEX, 'mysc-cap-throughput')), 1000000) / 1e6 AS U_THROUGHPUT
  FROM group_seq
)
SELECT 'TG-' || LPAD(GROUP_INDEX::VARCHAR, 4, '0') AS ID,
       'Synthetic tool group ' || LPAD(GROUP_INDEX::VARCHAR, 4, '0') AS NAME,
       -- Deterministic spread (8 and 5 are coprime): every fab city and step is present.
       CASE MOD(GROUP_INDEX, 8) WHEN 0 THEN 'Kulim' WHEN 1 THEN 'Kulim' WHEN 2 THEN 'Kulim'
            WHEN 3 THEN 'Penang' WHEN 4 THEN 'Penang' WHEN 5 THEN 'Kuching' WHEN 6 THEN 'Seremban'
            ELSE 'Ipoh' END AS REGION,
       CASE MOD(GROUP_INDEX, 5) WHEN 0 THEN 'Photolithography' WHEN 1 THEN 'Plasma Etch'
            WHEN 2 THEN 'Thin Film' WHEN 3 THEN 'CMP' ELSE 'Diffusion and Implant' END AS CATEGORY,
       GROUP_INDEX,
       ROUND(2 + U_AGE * 16, 1) AS AGE_YEARS,
       -- Base daily constraint probability 0.5%-3.3%; ~15% of groups are chronic (x3).
       (0.005 + U_RATE * 0.028) * IFF(U_RATE > 0.85, 3, 1) AS BASE_CONSTRAINT_RATE,
       7 * (1 + FLOOR(U_PM * 3)) AS PM_INTERVAL_DAYS,
       0.58 + U_DISCIPLINE * 0.40 AS PM_COMPLETION_PROB,
       -- Qualified wafer moves per hour for the whole group.
       ROUND(CASE MOD(GROUP_INDEX, 5) WHEN 0 THEN 95 + U_THROUGHPUT * 40 WHEN 1 THEN 62 + U_THROUGHPUT * 30
                  WHEN 2 THEN 54 + U_THROUGHPUT * 28 WHEN 3 THEN 42 + U_THROUGHPUT * 26
                  ELSE 130 + U_THROUGHPUT * 70 END, 1) AS QUALIFIED_MOVES_PER_HOUR,
       'Active' AS STATUS
FROM draws;

CREATE TABLE RAW.GROUP_DAILY AS
WITH days AS (
  SELECT ROW_NUMBER() OVER (ORDER BY SEQ4()) - 1 AS DAY_INDEX
  FROM TABLE(GENERATOR(ROWCOUNT => 90))
), power_dips AS (
  -- Two site-wide utility power dips in the window.
  SELECT * FROM VALUES (31, 'Kulim', 3.0), (58, 'Penang', 2.5) AS o(DAY_INDEX, REGION, HOURS)
), base AS (
  SELECT g.ID AS ENTITY_ID, g.GROUP_INDEX, g.CATEGORY, g.REGION, g.AGE_YEARS,
         g.BASE_CONSTRAINT_RATE, g.PM_INTERVAL_DAYS, g.PM_COMPLETION_PROB, g.QUALIFIED_MOVES_PER_HOUR,
         d.DAY_INDEX,
         DATEADD('day', d.DAY_INDEX - 89, CURRENT_DATE()) AS EVENT_DATE,
         24.0 AS PLANNED_HOURS,
         MOD(d.DAY_INDEX + g.GROUP_INDEX * 3, g.PM_INTERVAL_DAYS) AS DAYS_SINCE_PM,
         MOD(ABS(HASH(g.ID, d.DAY_INDEX, 'mysc-cap-event')), 1000000) / 1e6 AS U_CONSTRAINT,
         MOD(ABS(HASH(g.ID, d.DAY_INDEX, 'mysc-cap-down')), 1000000) / 1e6 + 1e-6 AS U_DOWN,
         MOD(ABS(HASH(g.ID, d.DAY_INDEX, 'mysc-cap-cause')), 1000000) / 1e6 AS U_CAUSE,
         MOD(ABS(HASH(g.ID, d.DAY_INDEX, 'mysc-cap-pmdone')), 1000000) / 1e6 AS U_PMDONE,
         MOD(ABS(HASH(g.ID, d.DAY_INDEX, 'mysc-cap-load')), 1000000) / 1e6 AS U_LOAD,
         MOD(ABS(HASH(g.ID, d.DAY_INDEX, 'mysc-cap-noise')), 1000000) / 1e6 AS U_NOISE,
         MOD(ABS(HASH(g.ID, d.DAY_INDEX, 'mysc-cap-hit')), 1000000) / 1e6 AS U_HIT,
         p.HOURS AS DIP_HOURS
  FROM RAW.TOOL_GROUPS g CROSS JOIN days d
  LEFT JOIN power_dips p ON p.DAY_INDEX = d.DAY_INDEX AND p.REGION = g.REGION
), pm AS (
  SELECT *,
         IFF(DAYS_SINCE_PM = 0, 1, 0) AS PM_DUE,
         IFF(DAYS_SINCE_PM = 0 AND U_PMDONE < PM_COMPLETION_PROB, 1, 0) AS PM_COMPLETED,
         -- Wear (drift, consumables) rises between PM windows; weak discipline carries it over.
         DAYS_SINCE_PM / PM_INTERVAL_DAYS + (1 - PM_COMPLETION_PROB) AS WEAR,
         -- Committed loading tightens from about 84% to 100% of qualified capacity over the window.
         0.84 + 0.11 * DAY_INDEX / 89 + 0.05 * U_LOAD AS LOADING
  FROM base
), events AS (
  SELECT *,
         CASE WHEN DIP_HOURS IS NOT NULL THEN 1
              WHEN U_CONSTRAINT < LEAST(0.5, BASE_CONSTRAINT_RATE * (0.4 + 1.6 * WEAR) * (1 + AGE_YEARS / 30)) / 4 THEN 2
              WHEN U_CONSTRAINT < LEAST(0.5, BASE_CONSTRAINT_RATE * (0.4 + 1.6 * WEAR) * (1 + AGE_YEARS / 30)) THEN 1
              ELSE 0 END AS CONSTRAINT_COUNT
  FROM pm
), timed AS (
  SELECT *,
         -- Lost tool-group hours: exponential, mean depends on the process step.
         CASE WHEN CONSTRAINT_COUNT = 0 THEN 0.0
              WHEN DIP_HOURS IS NOT NULL THEN DIP_HOURS
              ELSE LEAST(18.0, ROUND(CONSTRAINT_COUNT * (0.6 - LN(U_DOWN) *
                   CASE CATEGORY WHEN 'Photolithography' THEN 4.2 WHEN 'Plasma Etch' THEN 3.4
                                 WHEN 'Thin Film' THEN 3.0 WHEN 'CMP' THEN 2.2 ELSE 2.8 END), 1))
         END AS DOWNTIME_HOURS
  FROM events
), output AS (
  SELECT *,
         PLANNED_HOURS - DOWNTIME_HOURS AS OPERATING_HOURS,
         ROUND(PLANNED_HOURS * QUALIFIED_MOVES_PER_HOUR * LOADING) AS COMMITTED,
         -- Running efficiency versus the qualified rate: minus wear, age and the constraint hit.
         LEAST(0.995, GREATEST(0.55, 0.985 - 0.03 * WEAR - 0.005 * AGE_YEARS / 18 - 0.008 * U_NOISE
           - CONSTRAINT_COUNT * (0.05 + 0.07 * U_HIT))) AS EFFICIENCY,
         -- Queue hours per wafer move by step; wear and constraints add waiting.
         CASE CATEGORY WHEN 'Photolithography' THEN 1.6 WHEN 'Plasma Etch' THEN 1.1
                       WHEN 'Thin Film' THEN 0.9 WHEN 'CMP' THEN 0.8 ELSE 2.4 END
           * (1 + 0.25 * WEAR + 0.40 * CONSTRAINT_COUNT + 0.10 * U_NOISE) AS QH_PER_MOVE
  FROM timed
)
SELECT ENTITY_ID || '-' || TO_CHAR(EVENT_DATE, 'YYYYMMDD') AS EVENT_ID,
       ENTITY_ID, EVENT_DATE, PLANNED_HOURS, DOWNTIME_HOURS, OPERATING_HOURS,
       CONSTRAINT_COUNT,
       CASE WHEN CONSTRAINT_COUNT = 0 THEN 'None'
            WHEN DIP_HOURS IS NOT NULL THEN 'Utility power dip'
            WHEN CATEGORY = 'Photolithography' THEN IFF(U_CAUSE < 0.5, 'Scanner unscheduled down', IFF(U_CAUSE < 0.8, 'Reticle availability hold', 'Overlay requalification'))
            WHEN CATEGORY = 'Plasma Etch' THEN IFF(U_CAUSE < 0.45, 'Chamber seasoning overrun', IFF(U_CAUSE < 0.8, 'Unscheduled chamber down', 'Hot-lot preemption'))
            WHEN CATEGORY = 'Thin Film' THEN IFF(U_CAUSE < 0.5, 'Chamber clean overrun', IFF(U_CAUSE < 0.8, 'Precursor delivery delay', 'Unscheduled chamber down'))
            WHEN CATEGORY = 'CMP' THEN IFF(U_CAUSE < 0.6, 'Pad change overrun', 'Slurry supply interruption')
            ELSE IFF(U_CAUSE < 0.6, 'Furnace batch hold', 'Beamline unscheduled down') END AS ROOT_CAUSE,
       PM_DUE, PM_COMPLETED,
       -- Wafers arriving into the group queue, close to the committed plan.
       ROUND(COMMITTED * (0.97 + 0.06 * U_NOISE)) AS WIP_ARRIVALS,
       COMMITTED AS COMMITTED_MOVES,
       LEAST(COMMITTED, ROUND(OPERATING_HOURS * QUALIFIED_MOVES_PER_HOUR * EFFICIENCY)) AS WAFER_MOVES,
       ROUND(COMMITTED * QH_PER_MOVE + DOWNTIME_HOURS * QUALIFIED_MOVES_PER_HOUR * 0.5, 1) AS QUEUE_HOURS,
       ROUND(0.8 + 2.6 * WEAR + 3.1 * CONSTRAINT_COUNT + U_NOISE * 0.7, 2) AS THROUGHPUT_GAP_PCT,
       ROUND(140 + 45 * WEAR + 38 * CONSTRAINT_COUNT + U_NOISE * 12, 1) AS QUEUE_WAFERS,
       CURRENT_TIMESTAMP() AS LOADED_AT
FROM output;

-- Backup recipe qualification per tool group (snapshot): chambers needed to
-- run the group's critical recipe family with one tool down, versus chambers
-- qualified today and chambers in qualification.
CREATE TABLE RAW.RECIPE_QUALIFICATION AS
SELECT ID AS ENTITY_ID,
       CASE CATEGORY WHEN 'Photolithography' THEN 'Critical layer exposure' WHEN 'Plasma Etch' THEN 'Gate etch'
                     WHEN 'Thin Film' THEN 'Barrier film' WHEN 'CMP' THEN 'Oxide polish'
                     ELSE 'Well implant' END AS RECIPE_FAMILY,
       2 + MOD(ABS(HASH(ID, 'mysc-cap-req')), 3) AS REQUIRED_CHAMBERS,
       MOD(ABS(HASH(ID, 'mysc-cap-qual')), 5) AS QUALIFIED_CHAMBERS,
       IFF(MOD(ABS(HASH(ID, 'mysc-cap-qual')), 5) < 2 + MOD(ABS(HASH(ID, 'mysc-cap-req')), 3),
           MOD(ABS(HASH(ID, 'mysc-cap-inqual')), 3), 0) AS IN_QUALIFICATION,
       CURRENT_DATE() AS SNAPSHOT_DATE
FROM RAW.TOOL_GROUPS;
