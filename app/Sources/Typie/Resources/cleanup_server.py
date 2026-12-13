#!/usr/bin/env python3
"""Standalone cleanup server for Typie.

Loads a fine-tuned T5-small model and serves /format via localhost HTTP.
Started as a subprocess by CleanupModelManager when the user enables
the cleanup model toggle.
"""
import json
import os
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

# Make cleanup-model dir importable for normalize/train_all
# MODEL_DIR points to downloaded model dir in App Support
# Falls back to bundle/cleanup-model/ during development
_model_dir = Path(os.environ.get("MODEL_DIR", Path(__file__).resolve().parent / "cleanup-model"))
sys.path.insert(0, str(_model_dir))

import torch
from transformers import AutoModelForSeq2SeqLM, AutoTokenizer

import normalize
import train_all

MODEL = _model_dir
QUANT = os.environ.get("QUANT", "int8")
PORT = int(os.environ.get("PORT", "8765"))

print(f"Loading cleanup model from {MODEL} ({QUANT})...", flush=True)
tokenizer = AutoTokenizer.from_pretrained(str(MODEL))
if QUANT == "none":
    model = AutoModelForSeq2SeqLM.from_pretrained(str(MODEL))
    device = "mps" if torch.backends.mps.is_available() else "cpu"
    model.to(device).eval()
else:
    from transformers import QuantoConfig
    model = AutoModelForSeq2SeqLM.from_pretrained(
        str(MODEL), quantization_config=QuantoConfig(weights=QUANT),
    ).to("cpu").eval()
    device = "cpu"

ALL_MODEL = "<nl>" in tokenizer.get_vocab()
print(f"Ready on {device} (all_model={ALL_MODEL}, quant={QUANT})", flush=True)


def fmt(text):
    if ALL_MODEL:
        words = text.split()
        chunks = [" ".join(words[i:i + 100]) for i in range(0, len(words), 100)]
        return "\n".join(
            train_all.generate(
                model, tokenizer, chunk, device, beams=1, newline_token=True,
            )
            for chunk in chunks
        ), 0

    text = normalize.sanitize(text)
    output = []
    for chunk in normalize.chunks(text, 120):
        inputs = tokenizer(chunk, return_tensors="pt", truncation=True, max_length=256).to(device)
        with torch.no_grad():
            ids = model.generate(**inputs, max_new_tokens=256, num_beams=4)
        result = tokenizer.decode(ids[0], skip_special_tokens=True)
        if not normalize.same_words(chunk, result):
            result = chunk
        output.append(result)
    return normalize.paragraphs(" ".join(output)), 0


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        # health check for CleanupModelManager.startCleanupServer()
        if self.path in ("/", "/health"):
            self._json({"status": "ok"})
        else:
            self.send_error(404)

    def do_POST(self):
        if self.path != "/format":
            self.send_error(404)
            return
        n = int(self.headers.get("Content-Length", 0))
        data = json.loads(self.rfile.read(n) or b"{}")
        text = (data.get("text") or "").strip()
        if not text:
            self._json({"error": "no text"})
            return
        try:
            result, fallbacks = fmt(text)
            self._json({"result": result, "fallbacks": fallbacks})
        except Exception as e:
            self._json({"error": str(e)})

    def _json(self, obj):
        body = json.dumps(obj).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass  # silent


if __name__ == "__main__":
    print(f"http://localhost:{PORT}", flush=True)
    HTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
