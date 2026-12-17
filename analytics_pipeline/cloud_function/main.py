"""
Cloud Function (2nd gen): ge-analytics-nightly-sync
Periodic synchronization for Gemini Enterprise and Gemini Notebook for business analytics.
  1. Fetches live agent metadata across configured/discovered engines (all assistants,
     paginated, per-agent GET details, explicit BigQuery schema, MERGE into RAW_DATASET_ID.agent_names).
  2. Reconciles display names from gemini_enterprise_user_activity (deduplicated by latest timestamp).
  3. Exports Discovery Engine analytics metrics per engine into fresh empty staging tables,
     polls all operations, and MERGEs into RAW_DATASET_ID.agent_session_metrics.
"""

from __future__ import annotations

import datetime as dt
import json
import os
import re
import time
import uuid
from concurrent.futures import ThreadPoolExecutor, as_completed

import functions_framework
import requests
from google.auth import default
from google.auth.transport.requests import Request
from google.cloud import bigquery
from requests.adapters import HTTPAdapter
from urllib3.util.retry import Retry

MAX_RETENTION_DAYS = 180

AGENT_NAMES_SCHEMA = [
    bigquery.SchemaField("agent_id", "STRING"),
    bigquery.SchemaField("display_name", "STRING"),
    bigquery.SchemaField("engine_id", "STRING"),
    bigquery.SchemaField("description", "STRING"),
    bigquery.SchemaField("system_instructions", "STRING"),
    bigquery.SchemaField("datastore_ids", "STRING"),
    bigquery.SchemaField("datastore_names", "STRING"),
    bigquery.SchemaField("connector_ids", "STRING"),
    bigquery.SchemaField("connector_types", "STRING"),
    bigquery.SchemaField("agent_type", "STRING"),
    bigquery.SchemaField("state", "STRING"),
    bigquery.SchemaField("create_time", "TIMESTAMP"),
    bigquery.SchemaField("update_time", "TIMESTAMP"),
    bigquery.SchemaField("sub_agents", "STRING"),
]


def get_de_base_url(location: str) -> str:
    """Returns the Discovery Engine regional endpoint for the given location."""
    loc = (location or "global").strip().lower()
    if loc == "global":
        return "https://discoveryengine.googleapis.com"
    return f"https://{loc}-discoveryengine.googleapis.com"


def get_auth_token() -> str:
    """Obtains access token from Application Default Credentials."""
    credentials, _ = default(scopes=["https://www.googleapis.com/auth/cloud-platform"])
    credentials.refresh(Request())
    return credentials.token


def create_http_session() -> requests.Session:
    session = requests.Session()
    retries = Retry(
        total=3,
        backoff_factor=1,
        status_forcelist=[429, 500, 502, 503, 504],
        raise_on_status=False,
    )
    adapter = HTTPAdapter(pool_connections=30, pool_maxsize=30, max_retries=retries)
    session.mount("https://", adapter)
    session.mount("http://", adapter)
    return session


def fetch_all_pages(
    session: requests.Session,
    base_url: str,
    headers: dict,
    items_key: str,
    extra_params: dict | None = None,
) -> list:
    results = []
    params = dict(extra_params or {})
    while True:
        try:
            res = session.get(base_url, headers=headers, params=params, timeout=(10, 30))
        except (requests.exceptions.Timeout, requests.exceptions.ConnectionError) as e:
            print(f"⚠️ Network error connecting to {base_url}: {e}")
            break
        if res.status_code != 200:
            print(f"⚠️ Error fetching {base_url}: HTTP {res.status_code} - {res.text[:300]}")
            break
        data = res.json()
        results.extend(data.get(items_key, []))
        page_token = data.get("nextPageToken")
        if not page_token:
            break
        params["pageToken"] = page_token
    return results


def resolve_target_engines(
    session: requests.Session,
    de_base_url: str,
    project_id: str,
    location: str,
    engine_input: str,
    headers: dict,
) -> list[str]:
    """Resolves explicit comma-separated engine IDs or auto-discovers all engines."""
    raw = (engine_input or "").strip()
    if raw and raw.upper() not in ("ALL", "AUTO", "*"):
        return [e.strip() for e in raw.split(",") if e.strip()]

    list_url = f"{de_base_url}/v1/projects/{project_id}/locations/{location}/collections/default_collection/engines"
    engines = fetch_all_pages(session, list_url, headers, "engines")
    return [e["name"].split("/")[-1] for e in engines if e.get("name")]


