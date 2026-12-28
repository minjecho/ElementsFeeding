---
name: discord-sync
description: >-
  Synchronize messages, planning notes, and image/file attachments from Discord channels into the workspace, and post summaries, flowcharts, or files back to Discord. Use whenever the user mentions Discord channels, reading team materials from Discord, downloading Discord attachments, or sending updates to Discord.
---

# Discord Sync Skill

Use this skill to read Discord messages/attachments into `docs/discord/` and send updates/files back to Discord channels using the built-in Windows PowerShell 5.1 script [discord_tool.ps1](./scripts/discord_tool.ps1). No Python or Node.js installation is required.

## 1. Configuration

Credentials are stored locally at `.discord.local.json` (git-ignored).
Template: `.discord.example.json`:

```json
{
  "bot_token": "PUT_YOUR_DISCORD_BOT_TOKEN_HERE",
  "guild_id": "",
  "default_channel": ""
}
```

- If `guild_id` is empty and the bot belongs to only 1 server, it is auto-selected.
- You can also provide the token via the `DISCORD_BOT_TOKEN` environment variable.
- Never commit or print the bot token.

## 2. Commands

Run these commands from the workspace root. Since Discord API requests require network access, run them sandboxed first; if blocked by the sandbox network boundary, rerun the single `discord_tool.ps1` command with `BypassSandbox: true`.

- **Check bot connection & connected servers**:
  `powershell -NoProfile -ExecutionPolicy Bypass -File .agents/skills/discord-sync/scripts/discord_tool.ps1 -Action check`

- **List channels and active threads**:
  `powershell -NoProfile -ExecutionPolicy Bypass -File .agents/skills/discord-sync/scripts/discord_tool.ps1 -Action channels`

- **Sync messages & attachments from a channel**:
  `powershell -NoProfile -ExecutionPolicy Bypass -File .agents/skills/discord-sync/scripts/discord_tool.ps1 -Action sync -ChannelName "<channel>" -Limit 50`
  - Optional: `-ChannelId "<id>"`, `-After "<last_message_id>"`, `-NoAttachments`, `-Force`
  - Automatically creates `docs/discord/.gdignore` so Godot 4 does not auto-import raw Discord attachments.

- **Archive all channels & threads for a KST date range (Markdown + attachments)**:
  `powershell -NoProfile -ExecutionPolicy Bypass -File .agents/skills/discord-sync/scripts/discord_tool.ps1 -Action archive -Since "2026-12-24" -Until "2026-12-26" -OutputDir "docs/discord/2026-12-24_2026-12-26"`
  - Saves one `<channel>.md` per active channel/thread (grouped by KST date), `README.md` index, `archive.json`, and deduplicated attachments in `attachments/<channel>/`.

- **Send a message (auto-chunked at 1900 chars, code-block safe)**:
  - Short message:
    `powershell -NoProfile -ExecutionPolicy Bypass -File .agents/skills/discord-sync/scripts/discord_tool.ps1 -Action send -ChannelName "<channel>" -Message "text"`
  - Multi-line Korean Markdown (recommended — write to `docs/discord/outbox.md` first):
    `powershell -NoProfile -ExecutionPolicy Bypass -File .agents/skills/discord-sync/scripts/discord_tool.ps1 -Action send -ChannelName "<channel>" -MessageFile "docs/discord/outbox.md"`
  - Attach a local file:
    `powershell -NoProfile -ExecutionPolicy Bypass -File .agents/skills/discord-sync/scripts/discord_tool.ps1 -Action send -ChannelName "<channel>" -MessageFile "docs/discord/outbox.md" -AttachFile "path/to/file.png"`

## 3. Workflow After `sync`

1. Read the generated transcript `docs/discord/<channel_name>_<channel_id>/messages.md` (and `messages.json` if structured lookup is needed).
2. Inspect downloaded images, PDFs, or documents inside `docs/discord/<channel_name>_<channel_id>/attachments/` using `read_file`.
3. Only copy finalized game assets into `image/` when integrating them into the Godot project.

## 4. Troubleshooting

- **Empty message contents warning**: Enable **Message Content Intent** under Discord Developer Portal → **Bot** → **Privileged Gateway Intents** → **Save Changes**.
- **HTTP 403 (`50001 Missing Access` / `50013 Missing Permissions`)**: Re-invite the bot via **OAuth2 → URL Generator** with scopes `bot` and permissions `117760` (`View Channels`, `Send Messages`, `Attach Files`, `Read Message History`), and ensure private channels grant the bot role access.
- **HTTP 401**: Confirm `bot_token` in `.discord.local.json` matches the active token from **Bot → Reset Token**.
