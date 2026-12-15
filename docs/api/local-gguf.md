# Embedded on-device inference

Windows, Linux Chromium, Android (64-bit) and iOS share a pinned llama.cpp CPU runtime. It runs
inside Kelpie without Ollama, a listening server or a network connection. This
backend accepts text and chat messages. Import an **instruction-tuned GGUF**
with a llama.cpp-supported chat template; vision/audio projectors and arbitrary
model formats are not supported. Model weights are user data, never bundled.

Settings / Local AI offers **Import GGUF model** and **Use imported model** on
both mobile platforms, with **Unload on-device model** to free memory. Windows
offers **Choose GGUF** and **Load on device**.
Import copies the mobile file into app-private storage; the last imported file
can be reused after restart. Loading is explicit after restart, so opening the
browser does not immediately allocate a model. Start with a small model on a
6 GB tablet. Memory admission leaves room for the browser and operating system;
an oversized file returns `MODEL_MEMORY_LIMIT` with a smaller-model/LAN suggestion.

## Device HTTP / MCP

Authenticated `POST /v1/ai-load`:

```json
{"backend":"native","model":"/device/path/model.gguf","contextSize":2048}
```

The path is on the device running Kelpie. On mobile, use the import control to
copy a model from Files/Documents. `contextSize` is bounded to 256–8192 tokens.

`ai-infer` accepts `prompt`, optional `text`, or `messages` containing string
`role`/`content` pairs (system, user, assistant). `maxTokens` defaults to 256 and
is bounded to 1–4096; input plus output must fit the context. Temperature is 0–2.
Responses include `backend: native`, `response`, `tokensUsed`, `finishReason`
and `inferenceTimeMs`. Every request starts a fresh context; caller-supplied
messages provide conversation history. `context` can collect `page_text`, `dom`
or `accessibility` from the selected browser tab. `agent: true` is rejected:
the embedded runtime performs text generation, not browser tool execution.
`ai-cancel` stops active evaluation; `ai-unload` cancels and waits for the active
operation before releasing memory. Other concurrent operations fail with `AI_BUSY`.

Errors include `MODEL_NOT_FOUND`, `MODEL_LOAD_FAILED`,
`MODEL_TEMPLATE_UNSUPPORTED`, `MODEL_MEMORY_LIMIT`, `CONTEXT_TOO_LONG`,
`INPUT_NOT_SUPPORTED` and `INFERENCE_CANCELLED`.

## Linux Chromium

Choose **Settings → Local AI → Models**. Load a local GGUF or save a named
OpenAI-compatible server. Use **List models**, **Test** and **Use model** to
check and select it. A loopback address points to the Linux computer. The CPU
runtime checks available memory before loading. Direct MCP accepts a file path
in `model` with the backend omitted. For a server use `backend: "openai"` and
`endpoint`. The HTTP API also accepts `backend: "native"` for files.

Save keys in GTK. The profile stores server settings in a separate AES-GCM
encrypted file and key with owner-only access. Changing the server address
clears its key. Public responses omit keys. Requests refuse redirects and
use normal TLS validation. Saving a server makes no network request.

**Chat** pins the originating tab and sends earlier turns to the selected model.
**Include page text** starts unchecked. Enabling it includes a bounded snapshot
without form values. **Cancel request** stops work. Closing the tab discards
its conversation and any late reply. For concurrent work, cancel the active
request before trying to load or unload. Nessie extraction requires a local GGUF.

The headless CEF process exposes the same text endpoints. The development
stub has no inference handlers. `ai-catalog` and `ai-fitness` use the bundled
model metadata. A catalog entry describes the model, while this runtime
accepts text only.

## Windows remote inference

Windows Settings / Local AI can save, edit, remove, refresh models, test and use
named OpenAI-compatible endpoints, including Ollama `/v1`. The address bar's
Settings menu opens this native window; it also provides a prompt, answer and
optional current-page-text checkbox. API keys and endpoint configuration are
stored together in a per-profile, current-user DPAPI-encrypted file. Public
HTTP/MCP responses never return keys. Direct MCP accepts endpoint metadata;
set API keys through native settings or authenticated HTTP, not model prompts.

Use `http://127.0.0.1:11434/v1` only for a server on that Windows computer.
On a tablet use the server computer's reachable LAN address. Saving does not
connect. Refresh/Test/Use explicitly connect. HTTPS certificates are validated,
cross-origin redirects are refused, and Windows credentials are never sent.

Windows supports text/page-context requests and non-streaming OpenAI chat.
Its remote browser-agent tool loop, server capability probes and automatic
health polling are not implemented; requesting `agent: true` fails explicitly.
Use `ai-endpoint-health {refresh:true}` for a fresh probe. Cached health expires
after 90 seconds. Mobile's existing OpenAI agent and endpoint controls continue
to work. No backend automatically switches to a different model, server or
cloud service after failure. Select a LAN endpoint when a device is too small.

## Build

`KELPIE_LOCAL_LLM` is enabled for Linux Chromium and defaults on for Windows, Android and iOS. llama.cpp is pinned
to commit `8345f333951c661d166b00e6f9362e553768f292`. The CPU runtime is linked
statically; no separate inference executable is installed. GPU/NPU acceleration
is not enabled in this baseline. Tests can run a real GGUF using
`test_local_inference <path>`; the default test needs no downloaded weights.

## Windows tab conversations

The Local AI dialog initially includes page context and pins it to the active tab
when opened. Its result area shows the tab's conversation. Every request sends
all earlier user and assistant turns; navigating, switching tabs and reopening
the dialog preserve them. Closing the tab clears the conversation and discards
late replies. Conversations stay in memory and do not survive app restart.
Page context includes the current URL, title, readable text and visible image,
ARIA and SVG accessible names; failed reads surface an error before inference.
Native `CONTEXT_TOO_LONG` errors remain explicit when full history plus the reply
budget exceeds the loaded model context window.
