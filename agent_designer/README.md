# Workflow Builder (formerly Agent Designer) & Custom Skill Guide

This directory contains the prompt template, knowledge base, and generator for exposing the **Business Value Analytics Assistant** inside **Gemini Enterprise** using the **native BigQuery connector in federated query mode (Preview)** with **Knowledge Catalog** (auto-enabled).

---

## Step 1: Generate Tailored Instructions

The generator reads `PROJECT_ID` and `DATASET_ID` (consumer dataset with authorized views) from `analytics_pipeline/.env`, embeds [`knowledge.md`](knowledge.md) into [`instructions_template.md`](instructions_template.md), and produces **two** files:

- `agent_designer/prompt.md` — for a **Workflow Builder** chat agent (designer mode)
- `agent_designer/SKILL.md` — for an **organization-wide custom skill** (recommended by Google for scoping Data Cloud federated connectors in core Gemini Enterprise chat)

```bash
python3 agent_designer/generate_prompt.py
```

---

## Step 2: Deploy (Choose One)

### Path 1: Organization-Wide Custom Skill (Recommended for Core Chat)
1. In the Gemini Enterprise web app, open **Skills** and upload/create a skill from the generated **`agent_designer/SKILL.md`**.
2. Share and enable the skill for your target users/groups (via **Manage skills**).
3. Ensure your app has the native **BigQuery** data store attached in **Federated query** mode (with **Knowledge Catalog** auto-enabled on **Configurations → Assistant**). Users can now ask analytics questions directly in core chat, and the skill strictly scopes queries to `<PROJECT_ID>.<DATASET_ID>.vw_*`.

### Path 2: Workflow Builder Chat Agent (Designer Mode)
> **Important:** Per Google Cloud documentation, conversational prompts cannot connect to *Cloud sources* (such as BigQuery). Create the chat agent in **designer mode**. (Also verify in-UI if attaching BigQuery to a multi-step **Workflow** node, as BigQuery is not yet in the documented Workflow connector list.)

1. Open **Gemini Enterprise** → **Workflow Builder** → create a new **Chat agent** in **designer mode**.
2. Configure the main agent node:

| Field | Recommended Value |
| :--- | :--- |
| **Name** | `Business Value Agent` |
| **Description** | `Executive reporting, adoption trends, feature overlap (Chat vs. Gemini Notebook for business vs. Agents), model usage, leaderboards, and creator governance.` |
| **Model** | `Gemini 3.8 Flash` (or a Gemini 4 model such as Argon/Carbon/Hydrogen/Neon if enabled) |
| **Instructions** | Paste the entire contents of generated **`agent_designer/prompt.md`** |
| **Data and tools** | Click **Add data sources & tools** → attach your native **BigQuery** federated data store (with `execute_sql_readonly`, `get_table_info`, `list_table_ids`, `get_dataset_info`, `list_dataset_ids`, and `get_query_results` enabled). |

3. Optionally add **Starter prompts** (note: Gemini Enterprise shows a random selection of up to three at a time):
   - *"What can you help me with?"*
   - *"What is our daily active user trend for the last 30 days?"*
   - *"What is the feature adoption breakdown between Chat, Gemini Notebook for business, and Agents this week?"*
   - *"How many active users do we have per engine?"*
   - *"Which Gemini models are users running most often in Assistant chat?"*
   - *"Show me the top 5 custom agents (excluding skills) ranked by total sessions."*
   - *"Show me all agent creators and the connectors their agents use."*
4. Save, publish, and share with authorized users/groups.

---

## Optional: Programmatic Creation (Experimental)

> **Warning:** [`create_agent.py`](create_agent.py) uses `lowCodeAgentDefinition`, which is **not** part of the publicly documented `v1alpha` Agent REST schema and may change without notice. Prefer Path 1 or Path 2 above.

```bash
TARGET_ENGINE_ID="your-single-engine-id" uv run python agent_designer/create_agent.py
```
*(Sets `AGENT_MODEL` from `.env`, defaults to `gemini-3.8-flash`, and omits the output-only `state` field. Attach the BigQuery federated data store and deploy from Workflow Builder afterward.)*
