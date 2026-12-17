# BigQuery Data Agent & Gemini Enterprise Integration (Option B)

A dedicated, **deterministically scoped** conversational analytics agent created in **BigQuery Studio** and published to **Gemini Enterprise**.

---

## When to Use This Option Instead of the Native BigQuery Federated Connector

| Consideration | Native BigQuery Federated Connector (Option A) | BigQuery Data Agent (Option B) |
| :--- | :--- | :--- |
| **Launch stage** | **Preview** (Oct 2026) | **GA** (Agent Registry import) / Preview (A2A card JSON) |
| **Scoping** | Broad (all BigQuery datasets the user can view; scoped via skill/prompt & Knowledge Catalog) | **Deterministic** (strictly limited to selected views/tables) |
| **Billing** | BigQuery compute costs (plus automatic `goog-mcp-client=gemini-enterprise` label) | BigQuery compute costs + **conversational analytics data token charges** |
| **Custom MCP org policy** | Not required (1P MCP; allow `bigquery_mcp` under VPC-SC) | Not required |

*(BigQuery Data Agents support **tables, views, and UDFs** natively. Point the agent at the **5 authorized views** in `ge_metrics` — never the restricted `ge_metrics_raw` dataset containing raw user prompts.)*

---

## Prerequisites

1. Enable APIs: **BigQuery**, **Gemini Data Analytics**, **Gemini for Google Cloud**, and **Dataplex** (Knowledge Catalog).
2. Required IAM roles:
   - **Data analyst / creator:** `roles/geminidataanalytics.dataAgentCreator`, `roles/datacatalog.viewer` (to add knowledge sources).
   - **End users:** `roles/geminidataanalytics.dataAgentUser`, `roles/bigquery.jobUser` (project-level), and **dataset-level** `roles/bigquery.dataViewer` on `ge_metrics` (consumer dataset only).

---

## Step 1: Generate the Tailored System Prompt

```bash
python3 bq_agent/generate_prompt.py
```

This generates `bq_agent/prompt.md` populated with `PROJECT_ID` and `DATASET_ID` from `analytics_pipeline/.env`.

---

## Step 2: Create & Publish the Data Agent in BigQuery

1. In the Google Cloud Console, open **BigQuery** → **Data agents** → **Create agent**.
2. Name the agent **`GE Analytics`** (this is the name shown in Gemini Enterprise).
3. Select the **Region** (`US`, `EU`, or `Global`) matching your BigQuery dataset (`BQ_LOCATION`) and Agent Gateway binding. *(Cannot be changed after saving.)*
4. Under knowledge sources, select the **5 authorized views** from your consumer dataset (`DATASET_ID`, e.g., `ge_metrics`):
   - `vw_feature_adoption_summary`
   - `vw_user_feature_adoption`
   - `vw_unified_metrics`
   - `vw_agent_daily_metrics`
   - `vw_agent_creators`
5. Paste the contents of generated **`bq_agent/prompt.md`** into **Instructions**. *(Optionally add key queries from it as Verified Queries.)*
6. Save, test in preview, and click **Publish**:
   - **Same project (recommended):** Under **Agent Registry**, check **Register this agent**.
   - **Different project:** Under **Integrate via A2A (Agent2Agent)**, click **Copy JSON**.
7. Share the agent with target users/groups, granting `roles/geminidataanalytics.dataAgentUser`.

---

## Step 3: Provision the Agent in Gemini Enterprise

### Method 1: Import from Agent Registry (Recommended)
1. Configure an **Agent Gateway** with an **Agent Registry** binding matching your data agent's region (`US`, `EU`, or `Global`), and link it under your Gemini Enterprise app's **Security → Configuration → Agent Gateway configuration**.
2. *(Cross-project only)* In the Gemini Enterprise project, open **Agent Registry → Agents → Add agent**, choose type **A2A**, select the matching region, paste the A2A JSON, and save.
3. In **Gemini Enterprise**, open your app → **Agents → Add agent** → **Agents from Agent Registry** → select **`GE Analytics`** → review details → click **Next**.
4. Under **Authenticate agent**, choose:
   - **Default Google-managed credentials (recommended):** No OAuth client setup needed.
   - **Custom OAuth** *(only if required by policy)* — see Step 4 below.
5. Click **Finish** (appears as **Enabled**, type `A2A (Custom)`).

### Method 2: Import Using A2A Card JSON (Preview, Cross-Project Alternative)
1. Open your Gemini Enterprise app → **Agents → Add agent → Custom agent via A2A**.
2. Paste the A2A **Agent card JSON** → **Preview agent details → Next**.
3. Choose **Default Google-managed credentials** (recommended) or **Custom OAuth** (Step 4) → click **Finish**.

---

## Step 4: Custom OAuth Configuration *(Optional — Skip if Using Google-Managed Credentials)*

1. In **APIs & Services → OAuth consent screen**, configure your app name and contact emails.
2. In **APIs & Services → Credentials → Create Credentials → OAuth client ID (Web application)**, add the documented redirect URI:
   - `https://vertexaisearch.cloud.google.com/static/oauth/oauth.html`
3. Enter these exact values in Gemini Enterprise:

| Parameter | Value |
| :--- | :--- |
| **Client ID / Secret** | From your OAuth Web client |
| **Authorization URL** | `https://accounts.google.com/o/oauth2/v2/auth?client_id=CLIENT_ID&redirect_uri=https%3A%2F%2Fvertexaisearch.cloud.google.com%2Fstatic%2Foauth%2Foauth.html&scope=https%3A%2F%2Fwww.googleapis.com%2Fauth%2Fgeminidataanalytics&include_granted_scopes=true&response_type=code&access_type=offline&prompt=consent` |
| **Token URL** | `https://oauth2.googleapis.com/token` |
| **Scopes** | *(Optional — already in Authorization URL; add space-separated scopes or `https://www.googleapis.com/auth/cloud-platform` if accessing extra GCP resources)* |

---

## Step 5: Grant User Access & Share

1. In **Gemini Enterprise → Agents**, open **`GE Analytics`** and share it with target users, groups, or your **Workforce Identity Federation (WIF)** pool.
2. Ensure those principals also hold:
   - `roles/geminidataanalytics.dataAgentUser` (on the Data Agent / project)
   - `roles/bigquery.jobUser` (on the billing project)
   - **Dataset-level** `roles/bigquery.dataViewer` on `DATASET_ID` (`ge_metrics`)

---

## Step 6: Start Using the Agent

1. Refresh the **Gemini Enterprise** web app and open **`GE Analytics`** from the Agent Gallery (or `@mention` it).
2. Complete the one-time OAuth consent prompt on first use.
3. Ask executive questions such as:
   - *"What is our daily active user trend and feature adoption breakdown over the last 30 days?"*
   - *"How many active users do we have per engine?"*
   - *"Which Gemini models are users running most often in Assistant chat?"*
   - *"Show me the top 5 custom agents (excluding skills) ranked by total sessions."*
