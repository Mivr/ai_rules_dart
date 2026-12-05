# Dedicated CI cache (CI-16)

NativeLink, cache only (CAS + AC, no execution), instance name `aird`, port 47093, 100 GB CAS cap, 1 GB AC cap.
`install_cache.sh <bind ip>` runs it as container `aird-ci-cache`: `--restart unless-stopped`, 4 CPUs, 8 GB memory
(no swap), runs as the host user, `--cap-drop ALL`, published only on `<bind ip>:47093`. Unauthenticated, plain http: reachable from the LAN
by anyone who can reach the host; runner containers are firewalled to this one port.

Pinned image (not downloaded here: the NativeLink build the referee already runs on both Xeons, built by the control pipeline):

| image | id (sha256 of the image config) |
|---|---|
| `referee-nl:54e6ab32c0de5724` | `sha256:54d8856f661afa1a2e105b5c4bc9f8852b0d8b5cb26bf5d84e4ce12babdb6405` |

`install_cache.sh` refuses an image with another id. Client flags are written by `.github/scripts/ci_remote_cache.sh`.
Not supported by this build: `--remote_cache_compression`. Keyspace per runner image: `--remote_default_exec_properties=aird_image=<id>`.
