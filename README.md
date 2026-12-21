<div align="center">

# ⚡ Wattmeter

**Your Claude Code usage. In the menubar. Effortlessly.**

*A tiny native macOS app that turns `~/.claude/` into a real dashboard.*

[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-000?logo=apple&logoColor=white)](#install)
[![Swift 5.10](https://img.shields.io/badge/Swift-5.10-F05138?logo=swift&logoColor=white)](#build-from-source)
[![Notarized](https://img.shields.io/badge/Apple-Notarized-2ea44f?logo=apple&logoColor=white)](#install)
[![License: MIT](https://img.shields.io/badge/License-MIT-C15F3C.svg)](LICENSE)
[![Local only](https://img.shields.io/badge/Telemetry-zero-444)](#privacy)

[**Download**](../../releases/latest) · [What's new](#whats-new-in-v030) · [Screenshots](#screenshots) · [How it works](#how-it-works) · [Build](#build-from-source)

</div>

---

## What's new in v0.3.0

Open **Budgets** with ⌘8 to track spending and spot unusual days. Set optional macOS alerts and send webhooks to Slack, Discord or another HTTPS endpoint. The Claude limits integration now runs silently by default. [Read the release notes](docs/releases/0.3.0.md).

## Screenshots

| Overview | Models | Limits |
| :---: | :---: | :---: |
| ![Overview](docs/screenshots/overview.png) | ![Models](docs/screenshots/models.png) | ![Limits](docs/screenshots/limits.png) |

## Features

- Explore costs and tokens by model, project and session. Filter by provider, model, project or session ID.
- Inspect daily activity, the hourly heatmap and Claude session replay. Export CSV, HTML or PDF from the menu bar.
- Connect live 5-hour and weekly limits. The menu bar displays only available usage windows. Forecasts use approximate plan ceilings.
- Enable macOS alerts at 50%, 80% and 100% in **Settings → General**. The first reading is silent. Only the highest threshold crossed between readings triggers an alert.
- Use **Settings → Profiles** to switch Claude directories. The default directory also includes Codex sessions. Custom directories keep their own history and limits.
- Use **Tools → Manage tracking** to enable optional counts by tool and file. Claude tool events do not provide per-tool billing.
- Open the dashboard from the [Raycast extension](raycast/wattmeter) or with `wattmeter://open`. Other actions include `refresh`, `export-csv` and `check-updates`.

## Install

On an Apple Silicon Mac running macOS 14 or newer, download the [latest release](../../releases/latest), open the DMG and drag Wattmeter into Applications.

Usage history works without connecting Claude. To add live limits, choose **Connect to Claude limits** or **Settings → Claude → Install / Reinstall**, then send a prompt. The integration requires `jq` in Claude Code's PATH. For custom profiles, launch Claude Code with `CLAUDE_CONFIG_DIR` set to the same directory.

The limits integration adds no text to the terminal. If a previous release installed Wattmeter's default percentage display, reinstall the integration to switch to silent capture. A custom status line retains its own output. **Uninstall** removes Wattmeter's part and leaves unrelated hooks in place.

## How it works

Wattmeter scans `~/.claude/projects` and `~/.codex/sessions` in the background. It reads transcripts in blocks and caches parsed usage by path, modification time and size. Each refresh rebuilds totals from the current file list. The first scan of a large history takes longer.

Dollar amounts are API-equivalent estimates using bundled model prices or the optional pricing feed. A model without pricing contributes tokens but no cost. Subscription limits come separately from Claude Code's status line.

The bundled table uses standard [Anthropic](https://platform.claude.com/docs/en/about-claude/pricing) and [OpenAI](https://developers.openai.com/api/docs/pricing) rates, including cached input and supported long-context tiers. Refreshing prices recalculates historical estimates. Subscription fees, volume discounts and special service tiers can differ.

## Budgets and unusual spending

- Create a budget for the active profile and optionally select a project, a model or both. Choose a local calendar day, a week beginning Monday or the last five hours. Budgets use the full profile regardless of dashboard filters.
- New budgets start silently at the current spend. At each complete refresh the highest new threshold of 50%, 75%, 90% or 100% creates an event. A rolling budget can cross again after spending drops. Enable macOS alerts separately for budgets and anomalies.
- **Budgets** and **Insights** compare today with up to 30 prior days, including quiet days since first recorded spend. After at least three historical days averaging $0.01 or more, spending above both twice the mean and the mean plus three standard deviations triggers one event per day per profile.
- **Send test** sends a test message to the entered or saved endpoint. Save to enable delivery at 100% or for anomalies. **Recent activity** shows delivery status and offers manual retry. An unconfirmed attempt may already have reached its destination.
- The optional profile-wide cap installs a Claude Code `UserPromptSubmit` hook. Restart Claude after changing it and keep `jq` on its PATH. After the next refresh showing the cap reached, Wattmeter blocks new Claude prompts while the profile is active. The decision expires if refreshes stop. Existing work and Codex requests continue. Usage may exceed the estimate between scans.

## Privacy

History and usage processing are local. The per-file usage cache lives under `~/Library/Caches/Wattmeter`. Profiles and the current widget summary live under `~/Library/Application Support/Wattmeter`.

Budget settings and recent events stay in Application Support. Webhook URLs are stored in macOS Keychain. Configured endpoints receive either the budget label, period, cap and percentage or today’s spending, threshold and comparison with the daily average. The prompt cap writes an expiring decision to `wattmeter_budget.json` in the Claude directory.

Installing or removing integrations creates a backup beside an existing `settings.json` in the selected Claude directory. Live limits write percentages and reset times to `rate_limits.json`. Optional tool tracking installs `wattmeter/log_tool.sh` and records timestamps, tool names, invocation IDs and file paths in `wattmeter_tools.jsonl`. Removing hooks keeps existing logs. Older tool logs can contain full tool payloads.

**Settings → Network** controls automatic app updates through Sparkle, the Anthropic service status feed and the GitHub model price feed. Automatic checks default to off on a fresh install. Manual update checks contact GitHub.

## Build from source

```bash
git clone https://github.com/emreisik95/wattmeter.git
cd wattmeter
swift test
./build.sh           # → Wattmeter.app
open Wattmeter.app
```

Requires macOS 14+, Swift 5.10+, Xcode command-line tools.

## Release pipeline

One command. Bumps version, builds, signs, notarizes, staples, tags, publishes:

```bash
./scripts/release.sh 0.3.0
```

(Needs Developer ID cert + notarytool keychain profile `wattmeter`, Sparkle signing keys, `uvx` and `gh` auth.)

## Roadmap

- [x] In-app auto-updates (Sparkle 2)
- [x] Connect budget alerts and webhooks to the dashboard
- [x] Export to CSV / HTML / PDF
- [x] Multi-provider (Claude Code + Codex CLI)
- [x] Tool invocation counts
- [x] Show anomaly detection in the dashboard
- [x] Multi-profile support
- [x] Session replay + insights
- [x] Raycast extension + URL scheme
- [ ] Full WidgetKit widget (snapshot JSON already written)
- [ ] Cursor provider (stubbed)
- [ ] Linux + Windows? *(probably not, but tempting)*

## License

MIT — see [LICENSE](LICENSE). Use it. Fork it. Ship it.

---

<div align="center">

*Not affiliated with Anthropic. "Claude" and "Claude Code" are trademarks of Anthropic, PBC.*

<sub>Made with ⚡ on a Mac that was definitely over its weekly limit.</sub>

</div>