def normalize_connector_type(conn_id: str) -> str:
    """Derives connector type preserving multi-word IDs like bigquery_mcp or custom_mcp."""
    if not conn_id:
        return ""
    cleaned = re.sub(r"_[0-9]{6,}$", "", conn_id)
    cleaned = re.sub(r"-[a-z0-9]{4,8}$", "", cleaned)
    return cleaned.lower()


def extract_connector_info(conn_name: str, data_source: str | None = None) -> tuple[str, str]:
    conn_id = ""
    if conn_name:
        m = re.search(r"collections/([^/]+)/dataConnector", conn_name)
        if m:
            conn_id = m.group(1)
        else:
            parts = conn_name.strip("/").split("/")
            if len(parts) >= 2 and parts[-1] == "dataConnector":
                conn_id = parts[-2]
            elif parts and parts[-1] != "dataConnector":
                conn_id = parts[-1]

    ctype = (data_source or "").strip().lower()
    if not ctype and conn_id:
        ctype = normalize_connector_type(conn_id)
    return conn_id, ctype


def _add_datastore_specs(specs_container, target_set: set[str]) -> None:
    if isinstance(specs_container, dict):
        specs = specs_container.get("specs", [])
    elif isinstance(specs_container, list):
        specs = specs_container
    else:
        specs = []
    for spec in specs:
        if isinstance(spec, dict):
            ds = spec.get("dataStore", "").split("/")[-1]
            if ds:
                target_set.add(ds)


def _add_connector(
    dc: dict, id_set: set[str], type_set: set[str], seen_explicit_ids: set[str]
) -> None:
    if not isinstance(dc, dict):
        return
    cid, ctype = extract_connector_info(dc.get("name", ""), dc.get("dataSource"))
    if cid:
        id_set.add(cid)
        seen_explicit_ids.add(cid)
    if ctype:
        type_set.add(ctype)


