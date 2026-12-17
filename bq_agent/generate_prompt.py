#!/usr/bin/env python3
"""
Generates bq_agent/prompt.md from bq_agent/instructions.md and agent_designer/knowledge.md
using PROJECT_ID and DATASET_ID from analytics_pipeline/.env.
"""

from __future__ import annotations

import os
import re
import sys
from pathlib import Path


def parse_env_value(raw: str) -> str:
    """Parses a .env value, stripping quotes and trailing inline comments safely."""
    val = raw.strip()
    if not val:
        return ""
    if val[0] in ('"', "'"):
        quote = val[0]
        m = re.match(rf"^{quote}((?:\\.|[^{quote}\\])*){quote}(?:\s*#.*)?$", val)
        if m:
            return m.group(1)
        return val.strip(quote)
    return val.split("#", 1)[0].strip()


def load_env(env_path: Path) -> dict[str, str]:
    env_vars: dict[str, str] = {}
    if env_path.exists():
        with open(env_path, "r", encoding="utf-8") as f:
            for line in f:
                stripped = line.strip()
                if stripped and not stripped.startswith("#") and "=" in stripped:
                    k, v = stripped.split("=", 1)
                    env_vars[k.strip()] = parse_env_value(v)
    return env_vars


def main() -> None:
    script_dir = Path(__file__).parent.resolve()
    repo_root = script_dir.parent.resolve()

    env_candidates = [
        repo_root / "analytics_pipeline" / ".env",
        repo_root / ".env",
        script_dir / ".env",
    ]
    env_file = next((p for p in env_candidates if p.exists()), None)
    env_vars = load_env(env_file) if env_file else {}

    project_id = env_vars.get("PROJECT_ID") or os.getenv("PROJECT_ID", "")
    dataset_id = env_vars.get("DATASET_ID") or os.getenv("DATASET_ID", "ge_metrics")

    if not project_id or project_id == "your-project-id":
        print("❌ Error: PROJECT_ID is not configured. Set PROJECT_ID in analytics_pipeline/.env first.")
        sys.exit(1)

    print(f"🔧 Generating BigQuery Data Agent prompt | Project: '{project_id}' | Dataset: '{dataset_id}'")

    instructions_file = script_dir / "instructions.md"
    knowledge_file = repo_root / "agent_designer" / "knowledge.md"

    if not instructions_file.exists():
        print(f"❌ Error: {instructions_file} not found.")
        sys.exit(1)

    instructions_content = instructions_file.read_text(encoding="utf-8")
    knowledge_content = knowledge_file.read_text(encoding="utf-8") if knowledge_file.exists() else ""

    instructions_resolved = (
        instructions_content
        .replace("{{PROJECT_ID}}", project_id)
        .replace("{{DATASET_ID}}", dataset_id)
    )

    full_prompt = f"""{instructions_resolved}

---

## Reference Knowledge Base & Capabilities

{knowledge_content}
"""

    output_file = script_dir / "prompt.md"
    output_file.write_text(full_prompt, encoding="utf-8")
    print(f"✅ Generated: {output_file}")


if __name__ == "__main__":
    main()
