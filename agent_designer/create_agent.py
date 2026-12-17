"""
Optional programmatic agent creation via Discovery Engine v1alpha REST API.

IMPORTANT: `lowCodeAgentDefinition` is NOT part of the publicly documented
v1alpha Agent REST schema and may change without notice. For production use,
Google recommends creating the chat agent in the Workflow Builder UI (designer
mode, required for Cloud sources like BigQuery) or uploading agent_designer/SKILL.md
as an organization-wide custom skill.
"""

from __future__ import annotations

import os
import subprocess
import sys

import requests
from dotenv import load_dotenv


def get_de_base_url(location: str) -> str:
    loc = (location or "global").strip().lower()
    if loc == "global":
        return "https://discoveryengine.googleapis.com"
    return f"https://{loc}-discoveryengine.googleapis.com"


def create_ge_agent() -> None:
    env_path = os.path.join(os.path.dirname(__file__), "..", "analytics_pipeline", ".env")
    load_dotenv(env_path)

    project_id = os.getenv("PROJECT_ID", "").strip()
    engine_id = (os.getenv("TARGET_ENGINE_ID") or os.getenv("ENGINE_ID") or "").strip()
    location = os.getenv("GE_LOCATION", "global").strip()
    dataset_id = os.getenv("DATASET_ID", "ge_metrics").strip()
    model_name = os.getenv("AGENT_MODEL", "gemini-3.8-flash").strip()

    if not project_id or not engine_id:
        print("❌ Error: PROJECT_ID or ENGINE_ID not set in analytics_pipeline/.env.")
        sys.exit(1)

    if engine_id.upper() in ("ALL", "AUTO", "*") or "," in engine_id:
        print(
            f"❌ Error: ENGINE_ID is '{engine_id}', which is not a single engine ID. "
            "Pass a single target via TARGET_ENGINE_ID=<engine-id>."
        )
        sys.exit(1)

    de_base_url = get_de_base_url(location)
    print(f"🚀 Preparing to create Agent in project='{project_id}', engine='{engine_id}', model='{model_name}'")
    print("⚠️ Note: lowCodeAgentDefinition is an undocumented v1alpha field. Prefer the Workflow Builder UI (designer mode) or SKILL.md if this call is rejected.")

    instructions_path = os.path.join(os.path.dirname(__file__), "instructions_template.md")
    if not os.path.exists(instructions_path):
        print("❌ Error: instructions_template.md not found.")
        sys.exit(1)

    with open(instructions_path, "r", encoding="utf-8") as f:
        instructions_content = f.read()

    knowledge_path = os.path.join(os.path.dirname(__file__), "knowledge.md")
    if os.path.exists(knowledge_path):
        with open(knowledge_path, "r", encoding="utf-8") as f:
            instructions_content += "\n\n---\n\n### KNOWLEDGE BASE (Reference Material):\n\n" + f.read()

    instructions_content = instructions_content.replace("<your_project_id>", project_id)
    instructions_content = instructions_content.replace("<your_dataset_id>", dataset_id)

    try:
        token = subprocess.check_output(
            ["gcloud", "auth", "print-access-token"], stderr=subprocess.DEVNULL
        ).decode().strip()
    except Exception:
        print("❌ Failed to obtain Google Cloud token. Run 'gcloud auth login' first.")
        sys.exit(1)

    # Note: `state` is Output only in the v1alpha Agent resource and intentionally omitted.
    description = (
        "Provides executive reporting, adoption trends, feature overlap analysis "
        "(Chat vs. Gemini Notebook for business vs. Agents), model usage, and creator governance."
    )
    node = {
        "id": "root_agent",
        "displayName": "Business Value Agent",
        "llmAgentNode": {
            "model": model_name,
            "instruction": instructions_content,
            "dataStoreSpecs": {"specs": []},
        },
    }
    payload = {
        "displayName": "Business Value Agent",
        "description": description,
        "sharingConfig": {"scope": "ALL_USERS"},
        "lowCodeAgentDefinition": {
            "draftDisplayName": "Business Value Agent",
            "draftDescription": description,
            "draftStarterPrompts": [
                {"text": "What can you help me with?"},
                {"text": "Show me our top agent creators."},
                {"text": "What is our daily active user trend for the last 30 days?"},
                {"text": "Show me feature adoption percentages for this week."},
            ],
            "rootAgentId": "root_agent",
            "nodes": [node],
            "deployedNodes": [node],
            "deployedRootAgentId": "root_agent",
        },
    }

    url = (
        f"{de_base_url}/v1alpha/projects/{project_id}/locations/{location}"
        f"/collections/default_collection/engines/{engine_id}/assistants/default_assistant/agents"
    )
    headers = {
        "Authorization": f"Bearer {token}",
        "Content-Type": "application/json",
        "x-goog-user-project": project_id,
    }

    print(f"📡 Sending CreateAgent request to {url}...")
    res = requests.post(url, headers=headers, json=payload, timeout=(10, 30))

    if res.status_code == 200:
        data = res.json()
        print("✅ Successfully created Agent!")
        print(f"🔍 Agent Resource Name: {data.get('name')}")
        print("💡 Next: Open the agent in Workflow Builder (designer mode) to attach your BigQuery federated data store and publish/deploy it.")
    else:
        print(f"❌ Error creating agent: HTTP {res.status_code}")
        print(res.text)
        sys.exit(1)


if __name__ == "__main__":
    create_ge_agent()
