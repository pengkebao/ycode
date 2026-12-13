#!/usr/bin/env python3
"""Generate src/ai/catalog.json from pi-ai's model catalog (pi 1.9.1).
Chat models on the four wire protocols rpi implements, from providers that
authenticate via a plain API-key env var (matches pi env-api-keys.js).

Also emits a top-level "special" list (pi 1.9.1 codemode `models.*` support):
classifier and image models on reachable wire protocols, so the codemode
sandbox can run `models.classify()` / `models.generateImages()`.
  typesafe-system-one        classifier (baseten/openrouter/typesafe/github-copilot/...)
  openai-decisions           classifier (openai/github-copilot)
  openrouter-images          image (POST /images, b64_json)
  openrouter-chat-images     image (POST /chat/completions, modalities)
Skipped: cloudflare-* (placeholder baseUrls), pi-image/pi-decision (radius),
llama-cpp-classify (needs llama-server /tokenize//apply-template//completion).

Excluded pi 1.9.1 providers and why:
  amazon-bedrock      AWS credential chain (no single env key)
  google-vertex       google-vertex wire + ADC credentials
  github-copilot      INCLUDED (COPILOT_GITHUB_TOKEN env, concrete base URLs)
  openai-codex        openai-codex-responses wire (OAuth device flow)
  google-ai-ultra     google-interactions wire
  azure               no baseUrl in catalog (per-tenant endpoint, user-supplied)
  typesafe            typesafe-system-one wire (no chat model on the 4 APIs)
  radius              pi-messages wire only
  cloudflare-*        baseUrl contains {CLOUDFLARE_ACCOUNT_ID}/{GATEWAY_ID}
                      placeholders rpi does not interpolate
"""
import json, glob, os, sys

PI_DATA = os.path.expanduser(
    "~/.pi/agent/install/releases/1.9.1/node_modules/@earendil-works/pi-ai/dist/providers/data")
OUT = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "src/ai/catalog.json")

APIS = {"openai-completions", "anthropic-messages", "openai-responses", "google-generative-ai"}
# Non-chat model types for the codemode `models.*` API (pi 1.9.1).
SPECIAL_APIS = {
    "typesafe-system-one",
    "openai-decisions",
    "openrouter-images",
    "openrouter-chat-images",
}
# pi env-api-keys.js: some providers accept several vars; the catalog stores
# the FIRST (primary) one — rpi resolves a single env var per provider.
ENV = {
    "openai": "OPENAI_API_KEY",
    "anthropic": "ANTHROPIC_API_KEY",
    "google": "GEMINI_API_KEY",
    "xai": "XAI_API_KEY",
    "deepseek": "DEEPSEEK_API_KEY",
    "moonshotai": "MOONSHOT_API_KEY",
    "moonshotai-cn": "MOONSHOT_API_KEY",
    "zai": "ZAI_API_KEY",
    "zai-coding-cn": "ZAI_CODING_CN_API_KEY",
    "kimi-coding": "KIMI_API_KEY",
    "minimax": "MINIMAX_API_KEY",
    "minimax-cn": "MINIMAX_CN_API_KEY",
    "mistral": "MISTRAL_API_KEY",
    "groq": "GROQ_API_KEY",
    "together": "TOGETHER_API_KEY",
    "fireworks": "FIREWORKS_API_KEY",
    "openrouter": "OPENROUTER_API_KEY",
    "cerebras": "CEREBRAS_API_KEY",
    "nvidia": "NVIDIA_API_KEY",
    "baseten": "BASETEN_API_KEY",
    "ant-ling": "ANT_LING_API_KEY",
    "meta": "META_API_KEY",
    "xiaomi": "XIAOMI_API_KEY",
    "huggingface": "HF_TOKEN",
    # pi 1.9.1 additions
    "github-copilot": "COPILOT_GITHUB_TOKEN",
    "qwen-token-plan": "QWEN_TOKEN_PLAN_TEAM_API_KEY",
    "qwen-token-plan-cn": "QWEN_TOKEN_PLAN_TEAM_CN_API_KEY",
    "qwen-token-plan-individual": "QWEN_TOKEN_PLAN_INDIVIDUAL_API_KEY",
    "qwen-token-plan-individual-cn": "QWEN_TOKEN_PLAN_INDIVIDUAL_CN_API_KEY",
    "opencode": "OPENCODE_API_KEY",
    "opencode-go": "OPENCODE_API_KEY",
    "vercel-ai-gateway": "AI_GATEWAY_API_KEY",
    "typesafe": "TYPESAFE_API_KEY",
    "xiaomi-token-plan-cn": "XIAOMI_TOKEN_PLAN_CN_API_KEY",
    "xiaomi-token-plan-ams": "XIAOMI_TOKEN_PLAN_AMS_API_KEY",
    "xiaomi-token-plan-sgp": "XIAOMI_TOKEN_PLAN_SGP_API_KEY",
}
LEVELS = ["off", "low", "medium", "high", "xhigh", "max"]