def parse_agent_record(agt_data: dict, engine_id: str, ds_lookup: dict) -> dict | None:
    agent_name_path = agt_data.get("name", "")
    aid = agent_name_path.split("/")[-1] if agent_name_path else ""
    if not aid or aid in ("workflow_summary_agent", "default_assistant"):
        return None

    display_name = agt_data.get("displayName", agt_data.get("draftDisplayName", "Unknown"))
    description = agt_data.get("description", agt_data.get("draftDescription", ""))
    state = agt_data.get("state") or ""
    create_time = agt_data.get("createTime") or None
    update_time = agt_data.get("updateTime") or None

    agent_type = "Unknown"
    system_instructions = ""
    sub_agents_str = ""
    agent_datastore_ids: set[str] = set()
    agent_connector_ids: set[str] = set()
    agent_connector_types: set[str] = set()
    explicit_connector_ids: set[str] = set()

    _add_datastore_specs(agt_data.get("dataStoreSpecs"), agent_datastore_ids)

    if "adkAgentDefinition" in agt_data:
        agent_type = "ADK Agent"
    elif "a2aAgentDefinition" in agt_data:
        agent_type = "A2A Agent"
    elif "dialogflowAgentDefinition" in agt_data:
        agent_type = "Dialogflow Agent"
    elif "managedAgentDefinition" in agt_data:
        agent_type = "Managed Agent"
    elif "lowCodeAgentDefinition" in agt_data:
        agent_type = "Agent Builder (UI)"
        builder_def = agt_data["lowCodeAgentDefinition"]
        agents_list = builder_def.get(
            "deployedNodes",
            builder_def.get(
                "draftAgents",
                builder_def.get("nodes", builder_def.get("agents", [])),
            ),
        )
        root_id = builder_def.get(
            "deployedRootAgentId",
            builder_def.get(
                "rootAgentId",
                builder_def.get("draftRootAgentId", "root_agent"),
            ),
        )
        sub_instructions = []
        sub_agent_names = []
        for a in agents_list:
            node = a.get("llmAgentNode", {})
            inst = node.get("instruction", "")
            if a.get("id") != root_id:
                sub_agent_names.append(a.get("displayName", "Sub-Agent"))
            if inst:
                if a.get("id") == root_id:
                    system_instructions = inst + (
                        "\n\n" + system_instructions if system_instructions else ""
                    )
                else:
                    sub_instructions.append(f"[{a.get('displayName', 'Sub-Agent')}] {inst}")
            _add_datastore_specs(node.get("dataStoreSpecs"), agent_datastore_ids)
            for conn in node.get("dataConnectors", []):
                _add_connector(conn, agent_connector_ids, agent_connector_types, explicit_connector_ids)
            for sel in node.get("connectorToolSelections", []):
                _add_connector(
                    sel.get("dataConnector", {}),
                    agent_connector_ids,
                    agent_connector_types,
                    explicit_connector_ids,
                )
        if sub_instructions:
            system_instructions += "\nSub-Agent Instructions:\n" + "\n".join(sub_instructions)
        sub_agents_str = ", ".join(sub_agent_names)

    elif "workflowAgentDefinition" in agt_data:
        agent_type = "Workflow Agent"
        wf = agt_data["workflowAgentDefinition"]
        agent_flow = wf.get("agentFlow", {})
        flow_nodes = agent_flow.get("nodes", []) or wf.get("workflowDefinition", {}).get("nodes", [])
        wf_instructions = []
        for fn in flow_nodes:
            trig = fn.get("connectorEventTrigger", {})
            if trig:
                _add_connector(
                    trig.get("dataConnector", {}),
                    agent_connector_ids,
                    agent_connector_types,
                    explicit_connector_ids,
                )
                _add_datastore_specs(trig.get("dataStoreSpecs"), agent_datastore_ids)
            ag_node = fn.get("agentNode", {})
            if ag_node:
                inst = ag_node.get("instruction", "")
                dname = fn.get("displayName", fn.get("id", "Agent Node"))
                if inst:
                    wf_instructions.append(f"[{dname}] {inst}")
                for sel in ag_node.get("connectorToolSelections", []):
                    _add_connector(
                        sel.get("dataConnector", {}),
                        agent_connector_ids,
                        agent_connector_types,
                        explicit_connector_ids,
                    )
                _add_datastore_specs(ag_node.get("dataStoreSpecs"), agent_datastore_ids)
        if wf_instructions:
            system_instructions = "\n\n".join(wf_instructions)

    elif "skillAgentDefinition" in agt_data:
        agent_type = "Skill"
        sk = agt_data["skillAgentDefinition"]
        if "instruction" in sk:
            system_instructions = sk["instruction"]

    if not system_instructions:
        instructions_obj = agt_data.get("instructions", {})
        sys_inst_list = instructions_obj.get("systemInstructions", []) if isinstance(instructions_obj, dict) else []
        extracted = [item.get("instruction", "") for item in sys_inst_list if isinstance(item, dict) and item.get("instruction")]
        if extracted:
            system_instructions = "\n".join(extracted)

    for ds in agent_datastore_ids:
        m = re.match(r"^([a-zA-Z0-9_\-]+_[0-9]{6,})_(.+)$", ds)
        if m:
            cid = m.group(1)
            agent_connector_ids.add(cid)
            if cid not in explicit_connector_ids:
                ctype = normalize_connector_type(cid)
                if ctype:
                    agent_connector_types.add(ctype)

    sorted_ds = sorted(agent_datastore_ids)
    return {
        "agent_id": aid,
        "display_name": display_name,
        "engine_id": engine_id,
        "description": description,
        "system_instructions": system_instructions,
        "datastore_ids": ",".join(sorted_ds),
        "datastore_names": ",".join(ds_lookup.get(ds, ds) for ds in sorted_ds),
        "connector_ids": ",".join(sorted(agent_connector_ids)),
        "connector_types": ",".join(sorted(agent_connector_types)),
        "agent_type": agent_type,
        "state": state,
        "create_time": create_time,
        "update_time": update_time,
        "sub_agents": sub_agents_str,
    }


