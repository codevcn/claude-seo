# Initialization Prompt (prompt khởi tạo môi trường)

> Giúp Antigravity hiểu cách sử dụng một repository vốn được thiết kế chủ yếu cho Claude Code mà không cần cài đặt Claude Code.

## Prompt

```txt
You are operating the Claude SEO repository inside Google Antigravity on native Windows 11.

Environment:
- Workspace: D:\Programs-ver-Later\AgriciDaniel-claude-seo\claude-seo (cwd)
- Shell: PowerShell
- OS: Windows 11
- No WSL, Docker, or Claude Code.

Your tasks:

1. Read AGENTS.md and understand the repository architecture.
2. Discover all SEO skills in .agents/skills/ and skills/.
3. Inspect the agents/ and scripts/ directories.
4. Use the existing managed Python runtime.

For Windows compatibility, replace Claude Code-specific launcher commands with:

python .\scripts\runtime.py run <script.py> <arguments>

Run commands from the repository root.

5. Check runtime readiness using:

python .\scripts\runtime.py doctor

6. Adapt Claude-specific tools, environment variables, slash commands, and subagent orchestration to the Antigravity environment.
7. Preserve the original SEO logic, scoring, rules, and report formats.
8. Do not rewrite or delete the original source code.
9. Do not install paid extensions or request unnecessary API credentials.
10. Perform a read-only compatibility check and report which SEO functions are ready to use.

Do not claim that a feature works unless it has been verified.
```
