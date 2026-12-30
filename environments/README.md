# Target environments

The swarm can work on any machine it can reach. To point it at one, register
the environment's **login manner** here, then let the agents do the work.

## Registering an environment

1. Copy `TEMPLATE.md` to `<name>.md` — or to `private/<name>.md` when the
   definition names sensitive hosts, bastions, or key paths (`private/` is
   gitignored).
2. Fill in the access manner: the kind, the **command wrapper** with a `CMD`
   placeholder, an optional file-transfer command, and login notes.
3. Fill in where components live on the target, and the constraints.
4. Validate: run a harmless command through the wrapper (for example
   `uname -a`) and record the result in the environment file.
5. Use it:

   ```text
   /troubleshoot <symptom> on <name>
   ```

   You can also pass login details inline to `/troubleshoot` or `/target` —
   swarm-lead writes the environment file for you (asking approval first).

## Access kinds and example wrappers

| Kind | Example wrapper (replace `CMD`) |
| --- | --- |
| local | `bash -lc 'CMD'` |
| ssh | `ssh -o BatchMode=yes -i ~/.ssh/prod_ed25519 deploy@10.0.0.5 'CMD'` |
| docker | `docker exec <container> sh -c 'CMD'` |
| kubernetes | `kubectl --kubeconfig <kubeconfig-path> --context <context> -n <namespace> exec deploy/<name> -- sh -c 'CMD'` |
| compose | `docker compose exec <service> sh -c 'CMD'` |

## Kubernetes targets

Point the swarm at a cluster by giving `/target` a kubeconfig path (or by
registering the environment file yourself):

```text
/target prod-k8s kubernetes kubeconfig ~/.kube/prod.yaml context prod namespace payments exec deploy/payments-api
```

Record in the environment file:

- `kubeconfig` — absolute path, referenced and never copied. Kubeconfigs
  embed client certificates, so they are key material; environment files
  naming them belong in `environments/private/` (gitignored).
- `context` and `namespace` — so every command lands on the right cluster
  and tenant, even when the kubeconfig holds many.
- Read-only inspection is preferred over exec: `get pods,events`,
  `describe`, `logs`, `top pods`, and `get events --sort-by=.lastTimestamp`
  all run through the wrapper without touching a container.

The swarm treats the cluster as read-only: `get`, `describe`, `logs`, and
`top` are free; anything mutating (`apply`, `create`, `patch`, `scale`,
`rollout`, `delete`) flows only through the approval checkpoint.

## Rules the swarm enforces

- All work on the target goes through the environment's command wrapper;
  nothing is assumed to be local.
- Every target is read-only to the swarm. Applying a fix to a target requires
  explicit user approval.
- Access failures stop the phase: agents never improvise alternate access or
  escalate privileges.
- Secrets are referenced, never stored: key paths, ssh-agent identities, env
  var names — never key material. Keep such definitions in `private/`.
