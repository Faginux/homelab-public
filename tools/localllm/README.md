# localllm

`localllm` is a Go bridge between orchestrator agents and a local Ollama service on `127.0.0.1:11434`.
It runs as a pure-function task runner with no model tools, no network access outside loopback, and no shell execution except `nvidia-smi` for VRAM preflight.
Every model response returns JSON with the label `untrusted_local_llm_output` so the orchestrator treats it as data, never as an instruction.

> [!NOTE]
> The design, milestones, and evaluation notes live in `PLANS/PLAN-LOCAL-LLM.md`.
> That document is a private note and is not in the public repository.

## Architecture

- **Loopback only:** `ollama_url` accepts only `http` with a literal loopback IP address and port (default `http://127.0.0.1:11434`).
- **No model tools:** Requests to Ollama omit `tools`, `images`, and `raw` fields.
- **Single process rule:** Only `internal/gpu` starts an external binary (`nvidia-smi.exe` from the Windows system directory, with fixed arguments).
- **Single-flight execution:** `localllm` serializes task calls one at a time inside the process.
- **Two write locations:** The binary writes only daily audit files in `audit_dir` and new draft files in `staging_dir`.

## CLI Commands

Run `localllm` from a terminal or via an MCP client:

| Command | Purpose |
|---|---|
| `localllm mcp` | Start the MCP server on stdin and stdout. |
| `localllm run <task> [flags]` | Run `summarize`, `extract`, `classify`, or `draft` and print JSON. |
| `localllm health` | Report engine state, loaded models, free VRAM, budget, and roots. |
| `localllm stats [--days N]` | Summarize audit records for `N` days (default `7`, maximum `30`). |
| `localllm eval --cases <dir>` | Run golden-set JSON cases against accuracy and latency thresholds. |
| `localllm view --path <file>` | Print redacted file lines without calling a model. |
| `localllm version` | Print the build version string. |

Common flags and exit behavior:

- Every command except `version` and `help` accepts `--config <file>`.
- When `--config` is absent, `localllm` reads `LOCALLLM_CONFIG` or looks for `localllm.config.json` beside or above the binary.
- `run` accepts `--path <file>` (repeatable), `--stdin`, `--tier s|m`, `--style text|log`, `--focus <text>`, `--field name:type[:desc]`, `--label <label[:desc]>`, `--instruction <text>`, and `--kind markdown|powershell|yaml|text`.
- `view` accepts `--path <file>` (repeatable), `--start <n>`, `--lines <n>` (default `200`, maximum `500`), and `--json`.
- Exit codes: `0` when result status is `ok`, `1` for any other status or error, and `2` for invalid flags.

## MCP Tools

`localllm mcp` exposes five tools over stdio with no resources, no prompts, and no network listener:

| Tool | Read-only | Purpose |
|---|---|---|
| `llm_health` | Yes | Report Ollama version, loaded models, free VRAM, budget, and lock state. |
| `llm_summarize` | Yes | Summarize files or up to 4000 inline characters (`style`: `text` or `log`). |
| `llm_extract` | Yes | Extract named `string` or `list` fields from files or inline text. |
| `llm_classify` | Yes | Assign one label from 2 to 20 choices to up to 50 files or inline text. |
| `llm_draft` | Staging write | Draft text (`markdown`, `powershell`, `yaml`, or `text`) into `staging_dir`. |

When a call cannot run (for example `busy`, `engine_down`, `timeout`, `refused`, or `model_not_allowed`), the tool returns normal JSON with that `status`.
The orchestrator then runs its fallback step.

## Configuration and Model Lock

Copy `config.example.json` to `localllm.config.json` outside the repository (for example `C:\ollama\localllm.config.json`).
Unknown JSON fields cause a load error.
Hard-coded ceilings stop any config file from raising limits above safe maxima.

Key settings from `config.example.json`:

| Key | Example value | Meaning |
|---|---|---|
| `ollama_url` | `http://127.0.0.1:11434` | Loopback HTTP endpoint for Ollama. |
| `allowed_roots` | `["C:\\work\\repos", "C:\\ollama\\inbox"]` | Drive-absolute roots permitted for input files. |
| `staging_dir` | `C:\ollama\staging` | Destination directory for `draft` outputs. |
| `audit_dir` | `C:\ollama\logs` | Directory for `audit-YYYY-MM-DD.jsonl` and rotated Ollama logs. |
| `models_lock` | `C:\ollama\models.lock.json` | Path to the SHA256 model allowlist file. |
| `raw_model_input` | `false` | Send unredacted input to the local model while still scrubbing output. |
| `vram_budget_mib` | `7926` | Maximum model VRAM footprint permitted by preflight. |
| `vram_margin_mib` | `1024` | Minimum free VRAM margin required before loading a model. |
| `num_ctx` | `16384` | Model context window in tokens (default `8192`, max `32768`). |
| `chunk_chars` | `20000` | Maximum characters per chunk for summarize, extract, and draft. |
| `classify_chars` | `8000` | Maximum characters per document for `classify`. |
| `keep_alive` | `2m` | Model residency duration after a call (maximum `2m`). |
| `audit_retention_days` | `30` | Days to retain audit logs and rotated server logs (maximum `30`). |