providers = {}
for f in sorted(glob.glob(PI_DATA + "/*.json")):
    pid = os.path.basename(f)[:-5]
    if pid not in ENV:
        continue
    try:
        d = json.load(open(f))
    except Exception:
        continue
    models = []
    specials = []
    seen = set()
    for api, group in d.items():
        if api not in APIS and api not in SPECIAL_APIS:
            continue
        if not isinstance(group, dict):
            continue
        for key, m in sorted(group.items()):
            if not isinstance(m, dict):
                continue
            if api in APIS:
                if not key.startswith("chat:"):
                    continue
            else:
                mtype = m.get("type")
                if mtype not in ("classifier", "image"):
                    continue
            mid = m.get("id")
            # A model id can be both chat and classifier (openai gpt-6-luna):
            # dedupe per (provider, id, type), not per id.
            mtype = "chat" if api in APIS else m.get("type")
            if not mid or (pid, mid, mtype) in seen:
                continue
            base = m.get("baseUrl", "")
            if not base:
                continue  # azure-style: endpoint is user-supplied
            if "{" in base or "}" in base:
                continue  # cloudflare placeholders rpi does not interpolate
            seen.add((pid, mid, mtype))
            cost = m.get("cost") or {}
            compat = m.get("compat") or {}
            tmap = m.get("thinkingLevelMap") or {}
            filtered_map = {}
            for lv in LEVELS:
                v = tmap.get(lv)
                # pi: value null = level unsupported; absent = pass through.
                # Keep only meaningful remappings (string values).
                if isinstance(v, str) and v != lv:
                    filtered_map[lv] = v
            if api in SPECIAL_APIS:
                entry = {
                    "type": m["type"],
                    "id": mid,
                    "name": m.get("name", mid),
                    "api": m.get("api", api),
                    "baseUrl": base,
                    "input": m.get("input") or ["text"],
                    "output": m.get("output") or [],
                }
                if cost.get("input") is not None: entry["ci"] = cost["input"]
                if cost.get("output") is not None: entry["co"] = cost["output"]
                if cost.get("cacheRead") is not None: entry["cr"] = cost["cacheRead"]
                if cost.get("cacheWrite") is not None: entry["cw"] = cost["cacheWrite"]
                if cost.get("imageOutput") is not None: entry["io"] = cost["imageOutput"]
                if m.get("contextWindow"): entry["ctx"] = m["contextWindow"]
                cm = m.get("compat") or {}
                if cm.get("imageInput"): entry["imageInput"] = cm["imageInput"]
                if "sendImageOptInHeader" in cm: entry["optIn"] = bool(cm["sendImageOptInHeader"])
                specials.append(entry)
                continue
            entry = {
                "id": mid,
                "name": m.get("name", mid),
                "api": m.get("api", api),
                "baseUrl": base,
                "reasoning": bool(m.get("reasoning", False)),
                "ctx": m.get("contextWindow", 128000),
                "max": m.get("maxTokens", 16384),
                "images": "image" in (m.get("input") or []),
            }
            if cost.get("input") is not None: entry["ci"] = cost["input"]
            if cost.get("output") is not None: entry["co"] = cost["output"]
            if cost.get("cacheRead") is not None: entry["cr"] = cost["cacheRead"]
            if cost.get("cacheWrite") is not None: entry["cw"] = cost["cacheWrite"]
            # pi-ai promptCache: {short, long} cache-entry TTLs in seconds.
            # Drives cache warming (re-send the prompt with a 1-token cap
            # before the entry expires). Only ~34 models (mainly Anthropic)
            # have this; absent for the rest.
            pc = m.get("promptCache")
            if isinstance(pc, dict):
                entry["pc"] = {k: pc[k] for k in ("short", "long") if pc.get(k) is not None}
            tf = compat.get("thinkingFormat")
            if tf: entry["tf"] = tf
            if filtered_map: entry["map"] = filtered_map
            models.append(entry)
    if not models and not specials:
        continue
    base = (models or specials)[0].get("baseUrl", "")
    name = {"openai": "OpenAI", "anthropic": "Anthropic", "google": "Google",
            "xai": "xAI", "zai": "Z.ai", "zai-coding-cn": "Z.ai Coding CN",
            "deepseek": "DeepSeek", "moonshotai": "Moonshot AI",
            "moonshotai-cn": "Moonshot AI CN", "kimi-coding": "Kimi Coding",
            "minimax": "MiniMax", "minimax-cn": "MiniMax CN",
            "mistral": "Mistral", "groq": "Groq", "together": "Together",
            "fireworks": "Fireworks", "openrouter": "OpenRouter",
            "cerebras": "Cerebras", "nvidia": "NVIDIA", "baseten": "Baseten",
            "ant-ling": "AntLing", "meta": "Meta", "xiaomi": "Xiaomi",
            "huggingface": "HuggingFace",
            # pi 1.9.1 additions
            "github-copilot": "GitHub Copilot",
            "qwen-token-plan": "Qwen Token Plan",
            "qwen-token-plan-cn": "Qwen Token Plan CN",
            "qwen-token-plan-individual": "Qwen Token Plan Individual",
            "qwen-token-plan-individual-cn": "Qwen Token Plan Individual CN",
            "opencode": "OpenCode", "opencode-go": "OpenCode Go",
            "typesafe": "TypeSafe",
            "vercel-ai-gateway": "Vercel AI Gateway",
            "xiaomi-token-plan-cn": "Xiaomi Token Plan CN",
            "xiaomi-token-plan-ams": "Xiaomi Token Plan AMS",
            "xiaomi-token-plan-sgp": "Xiaomi Token Plan SGP"}.get(pid, pid)
    prov = {
        "id": pid, "name": name, "env": ENV[pid],
        "baseUrl": base,
        "defaultModel": models[0]["id"] if models else (specials[0]["id"] if specials else ""),
        "models": models,
    }
    if specials:
        prov["special"] = specials
    providers[pid] = prov

out = {"providers": sorted(providers.values(), key=lambda p: p["id"])}
total = sum(len(p["models"]) for p in out["providers"])
with open(OUT, "w") as f:
    json.dump(out, f, ensure_ascii=False, separators=(",", ":"))
spec = sum(len(p.get("special", [])) for p in out["providers"])
print(f"providers={len(out['providers'])} models={total} special={spec} bytes={os.path.getsize(OUT)}")
