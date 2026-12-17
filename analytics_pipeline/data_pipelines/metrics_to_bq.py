"""
Script Name: metrics_to_bq.py
Description:
  Triggers the Discovery Engine `analytics:exportMetrics` API across configured
  Gemini Enterprise engines (`ENGINE_ID` or `ALL`). Each engine exports into its
  own fresh empty staging table (avoiding cross-engine overwrites and schema
  conflicts), polls ALL operations to completion, MERGEs rows into
  `<PROJECT_ID>.<RAW_DATASET_ID>.agent_session_metrics` keyed on (date, agent_name),
  and cleans up staging tables.

  Note on API quota: `analytics:exportMetrics` is limited to 5 calls/day per
  Google Cloud project and 25 calls/day per organization. Optional `startDate`
  supports up to 180 days back (UTC); defaults to 30 days when unset.
"""

from __future__ import annotations

import argparse
import datetime as dt
import os
import re
import subprocess
import sys
import time

import google.auth
import google.auth.transport.requests
import requests
from dotenv import load_dotenv

MAX_RETENTION_DAYS = 180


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
        credentials, _ = google.auth.default(
            scopes=["https://www.googleapis.com/auth/cloud-platform"]
        )
        credentials.refresh(google.auth.transport.requests.Request())
        return credentials.token
    except Exception as e:
        print(f"❌ Auth failed. Run 'gcloud auth application-default login' first.\nError: {e}")
        sys.exit(1)


def resolve_start_date(start_date_str: str | None, days_str: str | None) -> dict | None:
    """Returns a Discovery Engine Date object or None (API defaults to 30 days)."""
    today_utc = dt.datetime.now(dt.timezone.utc).date()
    earliest_allowed = today_utc - dt.timedelta(days=MAX_RETENTION_DAYS)

    target: dt.date | None = None
    if start_date_str and start_date_str.strip():
        try:
            target = dt.date.fromisoformat(start_date_str.strip())
        except ValueError:
            print(f"❌ Invalid METRICS_START_DATE '{start_date_str}' (expected YYYY-MM-DD).")
            sys.exit(1)
    elif days_str and days_str.strip():
        m = re.match(r"^(\d+)d?$", days_str.strip(), re.IGNORECASE)
        if m:
            days = int(m.group(1))
            if days > MAX_RETENTION_DAYS:
                print(f"ℹ️ Clamping exportMetrics window from {days}d to {MAX_RETENTION_DAYS}d (API retention max).")
                days = MAX_RETENTION_DAYS
            target = today_utc - dt.timedelta(days=max(1, days))

    if target is None:
        return None
    if target > today_utc:
        print(f"⚠️ Start date {target} is in the future; clamping to {today_utc}.")
        target = today_utc
    if target < earliest_allowed:
        print(f"⚠️ Start date {target} exceeds {MAX_RETENTION_DAYS}-day retention; clamping to {earliest_allowed}.")
        target = earliest_allowed

    return {"year": target.year, "month": target.month, "day": target.day}


def sanitize_table_suffix(engine_id: str) -> str:
    return re.sub(r"[^a-zA-Z0-9_]", "_", engine_id)[:40]


def run_bq(args: list[str], check: bool = True) -> subprocess.CompletedProcess:
    res = subprocess.run(["bq", *args], capture_output=True, text=True)
    if check and res.returncode != 0:
        raise RuntimeError((res.stderr or res.stdout or f"bq exited {res.returncode}").strip())
    return res


