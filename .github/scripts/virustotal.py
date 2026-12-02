"""Sends packages to VirusTotal and writes what its engines found into release notes.

    VT_API_KEY=… python3 .github/scripts/virustotal.py NOTES FILE...

Each file is uploaded, its analysis is awaited, and NOTES (the Markdown body of the
release) gets a VirusTotal section, which replaces the one of an earlier scan. The exit
status is 1 when an engine flags a file as malicious or suspicious, after NOTES is
written. The free API allows four requests a minute, hence the slow polling.
VT_API_URL and VT_POLL_SECONDS are for the test with a local server.
"""
import json
import os
import sys
import time
import urllib.error
import urllib.request
import uuid
from datetime import datetime, timezone
from hashlib import sha256
from pathlib import Path

API = os.environ.get("VT_API_URL", "https://www.virustotal.com/api/v3")
KEY = os.environ["VT_API_KEY"]
POLL = float(os.environ.get("VT_POLL_SECONDS", "30"))
START, END = "<!-- virustotal:start -->", "<!-- virustotal:end -->"


def call(url, data=None, headers=None):
    """One request, waiting out the rate limit (HTTP 429) a few times."""
    for attempt in range(5):
        request = urllib.request.Request(url, data=data, headers={"x-apikey": KEY, **(headers or {})})
        try:
            with urllib.request.urlopen(request, timeout=120) as response:
                return json.load(response)
        except urllib.error.HTTPError as error:
            if error.code != 429 or attempt == 4:
                raise SystemExit(f"VirusTotal answered {error.code} to {url}: {error.read().decode(errors='replace')[:300]}")
            time.sleep(60)
        except (urllib.error.URLError, OSError) as error:
            raise SystemExit(f"VirusTotal could not be reached ({url}): {error}")


def upload(path):
    """Sends a file and returns the id of its analysis."""
    boundary = uuid.uuid4().hex
    body = (f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="{path.name}"\r\n'
            "Content-Type: application/octet-stream\r\n\r\n").encode() + path.read_bytes() + f"\r\n--{boundary}--\r\n".encode()
    # Above 32 MB the API wants a one-time upload address.
    url = call(f"{API}/files/upload_url")["data"] if len(body) > 32_000_000 else f"{API}/files"
    return call(url, body, {"Content-Type": f"multipart/form-data; boundary={boundary}"})["data"]["id"]


def stats(analysis, deadline):
    while True:
        attributes = call(f"{API}/analyses/{analysis}")["data"]["attributes"]
        if attributes["status"] == "completed":
            return attributes["stats"]
        if time.monotonic() > deadline:
            raise SystemExit(f"VirusTotal did not finish analysis {analysis} in time.")
        time.sleep(POLL)


notes_path = Path(sys.argv[1])
files = [Path(name) for name in sys.argv[2:]]
pending = [(path, sha256(path.read_bytes()).hexdigest(), upload(path)) for path in files]
deadline = time.monotonic() + 20 * 60
rows, flagged = [], False
for path, digest, analysis in pending:
    found = stats(analysis, deadline)
    bad = found.get("malicious", 0) + found.get("suspicious", 0)
    # Engines that gave an answer; those that cannot read the file type or timed out do not count.
    engines = bad + found.get("undetected", 0) + found.get("harmless", 0)
    flagged |= bad > 0
    result = (f"**Flagged by {bad} of {engines} engines** ({found.get('malicious', 0)} malicious, "
              f"{found.get('suspicious', 0)} suspicious)") if bad else f"Clean: none of {engines} engines flags it"
    print(f"{path.name}: {result}")
    rows.append(f"| `{path.name}` | {result} | [Report](https://www.virustotal.com/gui/file/{digest}/detection) |")

scanned = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M UTC")
section = f"""{START}
### VirusTotal

Scanned on {scanned} by the antivirus engines of [VirusTotal](https://www.virustotal.com). A clean result means that none of them recognises the package as malware.

| Package | Result | |
| --- | --- | --- |
{chr(10).join(rows)}
{END}"""
notes = notes_path.read_text()
if START in notes and END in notes:
    notes = notes[:notes.index(START)] + section + notes[notes.index(END) + len(END):]
else:
    notes = notes.rstrip() + "\n\n" + section + "\n"
notes_path.write_text(notes)
sys.exit(1 if flagged else 0)
