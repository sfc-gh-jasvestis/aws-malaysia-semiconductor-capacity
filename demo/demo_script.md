# Malaysia Fab Capacity Planning

**Malaysia - Wafer-Fab Tool Groups (photolithography, etch, thin film, CMP, diffusion and implant)**
Use case: Committed wafer-moves attainment and capacity-constraint risk

> Capacity planning for a synthetic network of 24 tool groups across 5 Malaysian fab cities: dynamic tables, a holdout-evaluated constraint-risk classifier, a moves-attainment forecast and grounded AI answers.

## Why Snowflake

- **Dynamic tables** reconcile moves attainment, queue hours per wafer and availability from RAW group data, with checks in `run_core.py`
- **Constraint-risk classification** gives a holdout-evaluated next-7-day capacity-constraint probability per tool group
- **Moves-attainment forecast** projects 14 days of network-wide attainment with prediction intervals
- **Grounded AI**: the Cortex Agent (Analyst over a semantic view, plus Search over SOPs) shows its SQL and SOP citations
- **Live telemetry**: a native simulator (Snowflake only) or IoT Core, S3 and Snowpipe (AWS build), then an alert and email

## What is built

| | |
|---|---|
| Dimension table | `RAW.TOOL_GROUPS` (24 rows) |
| Fact table | `RAW.GROUP_DAILY` (2,160 group-days, 90 days) |
| Curated layer | `CURATED.KPI_SUMMARY`, `PERFORMANCE_SUMMARY`, `CONSTRAINT_CAUSES`, `TREND_ANALYSIS` |
| ML | `ML.CONSTRAINT_RISK_SCORES`, `ML.CONSTRAINT_RISK_HOLDOUT_METRICS`, `ML.ATTAINMENT_FORECAST`, `ML.THROUGHPUT_GAP_ANOMALIES` |

Fab cities: Kulim, Penang, Kuching, Seremban, Ipoh (Malaysian cities used as regions; fabs, tool groups, customers and planners are fictional).
Process steps: Photolithography, Plasma Etch, Thin Film, CMP, Diffusion and Implant.

## KPI cards (live from `CURATED.KPI_SUMMARY`; no fallback values)

| Card | Value from the seeded data |
|---|---|
| Moves Attainment | 98.1% |
| Capacity Constraints | 200 |
| Queue Hours per Wafer | 1.97 h |
| WIP Arrivals (wafers) | 4,636,148 |
| Tool Availability | 98.7% |
| Tool Groups Monitored | 24 |
| Backup Qualification Coverage | 64.7% |

Values are synthetic. A rebuild reproduces them because the data is HASH-seeded; dates are relative to the build day.

## Demo flow

1. Executive Cockpit: KPIs, daily moves attainment, wafer-move shortfall by root cause, tool group table
2. Predictive: holdout metrics, risk bands, 14-day moves-attainment forecast, throughput gap anomalies
3. Capacity Health: tool availability, backup qualification coverage, PM compliance against moves attainment, then generate the action memo
4. Live IoT: run `CALL APP.SIMULATE_TELEMETRY(20)` (Snowflake only) or `python aws/publish_telemetry.py --count 20` (AWS build). Then run `EXECUTE ALERT APP.LIVE_ALARM_ALERT` and show the alert log and email.
5. Ask AI: the Cortex Agent answers metric questions through the semantic view and cites SOPs from Cortex Search. The SQL is shown.
6. QuickSight (AWS build): the same Snowflake tables through DIRECT_QUERY
7. Architecture: both builds side by side

## Talking points

- The committed plan tightens over the 90 days, so attainment drifts down late in the window. Per-group attainment ranges from 92.3% to 99.4%; Thin Film is the lowest process step and Kuching the lowest fab city.
- Furnace batch holds cost the most wafer moves of the 13 constraint causes, although pad change overruns occur more often.
- 14 of 24 tool groups have fewer qualified backup chambers than their critical recipe family needs.
- The risk model is evaluated on a time-based holdout: precision 0.47 and recall 0.67 at 0.5, against a 0.24 base rate. Present it as triage, not a guarantee.
- Site-wide utility power dips are excluded from constraint labels, because the tool group does not cause them.

## Business impact

Use only the sourced references in `README.md` (Business Impact).
