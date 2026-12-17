"""
Script Name: fetch_agent_names.py
Description:
  Queries the Discovery Engine REST API across configured Gemini Enterprise engines
  (`ENGINE_ID` or `ALL`) to extract custom agent metadata (display names, state,
  create/update timestamps, architecture types, descriptions, system instructions,
  connected tools/connectors, data stores, and sub-agents).
  Loads records with an explicit BigQuery schema into a unique staging table and
  MERGEs into `<PROJECT_ID>.<RAW_DATASET_ID>.agent_names` so deleted agents are
  preserved for historical analytics.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor, as_completed

import requests
from dotenv import load_dotenv
from google.auth import default
from google.auth.transport.requests import Request
from requests.adapters import HTTPAdapter
from urllib3.util.retry import Retry

AGENT_NAMES_SCHEMA = (
    "agent_id:STRING,"
    "display_name:STRING,"
    "engine_id:STRING,"
    "description:STRING,"
    "system_instructions:STRING,"
    "datastore_ids:STRING,"
    "datastore_names:STRING,"
    "connector_ids:STRING,"
    "connector_types:STRING,"
    "agent_type:STRING,"
    "state:STRING,"
    "create_time:TIMESTAMP,"
    "update_time:TIMESTAMP,"
    "sub_agents:STRING"
)


def get_de_base_url(location: str) -> str:
    """Returns the Discovery Engine regional endpoint for the given location."""
    loc = (location or "global").strip().lower()
    if loc == "global":
        return "https://discoveryengine.googleapis.com"
    return f"https://{loc}-discoveryengine.googleapis.com"


def get_auth_token() -> str:
    """Obtains access token via gcloud CLI first, falling back to ADC."""
    try:
        token = (
            subprocess.check_output(
                ["gcloud", "auth", "print-access-token"],
                stderr=subprocess.DEVNULL,
            )
            .decode()
            .strip()
        )
        if token:
            return token
    except Exception:
        pass

    try:
        credentials, _ = default(
            scopes=["https://www.googleapis.com/auth/cloud-platform"]
        )
        credentials.refresh(Request())
        return credentials.token
    except Exception as e:
        print(f"❌ Failed to obtain Google Cloud credentials: {e}")
        sys.exit(1)


def create_http_session() -> requests.Session:
    """Creates an HTTP Session with connection pooling and retries."""
    session = requests.Session()
    retries = Retry(
        total=3,
        backoff_factor=1,
        status_forcelist=[429, 500, 502, 503, 504],
        raise_on_status=False,
    )
    adapter = HTTPAdapter(pool_connections=50, pool_maxsize=50, max_retries=retries)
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
    """Handles pagination for Discovery Engine list APIs."""
    results = []
    params = dict(extra_params or {})
    while True:
        try:
            res = session.get(base_url, headers=headers, params=params, timeout=(10, 30))
        except (requests.exceptions.Timeout, requests.exceptions.ConnectionError) as e:
            print(f"⚠️ Network error connecting to {base_url}: {e}")
            break
        if res.status_code != 200:
            print(f"⚠️ Error fetching {base_url}: {res.status_code} - {res.text[:300]}")
            break
        data = res.json()
        results.extend(data.get(items_key, []))
        page_token = data.get("nextPageToken")
        if not page_token:
            break
        params["pageToken"] = page_token
    return results


def normalize_connector_type(conn_id: str) -> str:
    """Derives connector type preserving multi-word IDs like bigquery_mcp or custom_mcp."""
    if not conn_id:
        return ""
    # Strip trailing numeric timestamp suffix (e.g. bigquery_mcp_1788304478814 -> bigquery_mcp)
    cleaned = re.sub(r"_[0-9]{6,}$", "", conn_id)
    # Strip short random instance suffix after hyphen (e.g. sharepoint-y6czq -> sharepoint)
    cleaned = re.sub(r"-[a-z0-9]{4,8}$", "", cleaned)
    return cleaned.lower()


def extract_connector_info(conn_name: str, data_source: str | None = None) -> tuple[str, str]:
    """Extracts clean connector_id and connector_type from resource paths or dataSource."""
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


def parse_agent_record(agt_data: dict, engine_name: str, ds_lookup: dict) -> dict | None:
    """Parses a Discovery Engine Agent resource dict into a BigQuery row."""
    raw_agt_name = agt_data.get("name", "")
    if not raw_agt_name:
        return None

    agent_id = str(raw_agt_name.split("/")[-1])
    if agent_id in ("workflow_summary_agent", "default_assistant"):
        return None

    display_name = agt_data.get("displayName", agt_data.get("draftDisplayName", "Unknown"))
    description_string = agt_data.get("description", agt_data.get("draftDescription", ""))
    state = agt_data.get("state") or ""
    create_time = agt_data.get("createTime") or None
    update_time = agt_data.get("updateTime") or None

    system_instructions_string = ""
    sub_agents_str = ""
    agent_type = "Unknown"

    agent_datastore_ids: set[str] = set()
    agent_connector_ids: set[str] = set()
    agent_connector_types: set[str] = set()
    explicit_connector_ids: set[str] = set()

    # Top-level Agent.dataStoreSpecs (documented in public v1alpha Agent schema)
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
        # Undocumented v1alpha field returned for Workflow Builder chat agents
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
                    system_instructions_string = inst + (
                        "\n\n" + system_instructions_string if system_instructions_string else ""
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
            system_instructions_string += "\nSub-Agent Instructions:\n" + "\n".join(sub_instructions)
        sub_agents_str = ", ".join(sub_agent_names)

    elif "workflowAgentDefinition" in agt_data:
        # Undocumented v1alpha field returned for Workflow Builder workflows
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
            system_instructions_string = "\n\n".join(wf_instructions)

    elif "skillAgentDefinition" in agt_data:
        # Undocumented v1alpha field returned for custom skills
        agent_type = "Skill"
        sk = agt_data["skillAgentDefinition"]
        if "instruction" in sk:
            system_instructions_string = sk["instruction"]

    if not system_instructions_string:
        instructions_obj = agt_data.get("instructions", {})
        sys_inst_list = instructions_obj.get("systemInstructions", []) if isinstance(instructions_obj, dict) else []
        extracted_prompts = [item.get("instruction", "") for item in sys_inst_list if isinstance(item, dict) and item.get("instruction")]
        if extracted_prompts:
            system_instructions_string = "\n".join(extracted_prompts)

    # Derive connector ID and type from datastores only if that connector wasn't already explicitly recorded
    for ds in agent_datastore_ids:
        m = re.match(r"^([a-zA-Z0-9_\-]+_[0-9]{6,})_(.+)$", ds)
        if m:
            cid = m.group(1)
            agent_connector_ids.add(cid)
            if cid not in explicit_connector_ids:
                ctype = normalize_connector_type(cid)
                if ctype:
                    agent_connector_types.add(ctype)

    engine_id_clean = engine_name.split("/")[-1] if engine_name else "default_engine"
    sorted_ds_ids = sorted(agent_datastore_ids)

    return {
        "agent_id": agent_id,
        "display_name": display_name,
        "engine_id": str(engine_id_clean),
        "description": description_string,
        "system_instructions": system_instructions_string,
        "datastore_ids": ",".join(sorted_ds_ids),
        "datastore_names": ",".join(ds_lookup.get(ds, ds) for ds in sorted_ds_ids),
        "connector_ids": ",".join(sorted(agent_connector_ids)),
        "connector_types": ",".join(sorted(agent_connector_types)),
        "agent_type": agent_type,
        "state": state,
        "create_time": create_time,
        "update_time": update_time,
        "sub_agents": sub_agents_str,
    }


def process_single_agent(
    session: requests.Session,
    headers: dict,
    de_base_url: str,
    agt: dict,
    engine_name: str,
    ds_lookup: dict,
) -> tuple[dict | None, str | None]:
    """Fetches full details for a single agent and falls back to list payload on error."""
    raw_agt_name = agt.get("name", "")
    if not raw_agt_name:
        return None, None

    agt_details_url = f"{de_base_url}/v1alpha/{raw_agt_name}"
    err_msg = None
    agt_data = agt
    try:
        agt_det_res = session.get(agt_details_url, headers=headers, timeout=(10, 20))
        if agt_det_res.status_code == 200:
            agt_data = agt_det_res.json()
        else:
            err_msg = f"{raw_agt_name.split('/')[-1]}: HTTP {agt_det_res.status_code}"
    except Exception as e:
        err_msg = f"{raw_agt_name.split('/')[-1]}: {e}"

    return parse_agent_record(agt_data, engine_name, ds_lookup), err_msg


def main() -> None:
    load_dotenv()
    project_id = os.getenv("PROJECT_ID")
    location = os.getenv("GE_LOCATION", "global")
    dataset_id = os.getenv("DATASET_ID")
    raw_dataset_id = os.getenv("RAW_DATASET_ID") or (f"{dataset_id}_raw" if dataset_id else None)
    engine_input = os.getenv("ENGINE_ID", "").strip()
    bq_location = os.getenv("BQ_LOCATION")

    if not project_id or not raw_dataset_id:
        print("❌ Error: PROJECT_ID or DATASET_ID/RAW_DATASET_ID missing in .env.")
        sys.exit(1)

    de_base_url = get_de_base_url(location)
    print(f"🔑 Obtaining Google Cloud authorization token (endpoint: {de_base_url})...")
    token = get_auth_token()
    headers = {
        "Authorization": f"Bearer {token}",
        "x-goog-user-project": project_id,
    }

    session = create_http_session()

    print("📦 Pre-fetching collection data stores for display name resolution...")
    ds_lookup: dict[str, str] = {}
    ds_url = f"{de_base_url}/v1/projects/{project_id}/locations/{location}/collections/default_collection/dataStores"
    for ds in fetch_all_pages(session, ds_url, headers, "dataStores"):
        ds_id = ds.get("name", "").split("/")[-1]
        if ds_id:
            ds_lookup[ds_id] = ds.get("displayName", ds_id)
    print(f"  ✓ Cached {len(ds_lookup)} data stores.")

    print(f"🔍 Discovering engines in project '{project_id}' ({location})...")
    engines_url = f"{de_base_url}/v1/projects/{project_id}/locations/{location}/collections/default_collection/engines"
    engines = fetch_all_pages(session, engines_url, headers, "engines")

    # Respect ENGINE_ID filter if explicitly configured
    if engine_input and engine_input.upper() not in ("ALL", "AUTO", "*"):
        wanted = {e.strip() for e in engine_input.split(",") if e.strip()}
        engines = [e for e in engines if e.get("name", "").split("/")[-1] in wanted]
        found_ids = {e.get("name", "").split("/")[-1] for e in engines}
        missing = sorted(wanted - found_ids)
        for m_id in missing:
            engines.append(
                {
                    "name": f"projects/{project_id}/locations/{location}/collections/default_collection/engines/{m_id}"
                }
            )
        if missing:
            print(f"  ℹ️ Added configured engine(s) directly (not in list response): {', '.join(missing)}")

    if not engines:
        print("ℹ️ No engines found in this project/location.")
        sys.exit(0)

    all_raw_agents: list[tuple[dict, str]] = []
    for engine in engines:
        engine_name = engine.get("name")
        if not engine_name:
            continue
        assistants_url = f"{de_base_url}/v1alpha/{engine_name}/assistants"
        assistants = fetch_all_pages(session, assistants_url, headers, "assistants")
        for ast in assistants:
            ast_name = ast.get("name")
            if not ast_name:
                continue
            agents_url = f"{de_base_url}/v1alpha/{ast_name}/agents"
            discovered = fetch_all_pages(
                session, agents_url, headers, "agents", extra_params={"pageSize": 1000}
            )
            for a in discovered:
                all_raw_agents.append((a, engine_name))

    total_agents = len(all_raw_agents)
    print(f"📊 Found {total_agents} total agents across {len(engines)} engine(s).")
    if total_agents == 0:
        print("ℹ️ No agents found to process.")
        sys.exit(0)

    workers = min(25, max(4, total_agents // 50))
    print(f"🚀 Fetching agent configurations concurrently using {workers} workers...")

    records = []
    detail_errors = []
    start_time = time.time()
    with ThreadPoolExecutor(max_workers=workers) as executor:
        futures = [
            executor.submit(
                process_single_agent, session, headers, de_base_url, agt, engine_name, ds_lookup
            )
            for agt, engine_name in all_raw_agents
        ]
        completed = 0
        for future in as_completed(futures):
            rec, err = future.result()
            if rec:
                records.append(rec)
            if err:
                detail_errors.append(err)
            completed += 1
            if completed % 100 == 0 or completed == total_agents:
                elapsed = time.time() - start_time
                rate = completed / max(elapsed, 0.1)
                print(f"  ⚡ [{completed}/{total_agents}] agents processed ({rate:.1f} agents/sec)...")

    if detail_errors:
        print(
            f"⚠️ {len(detail_errors)} agent detail GET(s) fell back to list payload "
            f"(first 3: {', '.join(detail_errors[:3])})."
        )

    # Deduplicate by agent_id before MERGE (consistent with Cloud Function & vw_agent_creators)
    deduped = {rec["agent_id"]: rec for rec in records}
    records = list(deduped.values())

    duration = time.time() - start_time
    print(f"✅ Prepared {len(records)} unique agent records in {duration:.1f}s.")
    if not records:
        return

    bq_loc_args = [f"--location={bq_location}"] if bq_location else []
    target_table = f"{project_id}.{raw_dataset_id}.agent_names"
    staging_table_id = f"_staging_agent_names_{os.getpid()}_{int(time.time())}"
    staging_table = f"{project_id}.{raw_dataset_id}.{staging_table_id}"

    # Ensure destination table exists and includes latest columns
    schema_sql = f"""
    CREATE TABLE IF NOT EXISTS `{target_table}` (
      agent_id STRING,
      display_name STRING,
      engine_id STRING,
      description STRING,
      system_instructions STRING,
      datastore_ids STRING,
      datastore_names STRING,
      connector_ids STRING,
      connector_types STRING,
      agent_type STRING,
      state STRING,
      create_time TIMESTAMP,
      update_time TIMESTAMP,
      sub_agents STRING
    );
    ALTER TABLE `{target_table}`
      ADD COLUMN IF NOT EXISTS engine_id STRING,
      ADD COLUMN IF NOT EXISTS system_instructions STRING,
      ADD COLUMN IF NOT EXISTS datastore_ids STRING,
      ADD COLUMN IF NOT EXISTS datastore_names STRING,
      ADD COLUMN IF NOT EXISTS sub_agents STRING,
      ADD COLUMN IF NOT EXISTS connector_ids STRING,
      ADD COLUMN IF NOT EXISTS connector_types STRING,
      ADD COLUMN IF NOT EXISTS state STRING,
      ADD COLUMN IF NOT EXISTS create_time TIMESTAMP,
      ADD COLUMN IF NOT EXISTS update_time TIMESTAMP;
    """
    subprocess.run(
        ["bq", "query", f"--project_id={project_id}", *bq_loc_args, "--use_legacy_sql=false", schema_sql],
        check=True,
        capture_output=True,
        text=True,
    )

    temp_jsonl = f"/tmp/agent_names_{os.getpid()}.jsonl"
    with open(temp_jsonl, "w", encoding="utf-8") as f:
        for rec in records:
            f.write(json.dumps(rec) + "\n")

    print(f"🚀 Staging & MERGEing {len(records)} records into {target_table}...")
    try:
        bq_load_cmd = [
            "bq",
            "load",
            f"--project_id={project_id}",
            *bq_loc_args,
            "--source_format=NEWLINE_DELIMITED_JSON",
            f"--schema={AGENT_NAMES_SCHEMA}",
            "--replace",
            f"{project_id}:{raw_dataset_id}.{staging_table_id}",
            temp_jsonl,
        ]
        res = subprocess.run(bq_load_cmd, capture_output=True, text=True)
        if res.returncode != 0:
            print(f"❌ BigQuery staging load failed ({res.returncode}):")
            print((res.stderr or res.stdout).strip())
            sys.exit(res.returncode)

        merge_sql = f"""
        MERGE INTO `{target_table}` T
        USING `{staging_table}` S
        ON T.agent_id = S.agent_id
        WHEN MATCHED THEN
          UPDATE SET
            display_name = S.display_name,
            engine_id = S.engine_id,
            description = S.description,
            system_instructions = S.system_instructions,
            datastore_ids = S.datastore_ids,
            datastore_names = S.datastore_names,
            connector_ids = S.connector_ids,
            connector_types = S.connector_types,
            agent_type = S.agent_type,
            state = S.state,
            create_time = S.create_time,
            update_time = S.update_time,
            sub_agents = S.sub_agents
        WHEN NOT MATCHED THEN
          INSERT (
            agent_id, display_name, engine_id, description, system_instructions,
            datastore_ids, datastore_names, connector_ids, connector_types,
            agent_type, state, create_time, update_time, sub_agents
          )
          VALUES (
            S.agent_id, S.display_name, S.engine_id, S.description, S.system_instructions,
            S.datastore_ids, S.datastore_names, S.connector_ids, S.connector_types,
            S.agent_type, S.state, S.create_time, S.update_time, S.sub_agents
          );
        """
        m_res = subprocess.run(
            ["bq", "query", f"--project_id={project_id}", *bq_loc_args, "--use_legacy_sql=false", merge_sql],
            capture_output=True,
            text=True,
        )
        if m_res.returncode != 0:
            print(f"❌ BigQuery MERGE failed ({m_res.returncode}):")
            print((m_res.stderr or m_res.stdout).strip())
            sys.exit(m_res.returncode)

        print(f"✅ Successfully merged {len(records)} records into {target_table} (deleted agents preserved).")
    finally:
        if os.path.exists(temp_jsonl):
            os.remove(temp_jsonl)
        subprocess.run(
            ["bq", "rm", "-f", "-t", f"{project_id}:{raw_dataset_id}.{staging_table_id}"],
            capture_output=True,
            text=True,
        )


if __name__ == "__main__":
    main()