def _fetch_agent_detail(
    session: requests.Session, de_base_url: str, headers: dict, agt: dict, engine_id: str, ds_lookup: dict
) -> tuple[dict | None, str | None]:
    name = agt.get("name", "")
    if not name:
        return None, None
    err = None
    data = agt
    try:
        res = session.get(f"{de_base_url}/v1alpha/{name}", headers=headers, timeout=(10, 20))
        if res.status_code == 200:
            data = res.json()
        else:
            err = f"{name.split('/')[-1]}: HTTP {res.status_code}"
    except Exception as e:
        err = f"{name.split('/')[-1]}: {e}"
    return parse_agent_record(data, engine_id, ds_lookup), err


def fetch_and_sync_agent_names(
    bq_client: bigquery.Client,
    session: requests.Session,
    de_base_url: str,
    project_id: str,
    location: str,
    target_engines: list[str],
    raw_dataset_id: str,
    headers: dict,
) -> int:
    """Step 1: Fetch active agent definitions (with GET details) and MERGE into agent_names."""
    ds_lookup: dict[str, str] = {}
    ds_url = f"{de_base_url}/v1/projects/{project_id}/locations/{location}/collections/default_collection/dataStores"
    for ds in fetch_all_pages(session, ds_url, headers, "dataStores"):
        ds_id = ds.get("name", "").split("/")[-1]
        if ds_id:
            ds_lookup[ds_id] = ds.get("displayName", ds_id)

    raw_agents: list[tuple[dict, str]] = []
    for eng in target_engines:
        engine_path = f"projects/{project_id}/locations/{location}/collections/default_collection/engines/{eng}"
        assistants = fetch_all_pages(
            session, f"{de_base_url}/v1alpha/{engine_path}/assistants", headers, "assistants"
        )
        if not assistants:
            assistants = [{"name": f"{engine_path}/assistants/default_assistant"}]
        for ast in assistants:
            ast_name = ast.get("name")
            if not ast_name:
                continue
            discovered = fetch_all_pages(
                session,
                f"{de_base_url}/v1alpha/{ast_name}/agents",
                headers,
                "agents",
                extra_params={"pageSize": 1000},
            )
            for a in discovered:
                raw_agents.append((a, eng))

    if not raw_agents:
        print("ℹ️ No agents discovered across target engines.")
        return 0

    rows_by_id: dict[str, dict] = {}
    detail_errors: list[str] = []
    workers = min(16, max(4, len(raw_agents) // 25))
    with ThreadPoolExecutor(max_workers=workers) as executor:
        futures = [
            executor.submit(_fetch_agent_detail, session, de_base_url, headers, agt, eng, ds_lookup)
            for agt, eng in raw_agents
        ]
        for future in as_completed(futures):
            rec, err = future.result()
            if rec:
                rows_by_id[rec["agent_id"]] = rec
            if err:
                detail_errors.append(err)

    if detail_errors:
        print(f"⚠️ {len(detail_errors)} agent detail GET(s) fell back to list payload (sample: {detail_errors[:3]}).")

    rows_to_insert = list(rows_by_id.values())
    if not rows_to_insert:
        return 0

    table_ref = f"{project_id}.{raw_dataset_id}.agent_names"
    bq_client.query(
        f"""
        ALTER TABLE `{table_ref}`
          ADD COLUMN IF NOT EXISTS state STRING,
          ADD COLUMN IF NOT EXISTS create_time TIMESTAMP,
          ADD COLUMN IF NOT EXISTS update_time TIMESTAMP;
        """
    ).result()

    staging_table = f"{project_id}.{raw_dataset_id}._staging_agent_names_{uuid.uuid4().hex[:12]}"
    job_config = bigquery.LoadJobConfig(
        schema=AGENT_NAMES_SCHEMA,
        write_disposition=bigquery.WriteDisposition.WRITE_TRUNCATE,
    )
    try:
        load_job = bq_client.load_table_from_json(rows_to_insert, staging_table, job_config=job_config)
        load_job.result()

        merge_sql = f"""
        MERGE INTO `{table_ref}` T
        USING `{staging_table}` S
        ON T.agent_id = S.agent_id
        WHEN MATCHED THEN
          UPDATE SET
            display_name = S.display_name,
            engine_id = S.engine_id,
            agent_type = S.agent_type,
            state = S.state,
            create_time = S.create_time,
            update_time = S.update_time,
            description = S.description,
            system_instructions = S.system_instructions,
            datastore_ids = S.datastore_ids,
            datastore_names = S.datastore_names,
            connector_ids = S.connector_ids,
            connector_types = S.connector_types,
            sub_agents = S.sub_agents
        WHEN NOT MATCHED THEN
          INSERT (
            agent_id, display_name, engine_id, agent_type, state, create_time, update_time,
            description, system_instructions, datastore_ids, datastore_names,
            connector_ids, connector_types, sub_agents
          )
          VALUES (
            S.agent_id, S.display_name, S.engine_id, S.agent_type, S.state, S.create_time, S.update_time,
            S.description, S.system_instructions, S.datastore_ids, S.datastore_names,
            S.connector_ids, S.connector_types, S.sub_agents
          );
        """
        bq_client.query(merge_sql).result()
        print(f"✅ Merged {len(rows_to_insert)} agent definitions into {table_ref}.")
    finally:
        bq_client.delete_table(staging_table, not_found_ok=True)

    return len(rows_to_insert)


def reconcile_audit_log_names(bq_client: bigquery.Client, project_id: str, raw_dataset_id: str) -> None:
    """Step 2: Reconcile display names from user activity logs (deduplicated by latest timestamp)."""
    reconcile_sql = f"""
    MERGE INTO `{project_id}.{raw_dataset_id}.agent_names` T
    USING (
      SELECT
        agent_id,
        display_name,
        engine_id,
        'Agent Designer' AS agent_type
      FROM (
        SELECT
          timestamp,
          REGEXP_EXTRACT(
            COALESCE(
              JSON_VALUE(jp_str, '$.request.agentsSpec.agentSpecs[0].agentId'),
              JSON_VALUE(jp_str, '$.request.agentsspec.agentspecs[0].agentid')
            ),
            r'([^/]+)$'
          ) AS agent_id,
          COALESCE(
            JSON_VALUE(jp_str, '$.response.agentInfo.displayName'),
            JSON_VALUE(jp_str, '$.response.agentinfo.displayname')
          ) AS display_name,
          REGEXP_EXTRACT(
            COALESCE(
              JSON_VALUE(jp_str, '$.request.name'),
              JSON_VALUE(jp_str, '$.response.agentInfo.spiffeId'),
              JSON_VALUE(jp_str, '$.response.agentinfo.spiffeid')
            ),
            r'engines/([^/]+)'
          ) AS engine_id
        FROM (
          SELECT timestamp, TO_JSON_STRING(jsonPayload) AS jp_str
          FROM `{project_id}.{raw_dataset_id}.discoveryengine_googleapis_com_gemini_enterprise_user_activity`
        )
      )
      WHERE display_name IS NOT NULL
        AND display_name != ''
        AND display_name != '<elided>'
        AND agent_id IS NOT NULL
        AND agent_id NOT IN ('workflow_summary_agent', 'default_assistant')
      QUALIFY ROW_NUMBER() OVER (PARTITION BY agent_id ORDER BY timestamp DESC) = 1
    ) S
    ON T.agent_id = S.agent_id
    WHEN MATCHED AND (T.display_name IS NULL OR T.display_name = '' OR T.display_name = 'My Agent' OR T.display_name = 'Unknown Name') THEN
      UPDATE SET
        T.display_name = S.display_name,
        T.agent_type = COALESCE(NULLIF(T.agent_type, 'Unknown'), S.agent_type),
        T.engine_id = COALESCE(NULLIF(T.engine_id, ''), S.engine_id)
    WHEN NOT MATCHED THEN
      INSERT (agent_id, display_name, engine_id, agent_type)
      VALUES (S.agent_id, S.display_name, S.engine_id, S.agent_type);
    """
    try:
        bq_client.query(reconcile_sql).result()
        print("✅ Reconciled agent names from user activity logs.")
    except Exception as e:
        print(f"ℹ️ Reconcile skipped or table empty: {e}")


def resolve_start_date(start_date_str: str | None) -> dict | None:
    if not start_date_str or not start_date_str.strip():
        return None
    today_utc = dt.datetime.now(dt.timezone.utc).date()
    earliest = today_utc - dt.timedelta(days=MAX_RETENTION_DAYS)
    target = dt.date.fromisoformat(start_date_str.strip())
    target = min(max(target, earliest), today_utc)
    return {"year": target.year, "month": target.month, "day": target.day}


def export_and_merge_metrics(
    bq_client: bigquery.Client,
    session: requests.Session,
    de_base_url: str,
    project_id: str,
    location: str,
    target_engines: list[str],
    raw_dataset_id: str,
    headers: dict,
    start_date_str: str | None = None,
) -> tuple[bool, list[str], list[str]]:
    """Step 3: Export each engine into a fresh empty staging table, poll all, and MERGE."""
    if len(target_engines) > 5:
        print(
            f"⚠️ Warning: {len(target_engines)} engines queued; analytics:exportMetrics quota "
            "is 5 calls/day per project and 25/day per org."
        )

    start_date_obj = resolve_start_date(start_date_str)
    target_table = f"{project_id}.{raw_dataset_id}.agent_session_metrics"
    run_id = uuid.uuid4().hex[:10]

    pending: list[dict] = []
    succeeded: list[str] = []
    errors: list[str] = []

    for engine_id in target_engines:
        safe_eng = re.sub(r"[^a-zA-Z0-9_]", "_", engine_id)[:36]
        staging_id = f"_staging_metrics_{safe_eng}_{run_id}"
        staging_fqn = f"{project_id}.{raw_dataset_id}.{staging_id}"
        try:
            bq_client.create_table(bigquery.Table(staging_fqn), exists_ok=True)
        except Exception as e:
            errors.append(f"{engine_id}: staging create failed ({e})")
            continue

        payload: dict = {
            "outputConfig": {
                "bigqueryDestination": {
                    "datasetId": raw_dataset_id,
                    "tableId": staging_id,
                }
            }
        }
        if start_date_obj:
            payload["startDate"] = start_date_obj

        url = f"{de_base_url}/v1alpha/projects/{project_id}/locations/{location}/collections/default_collection/engines/{engine_id}/analytics:exportMetrics"
        try:
            res = session.post(url, headers=headers, json=payload, timeout=(10, 30))
            if res.status_code == 200:
                op_name = res.json().get("name")
                pending.append({"engine_id": engine_id, "staging_fqn": staging_fqn, "op_name": op_name})
                print(f"✅ Triggered export for '{engine_id}': {op_name}")
            else:
                errors.append(f"{engine_id}: HTTP {res.status_code} - {res.text[:200]}")
                bq_client.delete_table(staging_fqn, not_found_ok=True)
        except Exception as e:
            errors.append(f"{engine_id}: request error ({e})")
            bq_client.delete_table(staging_fqn, not_found_ok=True)

    # Poll all pending operations (up to ~3 minutes inside Cloud Function timeout)
    completed: list[dict] = []
    remaining = list(pending)
    for _ in range(36):
        if not remaining:
            break
        still_running = []
        for item in remaining:
            try:
                poll_res = session.get(f"{de_base_url}/v1alpha/{item['op_name']}", headers=headers, timeout=(10, 20))
                if poll_res.status_code == 200:
                    data = poll_res.json()
                    if data.get("done"):
                        if "error" in data:
                            errors.append(f"{item['engine_id']}: {data['error']}")
                            bq_client.delete_table(item["staging_fqn"], not_found_ok=True)
                        else:
                            completed.append(item)
                        continue
            except Exception as e:
                print(f"⚠️ Poll error for '{item['engine_id']}': {e}")
            still_running.append(item)
        remaining = still_running
        if remaining:
            time.sleep(5)

    for item in remaining:
        errors.append(f"{item['engine_id']}: timed out polling {item['op_name']}")
        bq_client.delete_table(item["staging_fqn"], not_found_ok=True)

    for item in completed:
        staging_fqn = item["staging_fqn"]
        try:
            tbl = bq_client.get_table(staging_fqn)
            if not tbl.schema:
                print(f"ℹ️ Export for '{item['engine_id']}' returned empty schema (no rows); skipping MERGE.")
                succeeded.append(f"{item['engine_id']}: empty")
                continue

            merge_sql = f"""
            MERGE INTO `{target_table}` T
            USING (
              SELECT
                CAST(date AS DATE) AS date,
                CAST(agent_name AS STRING) AS agent_name,
                CAST(agent_session_count AS INT64) AS agent_session_count,
                CAST(monthly_agent_active_user_count AS INT64) AS monthly_agent_active_user_count
              FROM `{staging_fqn}`
              WHERE date IS NOT NULL AND agent_name IS NOT NULL
              QUALIFY ROW_NUMBER() OVER (PARTITION BY CAST(date AS DATE), CAST(agent_name AS STRING) ORDER BY agent_session_count DESC) = 1
            ) S
            ON T.date = S.date AND T.agent_name = S.agent_name
            WHEN MATCHED THEN
              UPDATE SET
                agent_session_count = S.agent_session_count,
                monthly_agent_active_user_count = S.monthly_agent_active_user_count
            WHEN NOT MATCHED THEN
              INSERT (date, agent_name, agent_session_count, monthly_agent_active_user_count)
              VALUES (S.date, S.agent_name, S.agent_session_count, S.monthly_agent_active_user_count);
            """
            bq_client.query(merge_sql).result()
            succeeded.append(f"{item['engine_id']}: merged")
            print(f"✅ Merged metrics for '{item['engine_id']}' into {target_table}.")
        except Exception as e:
            errors.append(f"{item['engine_id']}: merge failed ({e})")
        finally:
            bq_client.delete_table(staging_fqn, not_found_ok=True)

    return (len(succeeded) > 0 and len(errors) == 0), succeeded, errors


@functions_framework.http
def sync_metrics(request):
    """HTTP Cloud Function entrypoint for Cloud Scheduler or manual trigger."""
    project_id = os.getenv("PROJECT_ID", "").strip()
    if not project_id:
        return (
            json.dumps({"status": "error", "message": "PROJECT_ID environment variable is required."}),
            500,
            {"Content-Type": "application/json"},
        )

    engine_input = os.getenv("ENGINE_ID", "ALL")
    dataset_id = os.getenv("DATASET_ID", "ge_metrics")
    raw_dataset_id = os.getenv("RAW_DATASET_ID") or f"{dataset_id}_raw"
    location = os.getenv("GE_LOCATION", "global")
    bq_location = os.getenv("BQ_LOCATION") or None
    start_date_str = os.getenv("METRICS_START_DATE") or None

    de_base_url = get_de_base_url(location)
    print(f"🚀 Starting Analytics Sync | project={project_id} | raw_dataset={raw_dataset_id} | endpoint={de_base_url}")

    try:
        token = get_auth_token()
        headers = {
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
            "x-goog-user-project": project_id,
        }
        session = create_http_session()
        bq_client = bigquery.Client(project=project_id, location=bq_location)

        target_engines = resolve_target_engines(
            session, de_base_url, project_id, location, engine_input, headers
        )
        if not target_engines:
            raise RuntimeError(
                f"No Gemini Enterprise engines found for ENGINE_ID='{engine_input}' in location '{location}'."
            )

        agent_count = fetch_and_sync_agent_names(
            bq_client, session, de_base_url, project_id, location, target_engines, raw_dataset_id, headers
        )
        reconcile_audit_log_names(bq_client, project_id, raw_dataset_id)

        all_ok, succeeded, errors = export_and_merge_metrics(
            bq_client, session, de_base_url, project_id, location, target_engines, raw_dataset_id, headers, start_date_str
        )

        status_code = 200 if all_ok else (207 if succeeded else 500)
        response_data = {
            "status": "success" if all_ok else ("partial_success" if succeeded else "error"),
            "project_id": project_id,
            "raw_dataset_id": raw_dataset_id,
            "engines": target_engines,
            "agents_synced": agent_count,
            "metrics_succeeded": succeeded,
            "metrics_errors": errors,
        }
        return (json.dumps(response_data), status_code, {"Content-Type": "application/json"})
    except Exception as e:
        print(f"❌ Sync execution failed: {e}")
        return (json.dumps({"status": "error", "message": str(e)}), 500, {"Content-Type": "application/json"})
