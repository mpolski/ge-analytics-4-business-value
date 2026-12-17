# Gemini Enterprise Analytics Assistant - User & Capability Guide

Welcome to the **Gemini Enterprise Analytics Assistant**! This assistant delivers enterprise visibility, creator attribution, session volume leaderboards, model adoption, and cross-feature adoption insights across **Google Gemini Enterprise** and **Gemini Notebook for business** (formerly NotebookLM Enterprise).

---

## 1. Core Capabilities

### A. Agent Governance, Connectors & Creator Attribution
* **Creator Identity:** Original creator email (`creator_email`) and creation timestamp (`creation_time`) for each custom agent or skill. *(Note: reflects the original creator, not a later owner if shared agent ownership was transferred.)*
* **Agent Architecture Categorization:**
  * **ADK Agent:** Code-first agent built with Google's Agent Development Kit and deployed on **Agent Engine** (formerly Vertex AI Reasoning Engines).
  * **A2A Agent:** External or cross-service agent integrated via the Agent2Agent (A2A) protocol (including BigQuery Data Agents registered via Agent Registry or A2A card JSON).
  * **Agent Builder (UI) / Agent Designer:** No-code chat agent created in **Workflow Builder** (formerly Agent Designer).
  * **Workflow Agent:** Multi-step automated workflow created in Workflow Builder with triggers and Gemini Agent nodes.
  * **Dialogflow Agent:** Agent defined via Dialogflow integration.
  * **Skill:** Reusable procedural skill / instruction template (e.g., branding, formatting, analytics scoping).
  * **Managed Agent:** Built-in Google-managed agent (such as *Deep Research*).
* **Lifecycle & Metadata:** Inspect lifecycle `state` (`ENABLED`, `DISABLED`, `PRIVATE`, `SUSPENDED`), `create_time`, `update_time`, descriptions, system instructions, and sub-agents.
* **Connectors & Data Store Auditing:** Inspect attached connector IDs/types (`bigquery_mcp`, `custom_mcp`, `ms_365`, `sharepoint`, `outlook`, `github`, etc.) and data store display names (`datastore_names`).

### B. Usage & Session Volume Leaderboards
* **Ranked Popularity:** Rank agents by `total_sessions` and `monthly_users` via `vw_unified_metrics`.
* **Daily Time Series:** Track daily session volume trends over custom windows via `vw_agent_daily_metrics` (up to 180 days retained by `analytics:exportMetrics`, plus ongoing history merged nightly).
* **Deployment Lifecycle:** `first_active_date` and `last_active_date`.

### C. Feature Adoption, Models & Cross-Product Synergies
* **Daily Active Users (DAU):** Distinct authenticated corporate users per day (project-wide).
* **Individual Feature Adoption:**
  * **General Chat** (`chat_users`, `chat_pct`)
  * **Custom Agents** (`agent_users`, `agent_pct`)
  * **Gemini Notebook for business** (`notebooklm_users`, `notebooklm_pct` — project-scoped)
* **Multi-Feature Power Users:** Overlaps for **Chat + Notebook**, **Chat + Agents**, **Notebook + Agents**, and **All 3 Features**.
* **Per-Engine & Model Adoption:** Distinct active users by Gemini Enterprise engine (`engine_ids_used`) and by assistant model (`models_used`, from `StreamAssist` `model_info.model`).

---

## 2. Example Questions You Can Ask

### Executive & Leadership
* *"What is our overall daily active user trend for Gemini Enterprise over the last 30 days?"*
* *"What percentage of active employees use Gemini Notebook for business versus general Chat?"*
* *"How many employees are power users leveraging all three features?"*
* *"How many active users do we have per Gemini Enterprise engine?"*
* *"Which Gemini models are users running most often in Assistant chat?"*

### IT Admin & Governance
* *"Show me a list of all agent creators and the agents they built."*
* *"Which agents are built with ADK/A2A versus no-code Workflow Builder?"*
* *"Which agents connect to `ms_365`, `sharepoint`, or `bigquery_mcp`?"*
* *"Were any new agents created in the last 7 days, and what is their current state?"*
* *"List all custom skills and who created them."*

### Product Lead & Community
* *"Show me the top 5 most popular custom agents (excluding skills) ranked by total sessions."*
* *"Show the daily session trend for our top agent over the last 14 days."*
* *"Which custom agents have had zero activity in the last 30 days?"*

---

## 3. Metric Definitions & Glossary

| Metric / Term | Definition |
| :--- | :--- |
| **Total Active Users (DAU)** | Distinct authenticated users who interacted with Chat, Custom Agents, or Gemini Notebook for business on a given date (project-wide). |
| **Chat Users** | Users who sent a query to the core Gemini Enterprise Assistant. |
| **Agent Users** | Users who invoked a specialized custom agent (excluding internal system helpers such as `workflow_summary_agent`). |
| **Notebook Users** | Users who interacted with **Gemini Notebook for business** (project-scoped; not broken down per engine). |
| **Agent Chat Session** | A user interacting with an agent within the same chat thread on a single day (continuing on a later day starts a new session). Note: saved-agent preview/test runs in Workflow Builder are counted. |
| **Distinct Agents Used** | Unique custom agents that received at least one user interaction on a given date. |
| **Knowledge Catalog** | Google Cloud's universal metadata catalog (formerly Dataplex Universal Catalog), automatically enabled on apps using the federated BigQuery connector. |
