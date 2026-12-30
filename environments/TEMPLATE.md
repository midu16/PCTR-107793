# Environment: <name>

## Access manner

- Kind: <local | ssh | docker | kubernetes | compose>
- Command wrapper (replace CMD): <one wrapper that reaches the target — see the examples below>
- Hardening: bound commands (`timeout 30 <wrapper> 'CMD' | head -c 1048576`); destructive commands flow only through the approval checkpoint (docs/playbook.md)
- File transfer (optional): <how to copy files to/from the target>
- Login notes: <auth manner: key path, ssh-agent identity, bastion/jump host,
  SSO, sudo rules, timeouts>

Example wrappers by kind:

- local: `bash -lc 'CMD'`
- ssh: `ssh -o BatchMode=yes -i <key-path> <user>@<host> 'CMD'`
- docker: `docker exec <container> sh -c 'CMD'`
- kubernetes: `kubectl --kubeconfig <kubeconfig-path> --context <context> -n <namespace> exec deploy/<name> -- sh -c 'CMD'`
- compose: `docker compose exec <service> sh -c 'CMD'`

### Kubernetes (fill in when kind is kubernetes)

- Kubeconfig: <absolute path — referenced, never copied; kubeconfigs embed
  client certificates, so environment files naming them belong in
  environments/private/>
- Context: <context inside the kubeconfig, or "current">
- Namespace: <namespace>
- Read-only inspection (preferred before exec):
  `kubectl --kubeconfig <path> --context <ctx> -n <ns> <args>` —
  `get pods,events -o wide`, `describe <resource>`, `logs <pod>`,
  `top pods`, `get events --sort-by=.lastTimestamp`

## Where things live

- Root on target: </srv/app>
- Components of interest:
  - <path or service, one per line>

## Constraints

- Read-only: <yes/no — the swarm treats every target as read-only regardless>
- Forbidden: <operations never to run on this environment>
- Timeouts / connectivity notes: <known slowness, bastion hours, rate limits>

## Verified

- <date> - <who> - <harmless command run through the wrapper and its output>
