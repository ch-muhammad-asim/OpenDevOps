import os
from flask import Flask, jsonify, request

app = Flask(__name__)


@app.get("/health")
def health():
    return jsonify({"service": "python-app", "status": "ok"})


@app.get("/")
def index():
    item = request.args.get("item", "default")
    safe_item = "".join(ch for ch in item if ch.isalnum() or ch in ("-", "_")) or "default"
    return jsonify({"service": "python-app", "item": safe_item})


if __name__ == "__main__":
    port = int(os.environ.get("PORT", "5000"))
    app.run(host="0.0.0.0", port=port)
