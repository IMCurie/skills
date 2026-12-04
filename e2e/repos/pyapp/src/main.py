import http.server, pathlib, sys
ver = (pathlib.Path(__file__).parent / "VERSION")
print(f"pyapp starting, version={ver.read_text().strip() if ver.exists() else 'image'}", flush=True)
http.server.HTTPServer(("", 8081), http.server.SimpleHTTPRequestHandler).serve_forever()
