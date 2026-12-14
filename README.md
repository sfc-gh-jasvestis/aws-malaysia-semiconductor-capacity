# APJ Fab Capacity Planning - Malaysia Wafer-Fab Tool Groups

End-to-end capacity planning for **24 wafer-fab tool groups across 5 Malaysian fab cities** (Kulim, Penang, Kuching, Seremban, Ipoh) using Snowflake, optionally with AWS: from a live tool-group alarm to a 7-day capacity-constraint risk score, an alarm email and an AI action memo for the capacity planning lead.

## Architecture

A capacity planning pipeline built on **Snowflake** (Dynamic Tables, Snowflake ML, Cortex Search, Cortex Agent, Cortex AI_COMPLETE, SPCS) and, in the full build, **AWS** (IoT Core, S3, Bedrock Claude, QuickSight + Amazon Q). Tool-group state messages land in `RAW.LIVE_TELEMETRY`. Dynamic tables curate 90 days of group-day history: wafer moves completed against the committed plan, queue hours per wafer, capacity constraints and tool availability. Snowflake ML scores 7-day constraint risk per tool group, forecasts network-wide moves attainment and flags throughput gap anomalies. A Cortex Agent answers questions with SOP citations, and an LLM drafts the capacity action memo.

Interactive diagrams (hover for object names): [Snowflake only](docs/architecture-snowflake.html) | [AWS + Snowflake](docs/architecture-aws.html). The app shows both on its Architecture & Data tab, the current build first. Regenerate them with `python3 docs/build_architecture.py aws snowflake`.

```mermaid
flowchart LR
    subgraph AWS
      SIM[publish_telemetry.py] --> IOT[AWS IoT Core<br/>topic my/semicap/telemetry]
      IOT -->|topic rule| S3[(Amazon S3<br/>iot/ landing)]
      BR[Amazon Bedrock<br/>Claude Sonnet 4.5]
      QS[Amazon QuickSight<br/>dashboard + Q topic]
    end
    subgraph Snowflake
      S3 -->|SQS event| PIPE[Snowpipe AUTO_INGEST] --> LIVE[RAW.LIVE_TELEMETRY]
      GEN[02_raw_tables.sql<br/>seeded generator] --> RAW[RAW.TOOL_GROUPS / GROUP_DAILY / RECIPE_QUALIFICATION]
      RAW --> DT[CURATED dynamic tables]
      RAW --> ML[Snowflake ML<br/>CLASSIFICATION risk, FORECAST,<br/>ANOMALY_DETECTION]
      DT --> SV[Semantic view<br/>APP.CAPACITY_ANALYTICS]
      RAW --> CS[Cortex Search<br/>capacity-response SOPs]
      SV --> AG[Cortex Agent<br/>APP.CAPACITY_AGENT]
      CS --> AG
      LIVE --> AL[Alert APP.LIVE_ALARM_ALERT<br/>+ email]
      UDF[APP.BEDROCK_GENERATE<br/>external access UDF]
      TK[Task graph: refresh, then rescore]
      APP[Next.js app on SPCS]
    end
    BR <--> UDF
    DT --> APP
    ML --> APP
    LIVE --> APP
    AG --> APP
    UDF --> APP
    DT --> QS
    ML --> QS
    LIVE --> QS
```

The Snowflake-only build drops the AWS subgraph: `APP.SIMULATE_TELEMETRY` writes to `RAW.LIVE_TELEMETRY`, and the app calls Cortex `AI_COMPLETE` instead of the Bedrock UDF.

## Snowflake Capabilities

