# MLX Code

![Build](https://github.com/kochj23/MLXCode/actions/workflows/build.yml/badge.svg)
![Platform](https://img.shields.io/badge/platform-macOS%2014%2B-blue)
![License](https://img.shields.io/badge/license-MIT-green)
![Swift](https://img.shields.io/badge/Swift-5.9%2B-orange)
![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-M1%20%7C%20M2%20%7C%20M3%20%7C%20M4-silver)
![Tests](https://img.shields.io/badge/tests-617-brightgreen)
![Version](https://img.shields.io/badge/version-6.6.0-informational)

A local AI coding assistant for macOS, powered by Apple MLX. By default nothing leaves your Mac: the model runs
in-process on your GPU. When you want more, the same chat can use Ollama, TinyLLM, TinyChat, OpenWebUI, the Nova
Gateway, OpenRouter or OpenAI through [NovaAIKit](https://github.com/kochj23/NovaAIKit), with Auto failover.

MLX Code runs language models directly on Apple Silicon using [mlx-swift](https://github.com/ml-explore/mlx-swift)
and [mlx-swift-lm](https://github.com/ml-explore/mlx-swift-lm) 3.x. It provides a chat interface with 14 built-in
tools that can read files, search code, run shell commands, build Xcode projects, manage Git repos and work with
GitHub, plus any tools from MCP servers you connect.

**New in 6.6:** plan mode with per-hunk approval on a git branch, a local embeddings index that feeds relevant code
into chat automatically, speculative decoding with a draft model, an MCP client, and per-turn file checkpoints with
rewind and session restore.

Written by Jordan Koch.

---

<!-- watch-it-play:start -->
## See it in action

A narrated tour of MLX Code (Nova's AI voice; all data on screen is synthetic sample data).

**[MLX Code 6.6: Plan mode with hunk-by-hunk diff approval](https://www.youtube.com/watch?v=5_iCv-UjiA4)**

<a href="https://www.youtube.com/watch?v=5_iCv-UjiA4"><img src="https://img.youtube.com/vi/5_iCv-UjiA4/hqdefault.jpg" width="640" alt="MLX Code 6.6: Plan mode with hunk-by-hunk diff approval"></a>

<!-- watch-it-play:end -->

## Contents

- [Architecture](#architecture)
- [Features](#features)
- [AI backends (NovaAIKit)](#ai-backends-novaaikit)
- [Models](#models)
- [Nova API Server](#nova-api-server)
- [Requirements](#requirements)
- [Installation](#installation)
- [Building](#building)
- [Security](#security)
- [Test Suite](#test-suite)
- [Version History](#version-history)

---

## Architecture

```mermaid
graph TB
    subgraph Views["SwiftUI Views"]
        ChatView["ChatView<br/>+ NovaAIStatusIndicator"]
        SettingsView["SettingsView<br/>AI tab = NovaAISettingsView"]
        PromptTemplatesView
        GitHubPanelView
        CodeAnalysisPanelView
        OnboardingView
    end

    subgraph ViewModels
        ChatVM["ChatViewModel"]
        ProjectVM["ProjectViewModel"]
        GitHubVM["GitHubViewModel"]
        CodeAnalysisVM["CodeAnalysisViewModel"]
    end

    subgraph Tools["Tool Execution Layer - 14 tools + MCP"]
        direction LR
        Core["Core: File Ops, Bash, Grep, Glob, Edit"]
        Dev["Dev: Xcode, Git, GitHub, Code Nav,<br/>Code Analysis, Error Diagnosis,<br/>Test Gen, Diff Preview, Help"]
        MCPTools["mcp__server__tool<br/>(per-tool approval)"]
    end

    subgraph Agentic["Plan, index, checkpoints"]
        Plan["PlanSession<br/>hunks → git branch + commit"]
        Index["ProjectIndex (actor)<br/>NaturalLanguage embeddings"]
        Checkpoints["CheckpointStore<br/>per-turn file snapshots"]
    end

    subgraph MCP["MCP client"]
        MCPManager["MCPManager"]
        MCPConn["MCPConnection (stdio JSON-RPC)"]
        Sandbox["sandbox-exec<br/>writes: project, temp, caches"]
    end

    subgraph AI["AI layer"]
        AppAI["AppAI.shared<br/>(NovaAI, appID mlxcode)"]
        Kit["NovaAIKit 1.0.0<br/>Auto failover, retries, timeouts,<br/>validation + fallback, Keychain keys"]
        Local["NovaAIClosureModel<br/>(mlx backend = in-process)"]
    end

    subgraph Engine["In-process inference"]
        MLXService["MLXService (actor)"]
        Generator["InferenceGenerator (protocol)"]
        MLXLM["mlx-swift-lm 3.x ModelContainer"]
        Draft["Draft model<br/>SpeculativeTokenIterator"]
        ContextManager["ContextManager (actor)"]
        UserMemories["UserMemories (actor)"]
    end

    subgraph Remote["HTTP backends"]
        Ollama
        TinyLLM
        TinyChat
        OpenWebUI
        Nova["Nova Gateway / Fleet"]
        OpenRouter
        OpenAI
    end

    subgraph Security
        CommandValidator
        ModelSecurityValidator["SafeTensors-only Validator"]
        Keychain["macOS Keychain<br/>com.jkoch.mlxcode.*"]
        SecureLogger
        RepDetector["RepetitionDetector"]
    end

    subgraph External["Extensions"]
        XcodeExt["Xcode Extension - 5 commands"]
        Widget["Desktop Widget - 3 sizes"]
        NovaAPI["Nova API - port 37422"]
    end

    Views --> ViewModels
    ViewModels --> Tools
    ChatVM -->|"backend = MLX"| MLXService
    ChatVM -->|"Auto / other backends"| AppAI
    AppAI --> Kit
    Kit --> Local --> MLXService
    Kit --> Remote
    Kit --> Keychain
    MLXService --> Generator --> MLXLM
    Generator -.->|"speculative decoding"| Draft
    ContextManager --> AppAI
    ContextManager --> Index
    ChatVM --> Plan
    Plan --> AppAI
    Plan --> Index
    Tools --> Checkpoints
    MCPTools --> MCPManager --> MCPConn --> Sandbox
    MCPManager --> Keychain
    Views -.-> External
    NovaAPI --> ChatVM
```

### Chat routing

```mermaid
flowchart TD
    Send["User sends a message"] --> Ctx["ContextManager assembles<br/>system prompt + history + project"]
    Ctx --> On{"Use AI on?"}
    On -- no --> Notice["Transcript: 'AI is off' notice<br/>(nothing sent)"]
    On -- yes --> Which{"Backend"}
    Which -- "MLX (default)" --> Loaded{"Model loaded?"}
    Loaded -- no --> Ask["Ask the user to load a model<br/>or pick another backend"]
    Loaded -- yes --> InProc["MLXService.chatCompletion<br/>token streaming, native ToolSpecs, Stop"]
    Which -- "Auto / Ollama / TinyLLM / TinyChat /<br/>OpenWebUI / Nova / OpenRouter / OpenAI" --> Stream["AppAI.shared.stream(request)<br/>failover, retries, timeouts"]
    Stream -- ok --> Reply["Streamed reply"]
    Stream -- "all down" --> Err["Transcript: '⚠️ No reply: reason'<br/>UI stays usable"]
    InProc --> Reply
    Reply --> ToolsQ{"Tool calls?"}
    ToolsQ -- yes --> Run["Approve + run tools,<br/>continue the turn"]
    ToolsQ -- no --> Done["Saved conversation"]
```

### Inference path (mlx-swift-lm 3.x)

```mermaid
flowchart LR
    subgraph App["MLX Code"]
        VM["ChatViewModel<br/>generationTask"]
        Settings["AppSettings<br/>KV cache: bits / max size / prefill step"]
        Params["ModelParameters<br/>temp, topP, topK, minP,<br/>repetition penalty + context"]
        Svc["MLXService (actor)<br/>busy flag, cancellation,<br/>tool-call mapping"]
        Mapper["GenerationParameterMapper"]
        Specs["ToolSpecBuilder<br/>ToolRegistry → [ToolSpec]"]
        Fmt["NativeToolCallFormatter<br/>toolCall → &lt;tool&gt;{json}&lt;/tool&gt;"]
    end
    subgraph LM["mlx-swift-lm 3.32"]
        Loader["LLMModelFactory.loadContainer(from: URL,<br/>using: #huggingFaceTokenizerLoader())"]
        Container["ModelContainer.prepare / generate"]
        Stream["AsyncStream&lt;Generation&gt;<br/>.chunk / .toolCall / .info"]
    end
    subgraph HF["Hugging Face"]
        Hub["HubClient.downloadSnapshot<br/>*.safetensors *.json *.jinja *.txt *.model"]
        Tok["swift-transformers Tokenizers<br/>(chat template)"]
    end

    Hub --> Loader
    Tok --> Loader
    VM --> Svc
    Specs --> Svc
    Params --> Mapper
    Settings --> Mapper
    Mapper -->|GenerateParameters| Container
    Svc --> Container --> Stream
    Stream -->|chunks| Svc
    Stream -->|tool calls| Fmt --> Svc
    Svc -->|stream to UI| VM
    VM -. "Stop: Task.cancel()" .-> Svc
```

---

## Features

### Native on-device inference (mlx-swift-lm 3.x)

- **Real Stop**: Stop cancels the generation task; token generation ends inside mlx-swift-lm (or the HTTP stream is
  closed for a remote backend) and the next request starts immediately. The partial answer is kept.
- **Native tool calling**: the tool registry is sent to the model's chat template as `ToolSpec`s, and
  `Generation.toolCall` events (Qwen, Llama, Mistral, Gemma, Harmony and more) feed the approval flow, several calls
  per turn. The `<tool>…</tool>` text protocol is the fallback, and it's also what remote backends use.
- **KV-cache controls**: Settings › Model: KV quantization (none / 8-bit / 4-bit), max KV size (rotating cache),
  prefill step size.
- **Full sampling controls**: temperature, top-p, top-k, min-p, repetition penalty (default 1.1) and repetition
  context size.
- **Complete downloads**: chat templates (`*.jinja`), BPE merges (`*.txt`) and SentencePiece models (`*.model`) come
  with weights and configs.
- **Context detection**: the context window is read from `config.json`, including nested `text_config`.

### Plan mode with per-hunk approval

Click **Plan** in the toolbar (or type `/plan <task>`). The selected AI backend proposes a summary, the steps and the
complete new contents of every file it wants to change; MLX Code turns each file into a line diff and shows every
hunk with a checkbox. Apply writes only the accepted hunks, on a new `mlxcode/plan-<time>` branch as a single commit
that contains only the plan's files. Files named in the task and matches from the project index are sent as
context. Plan paths can't be absolute, contain `..`, touch `.git` or escape the project through a symlink.

```mermaid
flowchart LR
    Task["Task + context files"] --> Model["AI backend"]
    Model --> Parse["PlanParser<br/>SUMMARY / STEPS / FILE blocks"]
    Parse --> Diff["LineDiff → hunks"]
    Diff --> Review["Accept / reject each hunk"]
    Review --> Branch["git checkout -b mlxcode/plan-…"]
    Branch --> Write["Write accepted hunks"]
    Write --> Commit["git commit --only plan files"]
```

### Project index (local embeddings)

Source files are split into ~40-line chunks and embedded on-device with Apple's NaturalLanguage sentence embedding
(identifiers are split into words first); nothing leaves the Mac. Ranking is cosine similarity plus a bonus for exact
identifier matches. When a project is set, chat adds the best-matching code for your latest message to the context,
inside the project-context budget. The index builds in the background the first time and refreshes incrementally
(unchanged files are reused); build folders are skipped and symlinks are never followed.

### Speculative decoding

Settings › Model › Speculative Decoding: choose a small draft model from the same family (for example a 0.5B next to
a 32B) and how many tokens it drafts per round. The main model verifies the draft in one pass through mlx-swift-lm's
`SpeculativeTokenIterator`, so output is the main model's; only the speed changes. A draft whose tokenizer differs
is rejected with a reason. The status line shows decode tok/s and the share of drafted tokens accepted.

Measured on an Apple Silicon Mac Studio with Qwen2.5-32B-Instruct 4-bit plus a Qwen2.5-0.5B-Instruct 4-bit draft,
greedy decoding, 256 tokens, median of 3 runs per setting. Other GPU work ran at the same time, so the baseline
moved between about 15 and 23 tok/s; compare within a row:

| Draft tokens | Main only (tok/s) | Main + draft (tok/s) | Speed-up | Drafts accepted |
|---|---|---|---|---|
| 2 | 17.4 | 19.9 | 1.15× | 72% |
| 3 | 14.6 | 24.7 | 1.69× | 69% |
| 4 | 23.1 / 15.3 | 29.3 / 20.2 | 1.27× / 1.32× | 63% |
| 6 | 18.6 | 9.0 | 0.49× (slower) | 54% |
| 8 | 22.3 | 16.6 | 0.74× (slower) | n/a |

Three or four draft tokens helped (about 1.15–1.7×); six or more made it slower. In every run the output text was
identical to the main model alone. The default is 4.

### MCP servers

Settings › MCP connects [Model Context Protocol](https://modelcontextprotocol.io) servers over stdio (for example
`npx -y <server-package>` or `uvx <server>`). Their tools show up as `mcp__<server>__<tool>` next to the built-in
tools. MCP servers are treated as untrusted:

- they start with a minimal environment; any variables you give them (API keys) are stored in the Keychain
- by default they run under `sandbox-exec` with file writes limited to the project, temp folders and package caches
- messages are capped at 4 MB, requests time out after 30 s, and stderr is never logged
- tool output is truncated and handed to the model labelled as untrusted data
- every MCP tool asks before it runs, even with "Auto-approve All", until you tick **always allow** for that tool

### Checkpoints, rewind and session restore

Before `file_operations` or `diff_preview` changes a file, its current bytes are saved under the user message that
started the turn. **Rewind to here** on a user message restores every file touched in that turn or later, removes
files those turns created, cuts the conversation back and puts your message back in the input box. Shell commands
run through the bash tool, directories and files over 10 MB aren't tracked. The conversation you had open is
reopened at launch.

### 14 built-in tools

| Tool | Purpose | Tier |
|---|---|---|
| **File Operations** | Read, write, edit, list, delete files | Core |
| **Bash** | Run shell commands | Core |
| **Grep** | Search file contents with regex | Core |
| **Glob** | Find files by pattern | Core |
| **Edit** | Apply targeted file edits | Core |
| **Xcode** | Build, test, clean, archive, deploy | Dev |
| **Git** | Status, diff, commit, branch, log, push, pull | Dev |
| **GitHub** | Issues, PRs, branches, credential scanning | Dev |
| **Code Navigation** | Jump to definitions, find symbols | Dev |
| **Code Analysis** | Metrics, dependencies, lint | Dev |
| **Error Diagnosis** | Analyze and explain build errors | Dev |
| **Test Generation** | Create unit tests from source files | Dev |
| **Diff Preview** | Show before/after file changes | Dev |
| **Help** | List available commands and usage | Dev |

Read-only tools auto-approve. Write and execute tools need confirmation. MCP tools always ask unless you allow that
specific tool.

### Slash commands

```
/commit    /review    /test      /docs
/refactor  /explain   /optimize  /fix
/search    /plan      /help      /clear
```

`/review`, `/test`, `/docs`, `/refactor`, `/explain`, `/optimize` and `/plan` ask the selected AI backend (through
NovaAIKit). `/search`, `/index`, `/help` and `/clear` don't need a model.

### Prompt engineering toolkit

15 curated prompt templates across 9 categories (Review, Debug, Generate, Refactor, Test, Document, Security,
Performance, Deploy). Browse, fill variables, preview and send, all in-app.

### Xcode Source Editor Extension

Select code in Xcode and use **Editor › MLX Code**: Explain Selection, Refactor Selection, Generate Tests, Fix
Issues, Ask MLX Code. The extension hands the request to the app through the shared App Group container and the
`mlxcode://` URL scheme; the app answers with whichever AI backend is selected.

### Desktop widget (WidgetKit)

Small, medium and large sizes showing model status, token speed, memory use and quick-action deep links.

### GitHub integration

View and create issues, list and create PRs, manage branches, scan for exposed credentials before pushing.

### User memories

50+ built-in coding standards across 8 categories injected into the system prompt. Custom memories stay local.

### Context management

- Token budgeting: 70% messages, 20% project context, 10% summary
- Automatic message compaction when the context fills up; message summaries come from the AI backend and fall back
  to the message's first sentence when AI is off or unavailable
- Live context-window usage bar
- Project context auto-included when a workspace is open, including the most relevant code from the local
  embeddings index

### Syntax highlighting

Swift, Python, JavaScript, TypeScript, Bash, JSON and Objective-C.

---

## AI backends (NovaAIKit)

MLX Code uses [NovaAIKit 1.0.0](https://github.com/kochj23/NovaAIKit) (products `NovaAIKit` and `NovaAIKitMLX`), the
same AI layer as every other Jordan Koch macOS app. **Settings › AI** is NovaAIKit's settings view:

| Setting | What it does |
|---|---|
| **Use AI** | On/off. Off = nothing is sent to any model. |
| **Backend** | Auto, Ollama, MLX (Apple Silicon), TinyLLM, TinyChat, OpenWebUI, Nova Gateway / Fleet, OpenRouter, OpenAI |
| **Model / URL** | Per backend; models are listed from the backend, URLs are editable |
| **API keys** | SecureField → macOS Keychain only; a stored key is shown as "stored", never as text |
| **Timeout** | 10 s – 300 s per request |
| **Test connection** | Probes the selected backend (Auto: all of them) |

- **MLX (Apple Silicon)** is the default and means the model loaded in MLX Code itself: the app's mlx-swift-lm engine
  is plugged into NovaAIKit's `mlx` backend (`NovaAIClosureModel`), so chat keeps native token streaming, tool
  specs and Stop. Nothing leaves the Mac.
- **Auto** tries Ollama → MLX (in-process) → TinyChat → TinyLLM → OpenWebUI → Nova Gateway → OpenRouter → OpenAI,
  skipping servers that just failed and keyed clouds without a key. Transient errors are retried with backoff.
- **Status indicator** in the chat toolbar: green = reachable (backend, host, latency), orange = offline, grey = off.
  Click it to re-check.

### When AI is off or unavailable

| Feature | AI off | Every backend down / reply rejected |
|---|---|---|
| Chat | Transcript notice ("AI is off…"), nothing sent | Transcript shows "⚠️ No reply: <reason>", UI stays usable |
| Message summaries (context compaction) | First sentence of the message | First sentence of the message |
| AI slash commands, multi-file transform/generate | Readable "AI is turned off" error | The backend error |
| Tools, Git/GitHub, Xcode, project panels, `/search`, `/index` | Work normally | Work normally |

Summaries are validated (non-empty, plain text, ≤ 240 characters) before use.

### Keys and migration

- Keys live only in the Keychain under `com.jkoch.mlxcode.<backend>` (account `apiKey`), and are only sent over
  https.
- On first launch of 6.5.0 the v6.4 balancer's OpenRouter key (`com.jordankoch.mlxcode.openrouter`) is copied to
  `com.jkoch.mlxcode.openrouter`, verified, and the old item is deleted. The balancer toggles become **Auto** if any
  was on, and a custom Nova Gateway URL is kept. Any plaintext AI keys in UserDefaults are moved to the Keychain or
  deleted.
- Google/Azure/AWS/IBM backends are not supported (MLX Code never shipped them).

---

## Models

Uses [mlx-community](https://huggingface.co/mlx-community) models from Hugging Face, quantized for Apple Silicon.

| Model | Size | Context | Best for |
|---|---|---|---|
| **Qwen3.5 9B** (default) | ~5 GB | 256K | General coding, native tool calling (16 GB+ RAM) |
| Qwen3-Coder 30B-A3B (MoE) | ~17 GB | 256K | Agentic coding (32 GB+ RAM) |
| Devstral Small 2 24B | ~14 GB | 384K | Software-engineering agent tasks (32 GB+ RAM) |
| Qwen3.6 35B-A3B (MoE) | ~20 GB | 256K | High quality at MoE speed (32 GB+ RAM) |
| Qwen3.6 27B | ~16 GB | 256K | Best quality, slower (32 GB+ RAM) |
| Gemma 4 E4B | ~4 GB | 128K | Efficient general model |
| Qwen3.5 2B | ~1.5 GB | 256K | Fast edits on 8 GB Macs |
| Qwen 2.5 7B (legacy) | ~4 GB | 32K | Kept for existing installs |

All entries are `mlx-community` 4-bit repos supported by mlx-swift-lm 3.32. Long contexts need a lot of memory; use
the KV-cache settings to cap or quantize them. Models download through the native Swift Hugging Face client
(`HubClient`). Custom mlx-community models work too. Only **SafeTensors** weights are accepted; PyTorch pickle
files are rejected.

---

## Nova API Server

Local HTTP API on port **37422** (loopback only). POST/DELETE need the app's bearer token. Chat requests go through
the same routing as the UI (selected backend, AI on/off).

| Method | Endpoint | Description |
|---|---|---|
| GET | /api/status | App status, model state, uptime |
| GET | /api/ping | Health check |
| GET | /api/conversations | List all conversations |
| POST | /api/chat | Send message, get response |
| GET | /api/model | Current model info |
| POST | /api/model/load | Load a model |
| GET | /api/metrics | Performance metrics (tokens/sec, memory) |
| POST | /api/cancel | Cancel current generation |
| GET | /api/prompts | List prompt templates |
| POST | /api/prompts/render | Render template with variables |

---

## Requirements

- **macOS 14.0** (Sonoma) or later
- **Apple Silicon** (M1, M2, M3, M4)
- **8 GB RAM** minimum (16 GB recommended) for in-process models
- **No Python required**: inference and downloads are pure Swift
- Optional: a local or LAN Ollama / TinyLLM / TinyChat / OpenWebUI server, the Nova Gateway, or an OpenRouter /
  OpenAI key
- **Xcode 26+** only to build from source

## Installation

### From DMG

1. Get `MLX Code-v6.6.0-build11.dmg` from Releases.
2. Open it and drag **MLX Code** into **Applications**.
3. Launch it, download a model from Settings › Model (or pick another backend in Settings › AI).

> **"MLX Code can't be opened because the developer cannot be verified"?** The build isn't Developer-ID-signed and
> notarized. Open it anyway: on macOS 15 and later, double-click it, dismiss the dialog, then **System Settings ›
> Privacy & Security › Open Anyway**. Or: `xattr -dr com.apple.quarantine "/Applications/MLX Code.app"`.
> Notarized releases open with no prompt. Maintainers: see [RELEASE.md](RELEASE.md).

### Enabling the Xcode extension

1. System Settings › Privacy & Security › Extensions › Xcode Source Editor
2. Enable **MLX Code**
3. Restart Xcode, select code, then **Editor › MLX Code**

---

## Building

Requires **Xcode 26 or later** and Apple's **Metal Toolchain** (MLX compiles Metal shaders):

```bash
xcodebuild -downloadComponent MetalToolchain
git clone git@github.com:kochj23/MLXCode.git
cd MLXCode
open "MLX Code.xcodeproj"   # resolves mlx-swift, mlx-swift-lm, swift-huggingface, swift-transformers, NovaAIKit
```

Command-line builds must pass `-skipMacroValidation -skipPackagePluginValidation` (mlx-swift-lm's
`#huggingFaceTokenizerLoader()` is a Swift macro), or trust the macro once in Xcode (Trust & Enable).
mlx-swift's bundled Metal kernels produce `-Wc++17-extensions` notes; `Config/ThirdPartyWarnings.xcconfig` silences
exactly those for a zero-warning build: `XCODE_XCCONFIG_FILE=Config/ThirdPartyWarnings.xcconfig xcodebuild …`.

```bash
xcodebuild -project "MLX Code.xcodeproj" -scheme "MLX Code" -configuration Release \
  -skipMacroValidation -skipPackagePluginValidation build
```

Pinned dependency versions are committed in
`MLX Code.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`. Release: `scripts/release.sh`
(Developer ID + notarization, see [RELEASE.md](RELEASE.md)).

> A wall of `CompileMetalFile … missing Metal Toolchain` errors means the Metal Toolchain isn't installed.

---

## Security

- **Local by default**: the default backend is the in-process MLX model; nothing leaves the Mac unless you pick a
  remote backend
- **Keys in the Keychain only** (`com.jkoch.mlxcode.*`), never in UserDefaults, files or the environment; refused over
  plain http; never logged
- **MCP servers are untrusted**: minimal environment, Keychain-stored variables, `sandbox-exec` write limits by
  default, size limits and timeouts, output labelled untrusted, per-tool approval
- **Plan mode** only writes inside the project (no absolute paths, `..`, `.git` or symlink escapes) and commits only
  the plan's files
- **Checkpoints and the project index** are stored owner-only (0600) in Application Support
- **CommandValidator** blocks dangerous shell patterns (rm -rf, fork bombs, sudo, eval, curl|sh)
- **ModelSecurityValidator** enforces SafeTensors-only and verifies hashes via CryptoKit
- **Nova API** binds to loopback, requires a bearer token for POST/DELETE, no wildcard CORS
- **SecureLogger** with category-based logging, no PII in logs
- **RepetitionDetector** stops inference loops
- No telemetry, analytics or crash reporting

### What it does not do

- No web browsing or URL fetching
- No image/video/audio generation
- Small local models (3–14B) mean imperfect multi-step reasoning; tool calls from local models are sometimes
  malformed (JSON auto-repair helps)
- The Xcode extension opens the app rather than answering inline

---

## Test Suite

617 tests across 33 files: models, services, security, context budgeting, build parsing, Keychain, tool registry,
JSON repair, prompt templates, source-level security scans, the inference engine (parameter mapping,
Stop/cancellation, native tool calls, download patterns, catalog, context parsing) via a mock generator, and the
NovaAIKit integration (`AIKitAdoptionTests`: unit, security, retry, performance, integration, functional and frame
tests with a stub URLProtocol and in-memory Keychain; no network, no real keys, no model download). 6.6 adds plan
mode (parsing, hunks, path validation, a real throwaway git repo), the project index (real NaturalLanguage
embeddings), speculative decoding, the MCP client (a scripted stdio server, the write sandbox, environment and
approval rules) and checkpoints/rewind/session restore.

```bash
xcodebuild -project "MLX Code.xcodeproj" -scheme "MLX Code" \
  -destination "platform=macOS" -skipMacroValidation -skipPackagePluginValidation test
```

Optional real-model integration test (skipped by default):

```bash
TEST_RUNNER_MLXCODE_INTEGRATION=1 TEST_RUNNER_MLXCODE_MODEL_PATH=/path/to/mlx-model \
  xcodebuild -project "MLX Code.xcodeproj" -scheme "MLX Code" -destination "platform=macOS" \
  -skipMacroValidation -only-testing:"MLX Code Tests/MLXServiceTests/testIntegrationLoadAndStreamRealModel" test
```

Speculative decoding benchmark (opt-in, real local models; also checks greedy output is unchanged):

```bash
TEST_RUNNER_MLXCODE_INTEGRATION=1 TEST_RUNNER_MLXCODE_MODEL_PATH=/path/to/main-model \
TEST_RUNNER_MLXCODE_DRAFT_PATH=/path/to/draft-model \
  xcodebuild -project "MLX Code.xcodeproj" -scheme "MLX Code" -destination "platform=macOS" \
  -skipMacroValidation -only-testing:"MLX Code Tests/SpeculativeDecodingTests/testBenchmarkSpeculativeDecoding" test
```

---

## Version History

| Version | Date | Highlights |
|---|---|---|
| 6.6.0 | 2026-12-01 | Plan mode with per-hunk approval on a git branch, local embeddings project index with automatic context, speculative decoding with a draft model, MCP client (sandboxed, per-tool approval), per-turn file checkpoints with rewind, session restore |
| 6.5.0 | 2026-11-11 | AI moved to NovaAIKit 1.0.0: AI on/off, 9-way backend picker with Auto failover, in-process MLX as the `mlx` backend, Keychain-only keys (`com.jkoch.mlxcode.*`), status indicator, validated summaries with built-in fallback; the v6.4 balancer, OpenRouter client and KeychainStore removed |
| 6.4.0 | 2026-11-06 | mlx-swift-lm 3.32 / mlx-swift 0.32.3, real Stop, native tool calling, KV-cache settings, min-p, model catalog refresh, complete tokenizer downloads; multi-model load balancer |
| 6.3.0 | 2026-03-04 | Native model downloads, tool-call reliability, Xcode Source Editor Extension |
| 6.1.0 | 2026-02-26 | Security hardening and code-quality audit |
| 5.0.0 | 2026-02-19 | Focused rewrite: removed media generation, RAG and auxiliary panels |
| 4.0.0 | 2026-02-19 | Native mlx-swift inference |
| 1.0.0 | 2025-11-18 | Initial release |

See [CHANGELOG.md](CHANGELOG.md) for details.

---

## License

MIT License. Copyright 2025-2026 Jordan Koch. See [LICENSE](LICENSE).

---

Written by Jordan Koch ([@kochj23](https://github.com/kochj23))