def export_metrics() -> None:
    load_dotenv()

    parser = argparse.ArgumentParser(description="Export Gemini Enterprise metrics to BigQuery.")
    parser.add_argument("--start-date", default=os.getenv("METRICS_START_DATE", ""))
    parser.add_argument("--days", default=os.getenv("METRICS_BACKFILL_DAYS", ""))
    args = parser.parse_args()

    project_id = os.getenv("PROJECT_ID")
    location = os.getenv("GE_LOCATION") or os.getenv("LOCATION", "global")
    dataset_id = os.getenv("DATASET_ID")
    raw_dataset_id = os.getenv("RAW_DATASET_ID") or (f"{dataset_id}_raw" if dataset_id else None)
    bq_location = os.getenv("BQ_LOCATION")
    table_id = "agent_session_metrics"

    if not project_id or not raw_dataset_id:
        print("❌ Error: PROJECT_ID or DATASET_ID/RAW_DATASET_ID is not set in .env.")
        sys.exit(1)

    de_base_url = get_de_base_url(location)
    token = get_auth_token()
    headers = {
        "Authorization": f"Bearer {token}",
        "Content-Type": "application/json",
        "x-goog-user-project": project_id,
    }

    # Parse target engines (comma-separated list or paginated auto-discovery)
    engine_input = os.getenv("ENGINE_ID", "").strip()
    target_engines: list[str] = []
    if engine_input and engine_input.upper() not in ("ALL", "AUTO", "*"):
        target_engines = [e.strip() for e in engine_input.split(",") if e.strip()]
    else:
        print(f"🔍 Auto-discovering all engines in project '{project_id}' ({location})...")
        list_url = f"{de_base_url}/v1/projects/{project_id}/locations/{location}/collections/default_collection/engines"
        params: dict[str, str] = {}
        while True:
            try:
                l_res = requests.get(list_url, headers=headers, params=params, timeout=(10, 20))
                if l_res.status_code != 200:
                    print(f"⚠️ Auto-discovery failed: HTTP {l_res.status_code} - {l_res.text[:300]}")
                    break
                data = l_res.json()
                for e in data.get("engines", []):
                    if e.get("name"):
                        target_engines.append(e["name"].split("/")[-1])
                page_token = data.get("nextPageToken")
                if not page_token:
                    break
                params["pageToken"] = page_token
            except Exception as e:
                print(f"⚠️ Auto-discovery error: {e}")
                break

    if not target_engines:
        print("❌ Error: No engines found to export. Set ENGINE_ID in .env (e.g. ENGINE_ID=engine-1,engine-2).")
        sys.exit(1)

    if len(target_engines) > 5:
        print(
            f"⚠️ Warning: {len(target_engines)} engines queued. "
            "analytics:exportMetrics has a quota of 5 calls/day per project and 25/day per organization."
        )

    start_date_obj = resolve_start_date(args.start_date, args.days)
    start_label = (
        f"{start_date_obj['year']:04d}-{start_date_obj['month']:02d}-{start_date_obj['day']:02d} (UTC)"
        if start_date_obj
        else "default (past 30 days)"
    )

    bq_loc_args = [f"--location={bq_location}"] if bq_location else []
    target_table = f"{project_id}.{raw_dataset_id}.{table_id}"
    print(f"🚀 Triggering metrics export across {len(target_engines)} engine(s): {', '.join(target_engines)}")
    print(f"📁 Destination: {target_table} | Start date: {start_label}")

    # Ensure destination table exists
    run_bq(
        [
            "query",
            f"--project_id={project_id}",
            *bq_loc_args,
            "--use_legacy_sql=false",
            f"""
            CREATE TABLE IF NOT EXISTS `{target_table}` (
              date DATE,
              agent_name STRING,
              agent_session_count INT64,
              monthly_agent_active_user_count INT64
            );
            """,
        ]
    )

    run_ts = f"{os.getpid()}_{int(time.time())}"
    pending_ops: list[dict] = []
    failed_engines: list[str] = []

    for idx, engine_id in enumerate(target_engines, 1):
        staging_id = f"_staging_metrics_{sanitize_table_suffix(engine_id)}_{run_ts}"
        print(f"\n📦 [{idx}/{len(target_engines)}] Engine '{engine_id}' -> staging table '{staging_id}'...")
        try:
            # Create a fresh EMPTY table (no schema) as required by exportMetrics docs
            run_bq(["mk", "--table", f"--project_id={project_id}", *bq_loc_args, f"{project_id}:{raw_dataset_id}.{staging_id}"])
        except Exception as e:
            print(f"  ❌ Failed to create staging table for '{engine_id}': {e}")
            failed_engines.append(f"{engine_id} (staging create)")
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
            response = requests.post(url, headers=headers, json=payload, timeout=(10, 30))
            if response.status_code == 200:
                op_name = response.json().get("name")
                pending_ops.append({"engine_id": engine_id, "staging_id": staging_id, "op_name": op_name})
                print(f"  ✅ Triggered! Operation: {op_name}")
            else:
                print(f"  ❌ Export failed for '{engine_id}': HTTP {response.status_code} - {response.text[:300]}")
                failed_engines.append(f"{engine_id} (HTTP {response.status_code})")
                run_bq(["rm", "-f", "-t", f"{project_id}:{raw_dataset_id}.{staging_id}"], check=False)
        except Exception as e:
            print(f"  ❌ Exception exporting for '{engine_id}': {e}")
            failed_engines.append(f"{engine_id} (exception)")
            run_bq(["rm", "-f", "-t", f"{project_id}:{raw_dataset_id}.{staging_id}"], check=False)

    if not pending_ops:
        print("❌ Error: No export operations were triggered successfully.")
        sys.exit(1)

    # Poll ALL pending operations (up to ~5 minutes)
    print(f"\n⏳ Waiting for {len(pending_ops)} export operation(s) to complete...")
    completed_ops: list[dict] = []
    remaining = list(pending_ops)
    for _ in range(60):
        still_running = []
        for item in remaining:
            poll_url = f"{de_base_url}/v1alpha/{item['op_name']}"
            try:
                poll_resp = requests.get(poll_url, headers=headers, timeout=(10, 20))
                if poll_resp.status_code == 200:
                    poll_data = poll_resp.json()
                    if poll_data.get("done"):
                        if "error" in poll_data:
                            print(f"\n  ❌ Export failed for '{item['engine_id']}': {poll_data['error']}")
                            failed_engines.append(f"{item['engine_id']} (op error)")
                            run_bq(
                                ["rm", "-f", "-t", f"{project_id}:{raw_dataset_id}.{item['staging_id']}"],
                                check=False,
                            )
                        else:
                            print(f"\n  ✅ Export completed for '{item['engine_id']}'.")
                            completed_ops.append(item)
                        continue
            except Exception as e:
                print(f"\n  ⚠️ Poll error for '{item['engine_id']}': {e}")
            still_running.append(item)
        remaining = still_running
        if not remaining:
            break
        print(".", end="", flush=True)
        time.sleep(5)
    print("")

    for item in remaining:
        print(f"  ❌ Export timed out for '{item['engine_id']}' ({item['op_name']}).")
        failed_engines.append(f"{item['engine_id']} (timeout)")
        run_bq(["rm", "-f", "-t", f"{project_id}:{raw_dataset_id}.{item['staging_id']}"], check=False)

    # MERGE each completed staging table into agent_session_metrics keyed on (date, agent_name)
    for item in completed_ops:
        staging_id = item["staging_id"]
        staging_fqn = f"{project_id}.{raw_dataset_id}.{staging_id}"
        try:
            schema_res = run_bq(
                ["show", "--schema", "--format=json", f"{project_id}:{raw_dataset_id}.{staging_id}"],
                check=False,
            )
            if schema_res.returncode != 0 or schema_res.stdout.strip() in ("", "[]", "null"):
                print(f"  ℹ️ Export for '{item['engine_id']}' returned no rows/schema; skipping MERGE.")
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
            run_bq(["query", f"--project_id={project_id}", *bq_loc_args, "--use_legacy_sql=false", merge_sql])
            print(f"  ✅ Merged staging data for '{item['engine_id']}' into {target_table}.")
        except Exception as e:
            print(
                f"  ❌ MERGE failed for '{item['engine_id']}' (check staging table schema if exportMetrics returned empty/changed columns): {e}"
            )
            failed_engines.append(f"{item['engine_id']} (merge)")
        finally:
            run_bq(["rm", "-f", "-t", f"{project_id}:{raw_dataset_id}.{staging_id}"], check=False)

    if failed_engines:
        print(f"\n❌ Metrics export completed with failures: {', '.join(failed_engines)}")
        sys.exit(1)

    print(f"\n🎉 Metrics export & MERGE completed successfully for all {len(completed_ops)} engine(s)!")


if __name__ == "__main__":
    export_metrics()