| Capability | Implementation |
|-----------|---------------|
| Dynamic Tables | `CURATED.KPI_SUMMARY`, `PERFORMANCE_SUMMARY`, `CONSTRAINT_CAUSES`, `TREND_ANALYSIS` from the RAW tables |
| Snowflake ML | CLASSIFICATION 7-day capacity-constraint risk (`ML.CONSTRAINT_RISK_SCORES`), 14-day moves-attainment FORECAST, throughput gap ANOMALY_DETECTION |
| Cortex Search | 18 synthetic capacity-response SOPs (one per process step and cause) in `SEARCH.CAPACITY_SOP_SEARCH` |
| Semantic View | `APP.CAPACITY_ANALYTICS` over tool groups, constraint causes, daily moves attainment and risk |
| Cortex Agent | `APP.CAPACITY_AGENT`: Cortex Analyst over the semantic view plus Cortex Search for SOP citations |
| Cortex AI | `AI_COMPLETE('claude-sonnet-4-5')` for grounded answers, and for the action memo in the Snowflake-only build |
| Alerts + Tasks | `APP.LIVE_ALARM_ALERT` logs ALARM readings and sends email; task graph `TASK_REFRESH_CURATED`, then `TASK_RESCORE_RISK` |
| Snowpark Container Services | Next.js app `APP.MY_SEMICONDUCTOR_CAPACITY_APP` with 6 tabs: Executive Cockpit, Predictive, Capacity Health, Live IoT, Ask AI, Architecture & Data |
| Snowpipe | `RAW.LIVE_TELEMETRY_PIPE` AUTO_INGEST from S3 (AWS build only) |

## AWS Services

Used only in the AWS + Snowflake build.

| Service | Role in Demo |
|---------|-------------|
| AWS IoT Core | Receives simulated tool-group state messages (throughput gap, queue depth). A topic rule writes each message to S3 |
| Amazon S3 | Landing bucket. An event notification goes to the Snowpipe SQS queue |
| Amazon Bedrock | Claude Sonnet 4.5 writes the action memo, called from Snowflake through an external-access UDF |
| Amazon QuickSight | DIRECT_QUERY executive dashboard over Snowflake (daily moves attainment, constraints by tool group, constraint risk) |
| Amazon Q | Natural-language questions over the QuickSight topic `my-semiconductor-capacity-topic` |
| AWS IAM | Least-privilege roles for S3, IoT and Bedrock |

## Personas

These personas are fictional.

| Persona | Role | Key Questions |
|---------|------|---------------|
| **Tan Mei Ling** | Director of Capacity Planning | "Which tool groups miss their committed wafer moves most often?" "Which constraint causes cost us the most moves?" |
| **Muhammad Hafiz Rahman** | Area Capacity Planner | "Which tool groups are high constraint risk this week, and which SOP applies?" |

## Data

All data is synthetic and seeded, so every rebuild reproduces it. Fabs, tool groups, customers and planners are fictional; the five fab cities are Malaysian cities used as regions, and no figure describes a real fab or company.

| Table | Rows | Description |
|-------|------|-------------|
| RAW.TOOL_GROUPS | 24 | Tool groups across 5 fab cities and 5 process steps (Photolithography, Plasma Etch, Thin Film, CMP, Diffusion and Implant), with a qualified moves-per-hour rate |
| RAW.GROUP_DAILY | 2,160 | Daily group observations over 90 days: WIP arrivals, committed and completed wafer moves, queue hours, constraints, root cause, lost hours, PM, throughput gap and queue depth |
| RAW.RECIPE_QUALIFICATION | 24 | Chambers required to run each group's critical recipe family with one tool down, chambers qualified and chambers in qualification |
| SEARCH.CAPACITY_DOCS | 18 | Synthetic capacity-response SOPs indexed for Cortex Search |
| RAW.LIVE_TELEMETRY | Grows during the demo | Live readings from IoT Core (AWS build) or `APP.SIMULATE_TELEMETRY` (Snowflake-only build) |
| ML.CONSTRAINT_RISK_SCORES | 24 | 7-day capacity-constraint probability and risk band per tool group |

## Build Instructions

### Prerequisites
- Snowflake account with ACCOUNTADMIN access, and Cortex AI enabled (AI_COMPLETE, Search, Agent).
- An X-Small warehouse with auto-suspend at or below 120 s, and an existing SPCS compute pool.
- Python 3.11+, `snowflake-connector-python`, Node.js 22+, Docker and the `snow` CLI.
- App image: run `snow spcs image-registry login`, then build and push `my-semiconductor-capacity-app:v1` to the database's `APP.IMAGES` repository (see the header of `snowflake/07_deploy_app.sql`).
- AWS build only: `boto3`, AWS credentials for the target account (us-west-2) with Bedrock access, and QuickSight Enterprise.

### SPCS App
```
<DATABASE>.APP.MY_SEMICONDUCTOR_CAPACITY_APP
```

### Tests
```bash
python -m pytest aws snowflake quicksight
python scripts/validate_contract.py
```

