# Woodpecker CI

[Woodpecker CI](https://woodpecker-ci.org/) — a self-hosted CI server and agents on the [upstream Helm chart](https://github.com/woodpecker-ci/helm) (`release.yaml`), served at <https://woodpecker.6j0.org>. Pipelines are `.woodpecker/*.yaml` files in the repos; the agents run them on the Kubernetes backend, one pod per step, in this namespace. GitLab (gitlab.com) is the forge on this cluster, where the template uses GitHub: users log in with GitLab OAuth, enable projects from the UI, and the server registers a webhook on each. Radicle was considered and deferred: Woodpecker supports it only through an experimental addon forge that needs a custom server image, `radicle-httpd`, and a webhook adapter. State lives in PostgreSQL (`db-cluster.yaml`, a CloudNativePG cluster from `apps/templates/cnpg-database`, cert-authenticated), pipeline logs included. The comparison that picked Woodpecker over GitHub Actions on self-hosted runners is `arguments/woodpecker_vs_github_actions_arc.argdown`.

Registered in `flux/flux-system/kustomization.yaml`, together with `cnpg-barman-plugin.yaml`, which the database backups need.

## First run

1. Register a GitLab application under the `6j0-org` group on gitlab.com (Group → Settings → Applications → Add new application) with Redirect URI `https://woodpecker.6j0.org/authorize`, **Confidential** checked, and the `api` scope. The Application ID goes in `values.yaml` (`WOODPECKER_GITLAB_CLIENT`, already set; it isn't secret), the Secret into `helm_secrets.yaml.decrypted`, and run `../../encrypt_secrets.sh` (on a running cluster: `sops helm_secrets.yaml`).
2. `values.yaml` sets `WOODPECKER_ADMIN` (GitLab usernames that administer the instance) and `WOODPECKER_ORGS` (GitLab groups whose members may log in). Change both before the first login if needed: registration is closed to everyone else, and the first user in is not made admin.
3. Database backups go to Wasabi with no setup: `db-cluster.yaml`'s ObjectStore writes under `cnpg/woodpecker-db/` in the `worclustershire-backup` bucket Longhorn already uses, with a copy of Longhorn's keys in `wasabi.secrets.yaml`.
4. Let Flux reconcile; the flux Kustomization `dependsOn` cert-manager, cnpg, and cnpg-barman-plugin, so ordering is handled. First boot also runs the schema migrations:

   ```shell
   kubectl -n woodpecker get cluster woodpecker-db   # wait for "Cluster in healthy state"
   kubectl -n woodpecker rollout status statefulset/woodpecker-server
   kubectl -n woodpecker rollout status statefulset/woodpecker-agent
   ```

5. Log in at <https://woodpecker.6j0.org>, open **Repositories → Add repository**, and enable a project. Woodpecker creates the webhook on GitLab; the next push carrying a `.woodpecker/*.yaml` file runs.

## How pipelines run

Each step of a workflow is a pod in this namespace, created by the agent (the chart's Role grants it pods, pods/log, PVCs, Services, and Secrets here and nothing elsewhere). The steps of one workflow share a workspace volume — a temporary PVC the agent creates for the run and deletes after it — so every run starts clean. Settings in `values.yaml` that shape those pods:

- `WOODPECKER_BACKEND_K8S_STORAGE_CLASS: longhorn-ephemeral` (`apps/longhorn/longhorn-ephemeral.sc.yaml`). Every other StorageClass on this cluster retains its volumes, so each run would leave a Released Longhorn volume behind; this one deletes the volume with the PVC and keeps a single replica.
- `WOODPECKER_BACKEND_K8S_STORAGE_RWX: false`. EBS can't provide ReadWriteMany, and EFS can but is slow for what workspaces hold (checkouts, `node_modules`, restored caches). Under ReadWriteOnce the volume is created in the AZ of a run's first step, and the scheduler keeps every later step in that AZ (Karpenter launches a node there if none has room), but not on the same node: a step on a different node waits tens of seconds for the volume to reattach, and parallel `depends_on` steps on different nodes run one at a time. Prefer few steps with several commands each, and parallelize with separate workflows (each `.woodpecker/*.yaml` gets its own volume). Don't point it at the `efs` StorageClass as it stands: it retains volumes, so every run would leave its workspace on EFS.
- On EKS, the per-run volumes use `gp3-dangerous` (the `eks` marker block), keeping them out of the DLM snapshot policy.
- On EKS, step pods carry `karpenter.sh/do-not-disrupt` (the `karpenter` marker block), so consolidation never drains a node mid-step. A spot reclaim still can; the workflow fails and needs a re-run.

Nothing persists between runs unless a pipeline step does it. **Not set up on this cluster yet:** the cache bucket below comes from aws-eks-template and doesn't exist here, and `woodpecker-cache` has no credentials outside EKS. The section is kept from the template for when a cache bucket (for example on Wasabi) is added. This repo's assumption is the [S3 cache plugin](https://woodpecker-ci.org/plugins/s3-cache): restore and save steps keyed by branch (`{{branch}}-{{arch}}` by default; the pull request's source branch for PRs). It restores exactly one key with no fallback, so the convention for a cache that should warm pull requests is to read the default branch's key and limit the save step to pushes on that branch with `when`.

The bucket is `6j0-org-worclustershire-woodpecker-cache`, from aws-eks-template's `cluster/woodpecker-cache.tf`; entries not rewritten for 14 days expire. Cache steps reach it as the `woodpecker-cache` ServiceAccount (`serviceaccount.yaml`), which on EKS assumes the matching IRSA role, so no keys go into pipelines:

```yaml
steps:
  - name: restore-cache
    image: quay.io/landre/woodpecker/cache
    settings:
      action: download
      bucket: 6j0-org-worclustershire-woodpecker-cache
      region: us-east-2
      path: node_modules
    backend_options:
      kubernetes:
        serviceAccountName: woodpecker-cache
```

Two caveats. The s3-cache plugin documents only `access_key_id`/`secret_access_key` settings; confirm it falls back to the AWS SDK credential chain (the web identity token IRSA injects) before relying on the role, or use a plugin that does, such as `meltwater/drone-cache`. And any pipeline in this namespace can name the ServiceAccount, so a pull request's pipeline can write to the default branch's key: keep Woodpecker's approval requirement on for pull requests from people who shouldn't be able to poison the cache.

Image builds use the [docker-buildx plugin](https://woodpecker-ci.org/plugins/docker-buildx), which runs its own dockerd and so needs a privileged step pod. Three things make that work here:

- `namespace.yaml` labels this namespace `pod-security.kubernetes.io/enforce: privileged`. Talos enforces `baseline` cluster-wide, which rejects privileged pods.
- The build step declares `privileged: true`, and Woodpecker refuses that unless an admin has given the repo the **Security** trust (repo settings → Project → Trusted). `WOODPECKER_PLUGINS_PRIVILEGED` is deliberately unset: images listed there run privileged in every enabled repo, with no trust check.
- `binfmt.yaml` is a DaemonSet that registers QEMU arm64 emulation on every node (the nodes are all amd64, and the plugin doesn't do it itself), so `platforms: linux/amd64,linux/arm64` works. The registration lasts until the node reboots, and the DaemonSet redoes it when the node comes back.

The 6j0-org app repos (shopping-list, bored, game, glaze-journal, and id) each have a `.woodpecker/build.yaml` that publishes to `registry.gitlab.com/6j0-org/<app>` with the same tags their `.gitlab-ci.yml` did. They log in to the registry with a `6j0-org` GitLab group deploy token (`read_registry` and `write_registry`): its username, `gitlab+deploy-token-17595476`, is inline in each pipeline, and the token is the `registry_password` organization secret, limited to push, tag, and manual events so pull request pipelines can't read it.

## Database

`db-cluster.yaml` is the standard per-app CNPG cluster: three instances, synchronous replication, barman backups to Wasabi, volumes on the one-replica `longhorn-crypto-global-dangerous` class (Postgres replicates on its own), and client-certificate auth (`db-client-cert.yaml`) as the only login for the `woodpecker` role — the DSN in `values.yaml` carries no password. Woodpecker applies its own schema migrations at startup. Logs live in the database (`WOODPECKER_LOG_STORE=database`), so its 1Gi data volume (this repo's default) will need growing with pipeline volume, or old logs purged through the API. Connecting a client: `runbooks/connect-cnpg-database.md`; restoring: `runbooks/restore-cnpg-database.md`.

## Monitoring

The server serves Prometheus metrics on `:9001` (`WOODPECKER_METRICS_SERVER_ADDR` in `values.yaml`), scraped by `apps/woodpecker/vm.yaml`, whose VMRule pages when no agent is connected and warns when steps sit pending for 30 minutes. Both ship with this app (`vm.yaml` is in its `kustomization.yaml`), so there is nothing to enable separately. No dashboard is downloaded; `apps/woodpecker/vm.yaml`'s header explains why. The database is covered by the fleet-wide cnpg-instances scrape.

## Networking

`httproute.yaml` puts the server on the public Gateway: GitLab must reach `/hook` to deliver webhooks, and the UI and API ride along behind Woodpecker's own login. If `apps/coraza` is enabled on `eg-public`, watch for WAF 403s on `/hook` — webhook payloads are JSON bodies the ruleset has not been tuned for here. The agents reach the server in-cluster over gRPC (`woodpecker-server:9000`), never through the Gateway.
