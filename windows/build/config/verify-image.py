#!/usr/bin/env python3
"""Verify an image as the registry stores it: download every blob of <image> and compare its
sha256 and size with the manifest. Exit 0 when all match, 1 otherwise.

    verify-image.py <dockerconfigjson> <registry>/<repository>:<tag>     (or ...@sha256:<digest>)

install.sh runs it after a push, before any tag that importing clusters use points at the image.
A registry can accept an upload and still store it damaged; without this check the first sign is
a failed pull on another cluster ("invalid deflate data"). Only the Python standard library.
"""
import base64
import hashlib
import json
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

MANIFEST_TYPES = ("application/vnd.docker.distribution.manifest.v2+json, "
                  "application/vnd.oci.image.manifest.v1+json")


def fail(msg):
    print(f"verify: FAILED: {msg}", flush=True)
    sys.exit(1)


class DropAuthOnRedirect(urllib.request.HTTPRedirectHandler):
    """Registries redirect blob downloads to object storage; our credentials must not follow."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        new = super().redirect_request(req, fp, code, msg, headers, newurl)
        if new is not None and urllib.parse.urlsplit(newurl).netloc != urllib.parse.urlsplit(req.full_url).netloc:
            new.headers = {k: v for k, v in new.headers.items() if k.lower() != "authorization"}
            new.unredirected_hdrs = {k: v for k, v in new.unredirected_hdrs.items() if k.lower() != "authorization"}
        return new


OPENER = urllib.request.build_opener(DropAuthOnRedirect)


def basic_auth(config_path, host, repo):
    """The credentials for host/repo: the longest matching key in the dockerconfigjson."""
    with open(config_path) as f:
        auths = json.load(f).get("auths", {})
    want = f"{host}/{repo}"
    best = None
    for key, entry in auths.items():
        k = re.sub(r"^https?://", "", key).rstrip("/")
        if (want == k or want.startswith(k + "/")) and (best is None or len(k) > len(best[0])):
            best = (k, entry)
    if best is None:
        return None
    entry = best[1]
    if entry.get("auth"):
        return entry["auth"]
    if entry.get("username"):
        return base64.b64encode(f"{entry['username']}:{entry.get('password', '')}".encode()).decode()
    return None


class Registry:
    def __init__(self, host, repo, basic):
        self.host, self.repo, self.basic, self.header = host, repo, basic, None

    def _token(self, challenge):
        fields = dict(re.findall(r'(\w+)="([^"]*)"', challenge))
        if "realm" not in fields:
            fail(f"cannot authenticate to {self.host}: {challenge}")
        query = {"scope": f"repository:{self.repo}:pull"}
        if fields.get("service"):
            query["service"] = fields["service"]
        req = urllib.request.Request(fields["realm"] + "?" + urllib.parse.urlencode(query))
        if self.basic:
            req.add_header("Authorization", "Basic " + self.basic)
        with OPENER.open(req, timeout=60) as r:
            body = json.load(r)
        return body.get("token") or body.get("access_token")

    def open(self, path, accept=None):
        url = f"https://{self.host}/v2/{self.repo}/{path}"
        for attempt in (1, 2):
            req = urllib.request.Request(url)
            if accept:
                req.add_header("Accept", accept)
            if self.header:
                req.add_unredirected_header("Authorization", self.header)
            try:
                return OPENER.open(req, timeout=300)
            except urllib.error.HTTPError as e:
                if e.code != 401 or attempt == 2:
                    raise
                challenge = e.headers.get("WWW-Authenticate", "")
                if challenge.lower().startswith("bearer"):
                    self.header = "Bearer " + self._token(challenge)
                elif self.basic:
                    self.header = "Basic " + self.basic
                else:
                    raise


def main():
    if len(sys.argv) != 3:
        fail("usage: verify-image.py <dockerconfigjson> <registry>/<repository>:<tag>")
    config_path, ref = sys.argv[1], re.sub(r"^docker://", "", sys.argv[2])
    if "@" in ref:
        name, _, tag = ref.partition("@")
    else:
        name, _, tag = ref.rpartition(":")
    if not name or "/" in tag:
        fail(f"{ref}: expected <registry>/<repository>:<tag> or <registry>/<repository>@<digest>")
    host, _, repo = name.partition("/")
    reg = Registry(host, repo, basic_auth(config_path, host, repo))

    try:
        with reg.open(f"manifests/{tag}", MANIFEST_TYPES) as r:
            manifest = json.load(r)
    except (urllib.error.URLError, OSError, ValueError) as e:
        fail(f"cannot read the manifest of {ref}: {e}")
    blobs = [manifest.get("config")] + list(manifest.get("layers") or [])
    blobs = [b for b in blobs if b]
    if not manifest.get("layers"):
        fail(f"{ref}: not a single-image manifest ({manifest.get('mediaType')})")

    total = 0
    for blob in blobs:
        digest, size = blob["digest"], blob.get("size")
        algo, _, want = digest.partition(":")
        if algo != "sha256":
            fail(f"{ref}: unsupported digest {digest}")
        h, n = hashlib.sha256(), 0
        try:
            with reg.open(f"blobs/{digest}") as r:
                while True:
                    chunk = r.read(4 << 20)
                    if not chunk:
                        break
                    h.update(chunk)
                    n += len(chunk)
        except (urllib.error.URLError, OSError) as e:
            fail(f"{ref}: download of {digest} stopped after {n} bytes: {e}")
        if h.hexdigest() != want:
            fail(f"{ref}: the registry's copy of {digest} is damaged "
                 f"(its sha256 is {h.hexdigest()}, {n} bytes)")
        if size is not None and n != size:
            fail(f"{ref}: {digest} is {n} bytes, the manifest says {size}")
        total += n
    print(f"verify: {ref}: {len(blobs)} blobs, {total / (1 << 30):.1f} GiB, sha256 matches", flush=True)


if __name__ == "__main__":
    main()