Both run offline with no credentials (`pip install pytest botocore snowflake-connector-python`); CI runs them on every push and pull request.

For a local run, put `SNOWFLAKE_ACCOUNT`, `SNOWFLAKE_USER`, `SNOWFLAKE_DATABASE`, `SNOWFLAKE_WAREHOUSE`, `SNOWFLAKE_AUTHENTICATOR=PROGRAMMATIC_ACCESS_TOKEN`, `SNOWFLAKE_TOKEN` and `DEMO_PLATFORM` in the environment, then run `npm --prefix app run build && npm --prefix app start`.

## Build Modes

Both modes share the same core. They differ in three places, and the app's `DEMO_PLATFORM` setting (in its SPCS spec) switches the memo provider and the Live IoT tab.

| Layer | Snowflake Only | Full AWS + Snowflake |
|---|---|---|
| Live telemetry | `CALL APP.SIMULATE_TELEMETRY(n)` inserts simulated readings into `RAW.LIVE_TELEMETRY`. This simulates a tool-state feed; it is not Snowpipe Streaming | `aws/publish_telemetry.py` to AWS IoT Core, then S3, SQS and Snowpipe AUTO_INGEST |
| Action memo | Cortex `AI_COMPLETE('claude-sonnet-4-5')` | Amazon Bedrock Claude Sonnet 4.5 through `APP.BEDROCK_GENERATE` |
| BI and natural-language questions | The SPCS app is the dashboard; questions go to the Cortex Agent | Also a QuickSight dashboard and an Amazon Q topic |
| App setting | `DEMO_PLATFORM: snowflake` | `DEMO_PLATFORM: aws` |

### Snowflake Only

```bash
# 1. Core data and dynamic tables (guarded: new isolated database only)
python snowflake/run_core.py --database MALAYSIA_SEMICONDUCTOR_CAPACITY_SNOWFLAKE --warehouse <XS_WAREHOUSE> --connection <CONNECTION> --apply
# 2. Native telemetry, ML, search, semantic view, agent, alert and task graph
python snowflake/run_intelligence.py --database MALAYSIA_SEMICONDUCTOR_CAPACITY_SNOWFLAKE --platform snowflake --warehouse <XS_WAREHOUSE> --connection <CONNECTION> --alert-email you@example.com
# 3. App on SPCS with DEMO_PLATFORM=snowflake (push the image first)
python snowflake/run_intelligence.py --database MALAYSIA_SEMICONDUCTOR_CAPACITY_SNOWFLAKE --platform snowflake --warehouse <XS_WAREHOUSE> --connection <CONNECTION> --alert-email you@example.com --files 07_deploy_app.sql --compute-pool <COMPUTE_POOL>
```

During the demo:
- Run `CALL APP.SIMULATE_TELEMETRY(20)` to add live readings. For a continuous feed, run `ALTER TASK APP.TASK_SIMULATE_TELEMETRY RESUME`, and `SUSPEND` it afterwards.
- Run `EXECUTE ALERT APP.LIVE_ALARM_ALERT` to raise the alarm email.
- Run `EXECUTE TASK APP.TASK_REFRESH_CURATED` to refresh the curated tables and rescore risk.

Afterwards, drop the database or run `ALTER SERVICE APP.MY_SEMICONDUCTOR_CAPACITY_APP SUSPEND`.

### Full AWS + Snowflake

```bash
# 1. Core data and dynamic tables (guarded: new isolated database only)
python snowflake/run_core.py --database MALAYSIA_SEMICONDUCTOR_CAPACITY_AWS --warehouse <XS_WAREHOUSE> --connection <CONNECTION> --apply
# 2. AWS ingestion and Bedrock (dry run first, then --apply)
python aws/setup_aws.py --database MALAYSIA_SEMICONDUCTOR_CAPACITY_AWS --account <AWS_ACCOUNT_ID> --connection <CONNECTION> --apply
# 3. ML, search, semantic view, agent, alert and task graph
python snowflake/run_intelligence.py --database MALAYSIA_SEMICONDUCTOR_CAPACITY_AWS --platform aws --warehouse <XS_WAREHOUSE> --connection <CONNECTION> --alert-email you@example.com
# 4. App on SPCS with DEMO_PLATFORM=aws (push the image first)
python snowflake/run_intelligence.py --database MALAYSIA_SEMICONDUCTOR_CAPACITY_AWS --platform aws --warehouse <XS_WAREHOUSE> --connection <CONNECTION> --alert-email you@example.com --files 07_deploy_app.sql --compute-pool <COMPUTE_POOL>
# 5. QuickSight dashboard and Q topic (needs an existing Snowflake data source)
python quicksight/build_dashboards.py --database MALAYSIA_SEMICONDUCTOR_CAPACITY_AWS --account <AWS_ACCOUNT_ID> --principal-arn <QUICKSIGHT_USER_ARN> --data-source-arn <DATA_SOURCE_ARN> --prefix my-semiconductor-capacity --apply --update --with-topic
```

