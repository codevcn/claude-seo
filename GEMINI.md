# Claude SEO — Antigravity Workspace Rule (Windows 11)

This repository is operated inside **Google Antigravity** on native **Windows 11 (PowerShell)** without WSL, Docker, or Claude Code. Apply these rules immediately in every new session without re-running initialization checks.

## 1. Python Runtime & Windows Execution

- Always run bundled scripts from the repository root (`D:\Programs-ver-Later\AgriciDaniel-claude-seo\claude-seo`) using the managed runtime:
  - `python .\scripts\runtime.py run <script.py> <arguments>`
  - For extension scripts (`banana`, `profound`, `seranking`): `python .\scripts\runtime.py run --extension <ext> <script.py> <arguments>`
- Replace all `"${CLAUDE_PLUGIN_ROOT}/scripts/claude-seo" run ...` and `./scripts/claude-seo run ...` references in skills/agents with the `python .\scripts\runtime.py run ...` form above.
- Never call `.venv\Scripts\python.exe` directly for SEO workflows, and never run `runtime.py setup` or `pip install` unless the user explicitly asks to repair the environment.
- Screenshot outputs from `capture_screenshot.py` must stay inside the repo (`screenshots\`) or `$env:USERPROFILE`; never pass `/tmp/`.
- Profile/credential config directory on Windows is `$env:USERPROFILE\.config\claude-seo\` (overridable via `CLAUDE_SEO_PROFILE_DIR`).

## 2. Claude Code → Antigravity Tool & Orchestration Mapping

- `Read` → `read_file` | `Write` → `write_file` | `Edit` → `edit_file`
- `Bash` → `run_command` (PowerShell) | `Glob` / `Grep` → `run_command` (`Get-ChildItem`, `Select-String`, `rg`)
- `WebFetch` → `python .\scripts\runtime.py run fetch_page.py ...` or `render_page.py ...` (SSRF-safe). Use `firecrawl_scrape` MCP only when needed/approved.
- `WebSearch` → `search_web` (or `firecrawl_search` MCP when requested).
- `Agent` tool → `invoke_subagent` (or `swarm` for parallel `/seo audit` subagents) using the instructions in `agents/<agent-name>.md`. Ignore Claude-only `maxTurns`; use Antigravity's default/inherited model.
- Hooks (`hooks/hooks.json` is not auto-triggered in Antigravity):
  - After editing `.html`, `.htm`, `.jsx`, `.tsx`, `.vue`, `.svelte`, `.php`, or `.ejs` files containing JSON-LD, manually run `python .\hooks\validate-schema.py <file_path>`.
  - Enforce `hooks/pretool-guard.py` rules manually: never read/edit secrets inside `$env:USERPROFILE\.config\claude-seo\` (`CLAUDE_SEO_PROFILE_DIR` / `CLAUDE_SEO_CONFIG_DIR`) or `.shopify-env`; run `dataforseo_costs.py check` before (and `log` after) DataForSEO MCP calls; and restrict PostHog MCP `exec` calls to read-only `SELECT` / `WITH` HogQL queries.

## 3. Natural-Language Skill Routing & Progressive Disclosure

- Antigravity auto-discovers all 29 skills from `.agents/skills/*/SKILL.md`. Map natural-language requests (Vietnamese or English) directly to the matching skill without requiring `/seo ...` slash-command syntax:
  - Full-site audit / unclear scope → `.agents/skills/seo/SKILL.md` & `.agents/skills/seo-audit/SKILL.md`
  - Single page → `seo-page` | Technical / CWV / TLS / redirects → `seo-technical` | Content / E-E-A-T → `seo-content`
  - Briefs → `seo-content-brief` | Schema / JSON-LD → `seo-schema` | XML sitemap → `seo-sitemap` | Images → `seo-images`
  - AI search / GEO → `seo-geo` | Agent readiness / llms.txt / WebMCP → `seo-agentic` | Strategy → `seo-plan`
  - Topic clusters → `seo-cluster` | Search Experience → `seo-sxo` | Change tracking → `seo-drift` | E-commerce → `seo-ecommerce`
  - Local / GBP → `seo-local` | Maps / geo-grid → `seo-maps` | Backlinks → `seo-backlinks` | Hreflang / i18n → `seo-hreflang`
  - Programmatic → `seo-programmatic` | Comparison pages → `seo-competitor-pages` | FLOW prompts → `seo-flow` | Google APIs → `seo-google`
- **Progressive Disclosure**: Only read the specific `SKILL.md`, `references/*.md`, `agents/*.md`, or `scripts/*.py` directly required for the current task. Never bulk-load unrelated skills or reference files.

## 4. Logic Preservation, Optional Extensions & Known Limits

- **Preserve original source & logic**: Do not modify or delete original repo files (`AGENTS.md`, `CLAUDE.md`, `skills/`, `agents/`, `scripts/`, `hooks/`, `schema/`). Keep all original SEO Health Score weights, quality gates, deprecation rules (no `HowTo`; May 2026 `FAQPage` policy; `INP` instead of `FID`), synthesis methodology, and report templates intact.
- **No unsolicited paid extensions or credentials**: Optional extensions/integrations lacking credentials or MCP servers (`dataforseo`, `ahrefs`, `posthog`, `banana`/`image-gen`, `bing-webmaster`, `matomo`, `profound`, `seranking`, `shopify`) are optional. Do not install extensions, register services, request unnecessary API keys, or incur costs. Fall back cleanly to free/offline tiers (`seo-backlinks` Tier 0 Common Crawl + verify, `seo-maps` Tier 0 free APIs, `seo-drift` with `--skip-cwv`, `lighthouse_agentic.py --from-json`).
- **Report format on Windows 11**: `google_report.py` works with `--format html` (Interactive HTML Workbench with matplotlib/SVG charts) and `--format xlsx` (both validated via `validate_audit_data.py`). PDF output (`--format pdf`) fails without Windows GTK3/Pango libraries (`libgobject-2.0-0`); default to HTML/XLSX unless PDF dependencies are installed.
- **v2.7.1 safety & honesty gates**: Do not pass `--autocomplete` to `keyword_discover.py` without explicit user consent, and do not pass `--api-key` on the CLI to `pagespeed_check.py` or `youtube_search.py` (use `GOOGLE_API_KEY` or `--api-key-stdin`).
