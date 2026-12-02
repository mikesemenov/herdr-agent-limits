# Agent Limits

A mod for the [Herdr](https://herdr.dev) desktop app: a Limits panel under the Agents list that shows how much of each coding agent's usage limits you have used, one line per agent.

![Agent Limits](preview.png)

It covers Claude Code, Codex, Kimi Code, Grok Build, Z.ai and OpenCode Go. Each line has two slots: a short window (5 hours) and a long one (7 days, or 30 days for monthly budgets). Plans without a 5-hour limit leave that slot empty. Plans with no limits show "No limit". Usage is coloured by a green → yellow → red gradient in 10% steps. Hover a line for the reset times. OpenCode Go has a third window (monthly), so its line squeezes three slots in and labels itself "Go"; its tooltip and the ⚙ menu say "OpenCode Go".

This is a fork of [mchlkim/herdr-agent-limits](https://github.com/mchlkim/herdr-agent-limits) with Kimi and Grok support added.

## What it reads and runs

Read this before installing. The mod's `limits.sh`:

- **Reads your Claude Code sign-in** from the macOS Keychain (`Claude Code-credentials`), or from `~/.claude/.credentials.json` elsewhere. It sends the token to `https://api.anthropic.com/api/oauth/usage`, the endpoint Claude Code's `/usage` screen uses. The token is passed through stdin, never as a command argument.
- **Runs `codex app-server`** briefly and calls its `account/rateLimits/read` method. Codex handles its own sign-in.
- **Reads `~/.codex/sessions/**/*.jsonl`** for the rate limits Codex records after each answer.
- **Reads your Kimi Code sign-in** (`~/.kimi-code/credentials/*.json`) and asks `https://api.kimi.com/coding/v1/usages` — the same endpoint Kimi's `/usage` screen uses. Kimi windows: 5-hour and monthly (`limit_month_total`).
- **Reads your Grok sign-in** (`~/.grok/auth.json`) and asks grok.com's `GetGrokCreditsConfig` (gRPC-web), the endpoint behind the Grok usage screen. It answers with the used percentage and reset time of the credits window (weekly or monthly). The protobuf answer is parsed by a bundled Python 3 script. Grok's CLI offers no local limit source (`x.ai/billing` is not on `grok agent stdio` in current versions), so this is the only read.
- **Reads your Z.ai GLM Coding Plan key** and asks `https://api.z.ai/api/monitor/usage/quota/limit`, the endpoint behind z.ai's Usage page (it is not in the public API reference). Z.ai windows: the 5-hour and the weekly one, in credits on current plans and in tokens on older ones; the monthly MCP budget is not shown. The key is looked up in this order: `ZAI_API_KEY` (else `Z_AI_API_KEY` / `GLM_API_KEY`), the first line of `~/.config/herdr-app/data/agent-limits-zai.key`, then the key OpenCode stored when the plan was connected there (the `credential` table of `~/.local/share/opencode/opencode.db`, read-only with `sqlite3`). `Z_AI_API_HOST` overrides the host (for a BigModel key, `open.bigmodel.cn`).
- **Runs `opencode api get /api/experimental/usage/limits`**, which asks the local OpenCode service for the signed-in account's Go meters: the 5-hour (rolling), weekly and monthly windows, as the share used. The CLI finds the service and signs the request itself; it only talks to a running service and never starts one. No OpenCode account, or no Go subscription, means no line. The binary is looked up on `PATH`, then in `~/.opencode/bin`.
- **Writes** its cache to `~/.cache/agent-limits/`.

Accounts signed in with an API key instead of a subscription are skipped. Z.ai is the exception: its plan is used through an API key, so that key is what it reads.

## Install

Ask your agent to add this repo as a Herdr mod, or do it yourself:

```sh
git clone https://github.com/mikesemenov/herdr-agent-limits.git
cp -R herdr-agent-limits/mods/agent-limits ~/.config/herdr-app/mods/
herdr-app check ~/.config/herdr-app/mods/agent-limits
```

The mod doesn't dock itself; it goes under the Agents list in your layout. Herdr's own layouts are read-only, so clone yours first if you use one of them, then add the block right after the `agents` block (a 41 px header plus 28 px per line: 106 fits two lines, 160 four, 190 five). A block already in the layout is resized with `herdr-app do layout.resize '{"id":"agent-limits","px":190}'`:

```sh
herdr-app do layout.clone '{"name":"main","as":"my-layout"}'   # skip if your layout is already your own
cd ~/.config/herdr-app/layouts
jq '{"id":"agent-limits","type":"block","content":{"mod":"agent-limits"},"size":{"px":160}} as $b
  | walk(if type == "object" and (.children | type) == "array"
         then .children |= [.[] | select(.id != "agent-limits") | if .id == "agents" then ., $b else . end]
         else . end)' my-layout.json > my-layout.json.tmp && mv my-layout.json.tmp my-layout.json
herdr-app do layout.switch '{"name":"my-layout"}'
```

### Optional: follow Claude between server checks

The servers are asked at start, every 5 minutes and from the refresh button. To also pick up Claude's numbers after every answer, set the bundled script as Claude Code's statusline in `~/.claude/settings.json`. If you already have a statusline, pass its command after the script and it keeps working:

```json
"statusLine": {
  "type": "command",
  "command": "~/.config/herdr-app/mods/agent-limits/statusline.sh ~/bin/my-statusline"
}
```

## Requirements

macOS or Linux with `sh`, `jq`, `curl` and `python3` (the last one for the Grok answer). Codex limits need the `codex` CLI signed in with ChatGPT, Kimi limits the `kimi` CLI signed in, Grok limits the `grok` CLI signed in, Z.ai limits the plan's API key (see above; `sqlite3` only for the OpenCode store), OpenCode Go limits the `opencode` CLI with its background service running and an OpenCode account signed in.

## Known limitations

- The Claude usage endpoint is not a public API. A Claude Code update may change it; the panel then shows `!` with the error.
- The Z.ai quota endpoint is undocumented and may change shape. It answers a bad key with HTTP 200 and the refusal in the body (`{"code": 401, "success": false}`), which the mod checks; an answer without plan windows is reported as an error and the last good numbers stay.
- The OpenCode usage endpoint is experimental (`/api/experimental/…`) and may change. The `opencode` CLI reports failures on stdout with exit 0, so the mod judges the answer by its shape.
- The endpoint rate-limits. After a 429 the mod waits for the time the server asks (10 minutes if it doesn't say) and shows when it will try again.
- An expired Claude sign-in shows `!` until Claude Code renews it, which happens when you use Claude Code.
- The Grok billing endpoint is unofficial and may change shape; the parser reads it heuristically (the same heuristics as [herdr-usage-bar](https://github.com/silverwolfdoc/herdr-usage-bar)).
- Windows is not supported: the mod runs `sh`.

See "Watch out" in [RECIPE.md](RECIPE.md) for details.

`zai.svg` is the Z.ai mark from [LobeHub icons](https://github.com/lobehub/lobe-icons) (MIT), the set Herdr's own agent icons come from. The OpenCode Go line uses Herdr's own `icons/opencode.svg`.

## License

[MIT](LICENSE)
