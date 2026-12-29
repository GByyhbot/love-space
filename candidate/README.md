# Eight-route candidate

These files have no deployment hook. The Compose project has only internal networks and no published ports. Keep the current guard and deployment unchanged. Never put credentials or databases inside a checkout.

## Build

From a clean core checkout run `python candidate/build.py /path/to/contracts /new/output`. The manifest records both commits. Build the Python image from extracted python.tar with its Dockerfile and the Go image with Dockerfile.go against the bundle directory. Use immutable image IDs from the same build. Neither build publishes. Verify the manifest before staging. The Python image must include the topic initialization fix.

## Isolated rehearsal

In a fresh directory outside Git copy compose.yaml and switch.sh, create guard, gate, audit, private, bin and data. Give the application UID 1000 GID 1001 access to the synthetic data. Install probe.py in bin. Supply PY_IMAGE, GO_IMAGE and GUARD_IMAGE via Compose and a private env file named env with DATA_DIR=/data, RUN_WORKER=false, proxy rules and synthetic credentials. Start Python before Go so migrations finish. Use an empty gate directory and private writable audit directory. Only Nginx writes audit/routes.log. Limit access to the operator and probe client and rotate the file with Nginx reopen outside a switch.

Run `python candidate/render.py NEW_FILE` with the existing GUARD_* variable names using synthetic peers and unique test tokens. The output contains secrets. Stage it as guard/nginx.conf, readable by the guard master. Check nginx -t before use. The peer and Host allowlist must match the isolated topology. Configure private/probe.json with public and lan Host values and the session of a dedicated synthetic user. Never expose /audit or /gate. The probe uses the internal client address configured in compose.yaml.

## Operations inside the rehearsal

Run `sh switch.sh py` for immediate marker removal and authenticated verification. A failed Python check still leaves the marker off. Run `sh switch.sh go` to test through a nonce-specific preview before enabling. Kernel flock requires a local filesystem. Wait for an active operation or terminate its shell and retry py. Never delete the lock inode. Failed enable closes the gate and records cooldown. After interruption always run py before retrying. Keep the fallback healthy. A 200 only counts when the private audit log confirms the expected single upstream on both networks.

Only by-ids and duplicates permit buffered POST retry. Recheck that both remain read-only before any change. Other mutations stay on Python. A backend HTTP error or partial response is not replayed. GET /api/me uses one-second upstream send and read inactivity limits for Flutter’s three-second bootstrap receive budget. The other seven routes retain five seconds. Both attempts use the same limits. Test the backup under lock contention and with network delay. These limits do not guarantee an end-to-end deadline. Monitor storage for buffered bodies, gateway errors and request latency. Stop Go before restoring a database.
