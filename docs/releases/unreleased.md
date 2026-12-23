<!--
草稿（2026-12-21，分支 refactor/project-structure）。版本号未定；发布时改名为 vX.Y.Z.md（release.sh 只认这个名字），
补上"What was tested"，并删掉这段注释。内容覆盖 v0.3.0 之后的两轮重构：Host–Client（现称 Hub–Node，ADR-0019–0021）
与项目结构重构（ADR-0022、0023）。
-->
## Amai (next version, draft)

Amai's storage and memory engine now run in a separate background service, Amai Hub, and the built-in local model is gone: models are connected through a subscription, an API key, or a model service you run yourself (for example Ollama or llama.cpp).

### What's new

- **Amai Hub.** The database, memory generation, search and privacy checks run in a background process that Amai starts and stops for you. The app records the screen and sends the redacted result to the Hub. Your data stays where it was (`~/Library/Application Support/Amai`).
- **Your own model service.** Besides Claude Code, ChatGPT and API keys (Anthropic, OpenAI), you can point Amai at any OpenAI-compatible service, such as Ollama, llama.cpp or LM Studio. An API key is optional. If the service runs on this Mac (`localhost` or `127.0.0.1`), nothing leaves the device and it is treated like the former local model. Any other address, including one on your local network, is treated as a remote service: Amai asks you to confirm what may be sent, and passwords, keys and password-manager content are never sent.
- **Optional embedding service for search.** The assistant and external agents can use an embedding service (any OpenAI-compatible `/v1/embeddings` endpoint) for better search. You can skip it in onboarding; without it, search uses keywords only. When you change the embedding model, the search index is rebuilt automatically.
- **One search for the assistant and external agents.** `search_memory` for MCP clients now uses the same search as the built-in assistant, and results are ordered by relevance instead of alternating between memories and activities.

- **Category access now covers everything.** The memory categories you open to the assistant or an external agent (Health, Finance, Social…) now also limit activities and screen history: something about your health stays closed unless Health is open, even if screen history is open. When an activity mixes categories and can be split by sentence, only the open sentences are returned. You can see and change the categories of an activity in its details.
- **Stricter privacy levels.** The same sentence read by text recognition and by accessibility now gets the higher of the two levels, long text is judged in full instead of by its beginning, and tool results no longer hint at whether something was left out.
- **Source dates for external agents.** Memories returned to MCP clients now list the dates of their key evidence, as the tool description always said.

### Upgrading from 0.3.x

- **External agents may see less.** Nothing is opened automatically. An agent that only had access to screen history can now read only content without personal information until you also open the categories it needs (Settings → Privacy). Categories are determined by your memory model the first time an agent reads the content, which adds a few seconds; without a usable model, undetermined content is visible only to agents with every category open.
- The first launch also upgrades the database. With a large screen history this takes about a minute, and the app shows the progress.
- On the first launch the Hub takes over your database: it makes a backup (in `~/Library/Application Support/Amai/store-adoption-backups`), rehearses the takeover on a copy, then checks the result. With a large screen history this can take a few minutes.
- **If you used the local model** for memory generation or the assistant, that choice now reads as "not set". Amai keeps recording your screen; choose another model in Settings (or add your own model service) to resume memory generation and use the assistant. The downloaded model files are not deleted; they stay in the Hugging Face cache (`~/.cache/huggingface`) until you remove them.
- External agents keep working: the `amai-mcp` path in their configuration does not change, and clients you had granted access to get a connection token automatically.
- Going back to 0.3.x: quit Amai, run `/Applications/Amai.app/Contents/MacOS/amai-hub adoption rollback --mode reverse --data-dir ~/Library/Application\ Support/Amai/store`, then install 0.3.x. Data recorded in the meantime is kept.

### Upgrading from 0.2.x

Upgrade to 0.3.x first and let it migrate your memories. This version does not migrate 0.2.x data: it tells you so and leaves the old data untouched.

### For people running the Hub themselves

- The background program is now called `amai-hub` (it was `amai-host`), and its environment variables start with `AMAI_HUB_` (they were `AMAI_HOST_`). File names in the data directory are unchanged.
- `amai-mcp` still accepts the old `--host-binary` option and `AMAI_HOST_*` variables, so existing MCP client configurations keep working.
- `inference` and `inference_token_file` in the Hub's configuration are ignored, with a warning in the log.

### What was tested

To be filled in after the release verification.

### Install

```bash
brew install --cask Penrose0v0/tap/amai
```

Requires an Apple Silicon Mac with macOS 15 or newer. The app is signed but not notarized; the Homebrew cask removes the quarantine flag after install. If you download the zip manually, run `xattr -dr com.apple.quarantine /Applications/Amai.app` before the first launch.
