# TODO

## Dead man's switch for alerting

Nothing tells us when alerting itself is broken. Alertmanager delivers to the in-cluster ntfy (apps/ntfy/README.md → "Alerts from Alertmanager"), so if the cluster, Alertmanager, or ntfy goes down, alerts stop silently. Alertmanager's always-firing Watchdog alert exists for this, but `apps/victoria-metrics/helm_secrets.yaml` routes it to a blackhole.

Plan: send Watchdog to GoAlert, and have GoAlert notify ntfy.

- Deploy `apps/goalert` (it's in `apps/` but not in `flux/flux-system/kustomization.yaml`'s `resources`).
- In GoAlert, give a service a heartbeat monitor, and point a Watchdog receiver's webhook at the monitor's heartbeat URL, with a `repeat_interval` shorter than the monitor's timeout. When the heartbeats stop, GoAlert opens an alert.
- Add a GoAlert webhook contact method that publishes to ntfy, so the alert reaches the phone.
- Make sure the watcher doesn't share the cluster's fate. GoAlert running in this cluster goes down with it, and so does an in-cluster ntfy. At least the heartbeat check, and ideally its notification path, should run outside the cluster: a GoAlert elsewhere, or ntfy.sh as the delivery topic. Note that ntfy.sh alone can't be the switch: it only delivers, and in testing it didn't replace scheduled messages that share a sequence ID.