`models.lock.json` pins each approved model by tag, SHA256 digest, and `vram_mib`, and refuses any `-cloud` or `:cloud` tag:

| Model tag | Config role | `vram_mib` |
|---|---|---|
| `qwen3:4b-instruct-2507-q4_K_M` | `default` tier `s` | `4200` |
| `bonsai-2:9b` | `extract` tier `m` | `4000` |
| `hf.co/unsloth/gemma-4-12B-it-qat-GGUF:UD-Q4_K_XL` | `classify` tier `s` | `7900` |

## Safety Layers

1. **Allowed roots and denied names:** Input paths must be drive-absolute, regular, text-only files with one hard link (`links == 1`). File size must stay within `max_file_bytes` (2 MiB) and `max_call_bytes` (8 MiB). The policy resolves the canonical path from the open handle. It blocks `.ssh`, `.gnupg`, `.aws`, `.kube`, `.docker`, `.git`, `.env*` (except `.env.example`), `*.key`, `*.pem`, `*.kdbx`, `*.agekey`, `keys.txt`, and `telegram.config.psd1`.
2. **Input redaction and taint scrub:** Regex rules strip known secret formats such as PEM keys, JWTs, age keys, GitHub tokens, Telegram tokens, and Tailscale keys. They also strip password hashes, auth headers, URL credentials, key/value pairs, and secret CLI flags. Rules always run on model outputs. They also run on model inputs unless `raw_model_input` is `true`. In-memory `Taint` tracking scrubs input secret values from outputs even when encoded as base64, hex, URL-escaped, reversed, or changed in case.
3. **Redacted file view:** `localllm view` applies the same path policy, redaction rules, and taint scrub without invoking Ollama, returning `untrusted_file_text_redacted`.
4. **Staging write path:** `draft` creates a new file inside `staging_dir` under `<date>\<time>-draft-<hash><ext>` using exclusive creation (`O_EXCL`). Neither the caller nor the model controls the output path.
5. **VRAM preflight:** Before loading an unloaded model, `localllm` queries `nvidia-smi` and requires `free_mib >= model.vram_mib + vram_margin_mib` within `vram_budget_mib`. Otherwise it falls back to a smaller tier or returns `busy`.
6. **Audit retention:** Every call appends one metadata-only JSON line to `audit-YYYY-MM-DD.jsonl` with no input text or model output. On startup, `localllm` prunes `audit-YYYY-MM-DD.jsonl` files and NSSM-rotated `server-YYYYMMDDTHHMMSS.mmm.log` files older than `audit_retention_days`, keeping `server.log` and `server-1.log` intact.

## Helper Scripts

- `install/Install-OllamaService.ps1`: Runs a dry run by default. With `-Apply` in an elevated PowerShell 7 terminal, it creates `C:\ollama\{models,logs,staging,inbox,eval,bin}` with explicit ACLs. It then extracts a pinned Ollama zip to `C:\Program Files\Ollama` and copies pinned `nssm.exe` to `C:\Program Files\NSSM`. Finally, it installs service `Ollama` under `NT AUTHORITY\LocalService` (`127.0.0.1:11434`, `OLLAMA_NO_CLOUD=1`, `OLLAMA_KEEP_ALIVE=2m`) and adds inbound block firewall rules.
- `install/Uninstall-OllamaService.ps1`: Runs a dry run by default. With `-Apply`, it stops and removes the `Ollama` service, firewall rules, and `C:\Program Files\Ollama`. It keeps `C:\ollama` unless you pass `-RemoveData`.
- `scripts/Test-LlmDraft.ps1`: Checks PowerShell drafts written to staging. It parses the file AST and flags dangerous calls (`Invoke-Expression`, `Start-Process`, `Remove-Item`, `sc.exe`, `reg.exe`, `docker`, `ssh`, `DownloadString`, `EncodedCommand`). When installed, it also runs `Invoke-ScriptAnalyzer` without `-Fix`.

## Build and Test

Run these commands from `tools/localllm`:

```powershell
# Run unit and safety-guard tests across all packages
go test ./...

# Run static analysis
go vet ./...

# Build the Windows executable into C:\ollama\bin
go build -o C:\ollama\bin\localllm.exe ./cmd/localllm
```
