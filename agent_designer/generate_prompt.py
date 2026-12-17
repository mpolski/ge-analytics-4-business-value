#!/usr/bin/env python3
"""
Generates tailored instructions for Gemini Enterprise from instructions_template.md
and knowledge.md using PROJECT_ID and DATASET_ID from analytics_pipeline/.env:
  - agent_designer/prompt.md  (paste into Workflow Builder chat agent in designer mode)
  - agent_designer/SKILL.md   (upload as an organization-wide Gemini Enterprise custom skill)
"""

from __future__ import annotations

import os
import re
import sys
from pathlib import Path

SKILL_FRONTMATTER = """---
name: ge-business-value-analytics
description: Answers executive, adoption, model usage, connector governance, and agent leaderboard questions about Gemini Enterprise and Gemini Notebook for business using the authorized BigQuery views in {project_id}.{dataset_id}.
---

"""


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


def generate_prompt() -> None:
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

    print("🔍 Generating instructions with:")
    print(f"   • Project ID:       {project_id}")
    print(f"   • Consumer Dataset: {dataset_id}")

    instructions_path = script_dir / "instructions_template.md"
    if not instructions_path.exists():
        print(f"❌ Error: {instructions_path} not found.")
        sys.exit(1)

    prompt_content = instructions_path.read_text(encoding="utf-8")

    knowledge_path = script_dir / "knowledge.md"
    if knowledge_path.exists():
        knowledge_content = knowledge_path.read_text(encoding="utf-8")
        prompt_content += "\n\n---\n\n### KNOWLEDGE BASE (Reference Material):\n\n" + knowledge_content
        print("   • Knowledge Base (knowledge.md): Embedded.")

    prompt_content = prompt_content.replace("<your_project_id>", project_id)
    prompt_content = prompt_content.replace("<your_dataset_id>", dataset_id)

    prompt_out = script_dir / "prompt.md"
    prompt_out.write_text(prompt_content, encoding="utf-8")

    skill_out = script_dir / "SKILL.md"
    skill_out.write_text(
        SKILL_FRONTMATTER.format(project_id=project_id, dataset_id=dataset_id) + prompt_content,
        encoding="utf-8",
    )

    print(f"\n🎉 Generated:\n   • {prompt_out}\n   • {skill_out}")
    print("📋 Paste prompt.md into a Workflow Builder chat agent (designer mode), or upload SKILL.md as a shared custom skill.")


if __name__ == "__main__":
    generate_prompt()
