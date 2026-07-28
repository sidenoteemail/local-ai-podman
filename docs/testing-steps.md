# Testing Steps

## Structured Output Check

Test the actual completion endpoint, because `/v1/models` won't tell you (capabilities aren't advertised there). There are two levels of "structured output," and they matter differently for your setup, so test both.

- **Level 1** — JSON mode (`json_object`). The weaker guarantee: valid JSON, but no enforced shape.

    ```bash
    BASE=https://your-endpoint/v1
    KEY=your-key

    curl -s $BASE/chat/completions \
    -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" \
    -d '{
        "model": "gpt-4o",
        "messages": [{"role":"user","content":"List three colors as a JSON object with a colors array."}],
        "response_format": {"type": "json_object"}
    }' | jq '.choices[0].message.content, .choices[0].finish_reason, .error'
    ```

- **Level 2** — Structured Outputs (`json_schema`, strict). This is the one that actually matters, because Graphiti's extraction uses the OpenAI SDK's schema-parse path under the hood — it hands the model a schema and expects conformance.

    ```bash
    curl -s $BASE/chat/completions \
    -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" \
    -d '{
        "model": "gpt-4o",
        "messages": [{"role":"user","content":"Extract entities from: The worker service uses Redis."}],
        "response_format": {
        "type": "json_schema",
        "json_schema": {
            "name": "extraction",
            "strict": true,
            "schema": {
            "type": "object",
            "properties": { "entities": {"type":"array","items":{"type":"string"}} },
            "required": ["entities"],
            "additionalProperties": false
            }
        }
        }
    }' | jq '.choices[0].message.content, .error'
    ```

How to read the results — three outcomes, and the middle one is the trap:

- **Honored:** HTTP 200 and `content` parses as JSON matching the shape you asked for. Pipe it through `jq .` a second time to confirm it actually parses. This is what you want.
- **Rejected:** an `.error` mentioning `response_format` or `json_schema` being unsupported. Clean failure — you know where you stand.
- **Silently ignored (the dangerous one):** HTTP 200, no error, but `content` comes back as prose or a markdown-fenced blob instead of clean JSON. The endpoint accepted the parameter and did nothing with it. This is worse than an error because it looks like success until Graphiti's parser chokes downstream.

### What each result means for your plan:

If **Level 2** works, Graphiti's extraction will be reliable — this is the good case and most real OpenAI-compatible providers support it now.

If only **Level 1** works (json_object but not `json_schema`), you're not stuck. This is exactly what Graphiti's `LLM_PROVIDER=openai_generic` path is for — the generic client does prompt-based JSON extraction with manual parsing rather than relying on schema-strict mode. Set that and it'll cope with a json_object-only endpoint, just with slightly less bulletproof parsing.

If neither works, extraction will be flaky — the model returns prose, Graphiti fails to build nodes, and you get the "Episodic nodes but no Entity nodes" symptom from the verification checklist. At that point you'd either pick a better model on that endpoint or reconsider the provider.

This is essentially test 1.4 from the interface checklist (the "extraction canary"), now aimed at your remote endpoint instead of local Ollama — same diagnostic, and it's the single most predictive check for whether the knowledge-graph half will work. If you'd like, I can fold these two curl tests into the checklist file as an explicit "remote endpoint capability" section so it lives alongside the rest.