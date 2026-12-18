"""Fails if any model LiteLLM serves has no price.

A dollar budget is only as good as the price behind it: a model LiteLLM cannot price is free as far as the USD 200
is concerned. Run after every config change and before handing out keys.

Usage: LITELLM_URL=... LITELLM_MASTER_KEY=... python3 check-pricing.py
Reads GET /model/info (LiteLLM proxy API) and checks, per mode, that the fields LiteLLM uses for cost are set.
"""
import json
import os
import sys
import urllib.request

# Which price fields count for each mode. LiteLLM's model cost map uses these names.
PRICE_FIELDS = {
    "chat": ["input_cost_per_token", "output_cost_per_token"],
    "responses": ["input_cost_per_token", "output_cost_per_token"],
    "completion": ["input_cost_per_token", "output_cost_per_token"],
    "embedding": ["input_cost_per_token"],
    # The image itself must be priced, not only the prompt: per image, per image token or per pixel.
    "image_generation": ["output_cost_per_image", "output_cost_per_image_token", "input_cost_per_pixel"],
    "rerank": ["input_cost_per_query"],
}


def main() -> int:
    url = os.environ["LITELLM_URL"].rstrip("/") + "/model/info"
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {os.environ['LITELLM_MASTER_KEY']}"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        data = json.load(resp)["data"]

    failures = []
    for entry in data:
        name = entry.get("model_name")
        info = entry.get("model_info") or {}
        mode = info.get("mode") or "chat"
        fields = PRICE_FIELDS.get(mode, PRICE_FIELDS["chat"])
        prices = {f: info.get(f) for f in fields}
        # Chat-like modes need every field; image and rerank need any one of the alternatives.
        ok = all(prices.values()) if mode in ("chat", "responses", "completion", "embedding") else any(prices.values())
        status = "ok" if ok else "NO PRICE"
        print(f"{status:9} {name:32} {mode:17} {json.dumps(prices)}")
        if not ok:
            failures.append(name)

    if failures:
        print(f"\n{len(failures)} model(s) have no price: {', '.join(failures)}")
        print("Set input_cost_per_token / output_cost_per_token (or the image / rerank fields) in litellm/config.yaml.")
        return 1
    print("\nEvery model has a price.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