QuickSight objects must be shared with the QuickSight user who signs in (`--principal-arn`); otherwise the console shows nothing.

During the demo:
- Run `python aws/publish_telemetry.py --count 20` to send live readings.
- Run `EXECUTE ALERT APP.LIVE_ALARM_ALERT` to raise the alarm email.
- Run `EXECUTE TASK APP.TASK_REFRESH_CURATED` to refresh the curated tables and rescore risk.

Afterwards, `python aws/teardown_aws.py --database MALAYSIA_SEMICONDUCTOR_CAPACITY_AWS --account <AWS_ACCOUNT_ID> --connection <CONNECTION> --apply` removes the AWS resources and the account-level Bedrock external-access and S3 storage integrations. It leaves the email integration `MY_SEMICONDUCTOR_CAPACITY_EMAIL_INT`, which the Snowflake-only build also uses.

## Business Impact

Industry context and Snowflake customer outcomes:
- **Malaysia** contributes 13% of global semiconductor Assembly, Testing and Packaging (ATP) volume and ranks as the 6th-largest semiconductor exporter globally; the Electrical and Electronics sector accounts for over 40% of the nation's exports -- [MIDA, Beyond Assembly Lines](https://www.mida.gov.my/beyond-assembly-lines-powering-malaysias-rise-in-semiconductor-and-high-tech-frontiers/)
- **Wolfspeed** (Snowflake customer, silicon carbide semiconductor manufacturing) brought more than 200 data silos together with Snowflake Intelligence. Certain teams went from spending 30% of their time hunting for data, 50% on cleaning and enriching and 20% on analysis, to 20% on enrichment and 80% on analysis, decisions and actions. "From a manufacturing standpoint, how fast you can make a decision is very important for the success of the company, for the fab" -- [Snowflake blog: How Modern Manufacturers Are Transforming Operations with Snowflake Intelligence](https://www.snowflake.com/en/blog/transforming-manufacturing-snowflake-intelligence/)

## Key Demo Numbers

These figures are synthetic and come from the seeded demo data. Forecast and anomaly figures can shift slightly with the build day.

- **24 tool groups**, 2,160 group-days over 90 days, across 5 fab cities and 5 process steps
- **Moves attainment 98.1%**: 4,545,105 of 4,633,471 committed wafer moves completed (88,366 short); per-group attainment ranges from 92.3% to 99.4%, Thin Film is the lowest process step at 97.1% and Kuching the lowest fab city at 97.4%
- **200 capacity constraints** across 13 root causes; furnace batch holds cost the most wafer moves (9,684 short), and TG-0017 (Thin Film, Kulim) has the most constraints (38)
- **Queue hours per wafer 1.97 h** over 4,636,148 WIP arrivals; tool availability 98.7%
- **Backup qualification coverage 64.7%**: 14 of 24 tool groups have fewer qualified chambers than their critical recipe family needs
- **Constraint-risk model** out-of-time holdout: precision 0.47, recall 0.67 at a 0.5 threshold, against a 0.24 base rate. Five tool groups are high risk; the top group is TG-0006 (Plasma Etch, Seremban), at 99.6%
- **14-day moves-attainment forecast** with prediction intervals; **28 of 384** group-days flagged as throughput gap anomalies
- **18 SOPs** indexed for Cortex Search and cited by ID in agent answers

## License

Apache 2.0 — See [LICENSE](LICENSE) for details.

This is a personal demo project and is not an official Snowflake offering. It comes with no support or warranty. Industry metrics cited are from publicly available third-party research; they represent reported outcomes and are not guarantees of results.
