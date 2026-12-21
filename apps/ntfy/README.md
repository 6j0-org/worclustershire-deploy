# ntfy

[ntfy](https://ntfy.sh) push notifications, served at <https://ntfy.6j0.org>. Anything that can make an HTTP request publishes to a topic, and phones (the ntfy Android and iOS apps), desktops, and the web app subscribe to it. The wildcard `https` listener on `eg-public` and the `*.6j0.org` DNS record already cover the hostname, so `httproute.yaml` is all the routing it needs.

## How it is wired

- HelmForge's community chart (`ocirepo.yaml`). ntfy publishes no official Helm chart; its install docs link this one and say it is not maintained by the ntfy developers. One replica, `Recreate`, with the message cache (`cache.db`) and user database (`auth.db`) as SQLite files on the chart's 2Gi PVC at `/var/cache/ntfy`.
- `values.yaml` sets only overrides: base URL, `deny-all`, `behind-proxy`, metrics on their own `:9090` listener, the web app login flags, and the image tag (pinned ahead of the chart for the v2.38.4 security release).
- `httproute.yaml` replaces the chart's route, which can't disable Envoy's 15s response timeout. That timeout would cut off every subscriber's long-lived stream or WebSocket.
- `vm.yaml` holds the pod scrape and two ntfy-specific alerts: `NtfyInternalErrors`, and `NtfyRateLimited` (see "Rate limits"). The stack's generic rules cover the pod, the deployment, and the PVC. The dashboard downloads in `apps/victoria-metrics/values.yaml`, inside the `ntfy` marker block; rejections by the rate limits show on its "HTTP errors (per second, ntfy code)" panel as codes 429xx.

## Access control

`auth-default-access` is `deny-all`: without credentials, nobody can read or write any topic, except the one anonymous grant below. Accounts are declarative, in `helm_secrets.yaml` (SOPS-encrypted). The chart's `extraManifests` renders them as the `ntfy-auth` Secret, which reaches ntfy as `NTFY_AUTH_USERS`, `NTFY_AUTH_ACCESS`, and `NTFY_AUTH_TOKENS`:

| Account | Access | Use |
| --- | --- | --- |
| `admin` | admin role: reads and writes every topic | Web app and phone apps. |
| `bored` | `write-only` on `bored_*` | [Bored](../bored/values.yaml), through its access token (label `bored`). It has no usable password: it was random and never recorded. |
| `alertmanager` | `write-only` on `alerts` | Alertmanager, through its access token (label `alertmanager`). Token-only, like `bored`; see "Alerts from Alertmanager" below. |
| `everyone` (anonymous) | `read-only` on `bored_*` | The people subscribed to their Bored topics; see "Bored" below. |

Each publishing app gets its own ntfy user, because permissions and rate limits belong to users: a shared token would let either app publish to the other's topics, put both in one rate-limit bucket, and force rotating both at once.

The admin password was generated when the app was added; keep it in the password manager. It isn't in the repo in plaintext. The `bored` token also lives in `apps/bored/helm_secrets.yaml`, and the `alertmanager` token in `apps/victoria-metrics/alertmanager-ntfy.secrets.yaml`, so both can be recovered with sops.

On every start, ntfy reconciles these lists into `auth.db`. It adds new entries, updates changed password hashes and roles, re-creates the access entries, and deletes provisioned users and tokens that are no longer listed. Users created by hand with `ntfy user add` aren't provisioned, so they're left alone. `release.yaml` carries a pod annotation that kustomize rewrites to the hash of `helm_secrets.yaml`, so committing a change to that file rolls the pod and applies it.

### Adding a user or rotating a credential

Edit with sops, never with a plain editor:

```shell
sops apps/ntfy/helm_secrets.yaml
```

Each key is a comma-separated list:

- `NTFY_AUTH_USERS`: `<name>:<bcrypt hash>:<admin|user>`. ntfy requires bcrypt cost 10 or more.
- `NTFY_AUTH_ACCESS`: `<name>:<topic pattern>:<read-write|read-only|write-only|deny>`. Only `user`-role accounts and `everyone` (anonymous) can have entries; `admin` already has full access.
- `NTFY_AUTH_TOKENS`: `<name>:<token>[:<label>]`. A token is `tk_` plus 29 characters.

A new password and its hash, for `NTFY_AUTH_USERS`:

```shell
pw=$(openssl rand -hex 16); echo "password: $pw"; echo "hash: $(printf %s "$pw" | htpasswd -niBC 10 x | cut -d: -f2-)"
```

A new token, for `NTFY_AUTH_TOKENS`:

```shell
echo "tk_$(openssl rand -hex 15 | cut -c1-29)"
```

Commit and push. When Flux reconciles, the pod restarts with the new lists. When you rotate a token, change its other copy in the same commit: `apps/bored/helm_secrets.yaml` for `bored` (bored restarts on its own when its Secret changes), or `apps/victoria-metrics/alertmanager-ntfy.secrets.yaml` for `alertmanager` (Alertmanager reads the token file on every send, so it needs no restart).

## Using it

Publish as admin (or give a script its own user and token, the way `bored` has):

```shell
curl -u "admin:$password" -d "Backup finished" https://ntfy.6j0.org/backups
```

To subscribe on Android, add `https://ntfy.6j0.org` as the default server in the app's settings, add the `admin` user for it, then subscribe to topics. The app uses a WebSocket for instant delivery, so no Firebase is involved.

iOS only gets messages when the app is opened. Instant notifications on iOS need `upstream-base-url: https://ntfy.sh`, which forwards a hash of each topic URL and each message ID to ntfy.sh (to reach Apple's push service). It's left off deliberately, so no data leaves the cluster.

The web app at <https://ntfy.6j0.org> requires a login (`require-login`). It shows notifications while it's open; browser push notifications need web push (below).

## Bored

Bored (`apps/bored`) offers ntfy to people whose phones can't get browser notifications (no Google Play services). Its `NTFY_SERVERS`, in `apps/bored/helm_secrets.yaml`, is `https://ntfy.6j0.org=<bored token>,https://ntfy.sh`. This server is preselected under Profile, "Set up ntfy". ntfy.sh stays on the list so topics people already have there keep working: bored stops publishing to, and stops showing, a topic whose server is taken off the list.

Each person gets a random topic, `bored_` plus 32 characters, and subscribes to it in the ntfy app without an ntfy account. That's why `everyone` can read `bored_*`: as on ntfy.sh, the random topic name is the secret, and the notifications only carry generic text such as "New posts in Discover". Bored publishes through the public URL, because the topic link it shows people is built from the same origin.

ntfy's rate limits can turn away part of bored's hourly round; see "Rate limits".

## Alerts from Alertmanager

Alertmanager (`apps/victoria-metrics`) sends every alert to the `alerts` topic. Only `admin` can read it, so subscribe to it on your phone as admin. The webhook is the ntfy entry in the `default` receiver in `apps/victoria-metrics/helm_secrets.yaml` (edit with sops; it lives there because Alertmanager's receivers list must stay in one file, see that app's README):

```yaml
webhook_configs:
  - url: http://ntfy.ntfy.svc.cluster.local/alerts?template=alertmanager
    send_resolved: true
    max_alerts: 4
    http_config:
      authorization:
        type: Bearer
        credentials_file: /etc/vm/secrets/alertmanager-ntfy/token
```

- It posts to ntfy's Service rather than the public URL, so alerts still arrive when the gateway is what's broken.
- The token is in a file, so it never appears in the Alertmanager config: the operator mounts `alertmanager-ntfy.secrets.yaml` there through `alertmanager.spec.secrets` in that app's `values.yaml`.
- `?template=alertmanager` is ntfy's built-in Alertmanager template. It titles each notification with an emoji and the alert name, and lists every alert in the group with its status, instance, severity, times, summary, description, and source link. Every alert arrives at default priority.
- ntfy rejects a rendered message over 4096 bytes, and Alertmanager would drop that notification. The built-in lists every alert in full, so `max_alerts` caps how many go in one payload. The live alerts render to about 470 to 790 bytes each, so `max_alerts: 4` leaves room for longer descriptions.
- Alertmanager groups alerts by alertname and namespace, so each distinct problem is one notification. The `alertmanager` user has its own rate limit (see "Rate limits"), so only a burst of more than about 60 distinct problems at once would be throttled.
- ntfy runs in this cluster, so if the cluster, ntfy, or Alertmanager is down, nothing arrives and nothing says so. Catching that needs a watcher outside the cluster, such as a dead man's switch fed by the Watchdog alert, which is blackholed today.

## Rate limits

ntfy limits every visitor, logged in or not: per user for requests with a token or password, per IP for anonymous ones. It applies these defaults because it is built to run as a public service like ntfy.sh. Here, where the server is deny-all, they still bound what one IP can do against the public endpoint. The failed-login limit (30, then one a minute per IP, ntfy error 42909) is what stops password and token guessing. ntfy has no per-user exemption that can be declared in this repo (tiers live only in `auth.db`), so loosening a limit loosens it for every visitor.

Bored publishes with one token, so ntfy counts it as one visitor, and its hourly "New posts in Discover" round sends to everyone due at the same moment. Two limits can reject part of a round with HTTP 429:

- **Requests** (ntfy error 42901): a burst of 60, then one every 5 seconds (`visitor-request-limit-burst`, `visitor-request-limit-replenish`). Past about 60 recipients in one round, the rest are rejected.
- **Topic creation** (42911): a burst of 100, then one a minute (`visitor-topic-creation-limit-burst`, `visitor-topic-creation-limit-replenish`). A publish to a topic that isn't in ntfy's memory adds it there. A topic is dropped from memory 6 hours after its last connected subscriber (publishing doesn't count), and every topic is dropped when the pod restarts, so the first round after a restart counts every recipient.

`NtfyRateLimited` (in `vm.yaml`) fires on any 429 from these or ntfy's other limits, except failed logins. It stays firing until 2 hours pass without one, so a round that hits a limit every hour pages once. ntfy's metrics don't say who was rejected, and ntfy logs 429s only at debug level, so check bored's own log:

```shell
kubectl -n bored logs sts/bored --since=2h | grep 'ntfy.6j0.org failed with HTTP 429'
```

No match means another visitor was limited, such as an anonymous subscriber or someone probing the server. To give bored more room, raise the bursts in `values.yaml` under `ntfy.extraConfig`. Every visitor then gets a bigger one-time burst, at the same sustained rate:

```yaml
visitor-request-limit-burst: 1000
visitor-topic-creation-limit-burst: 1000
```

## Not enabled

Each of these is a values change, plus a Secret entry where noted:

- **Attachments.** Set `attachment-cache-dir` (for example `/var/cache/ntfy/attachments`, on the PVC) through `ntfy.extraConfig`, and size the PVC and `ntfy.attachment*Limit` values for it.
- **Web push** (browser notifications with the web app closed). Needs a VAPID key pair: the private key goes in `helm_secrets.yaml`, and `web-push-file` goes on the PVC. See ntfy's config docs.
- **iOS instant notifications.** `upstream-base-url`, see above.
- **UnifiedPush.** App servers publish anonymously, so it needs `everyone:up*:write-only` in `NTFY_AUTH_ACCESS`.
- **E-mail** (outbound notifications, or publishing by e-mail). Needs an SMTP relay; see the chart's `smtp` values.

## Upgrading

Bump `spec.ref.tag` in `ocirepo.yaml`. While `values.yaml` pins `image.tag` ahead of the chart's `appVersion`, drop the pin once the chart catches up. When the running ntfy version changes, bump the dashboard URL tag in `apps/victoria-metrics/values.yaml` to match.
