# local-path-provisioner

[local-path-provisioner](https://github.com/rancher/local-path-provisioner) backs the `local-path` StorageClass: a
directory on the node the pod first runs on. It suits data the app rebuilds when it is lost, such as caches. The class is
not the cluster default; `piraeus-r2-v1` is.

It replaces k3s's built-in `local-storage` addon, which marks `local-path` as a default class and cannot be configured
otherwise. The server runs with `--disable=local-storage` (znix `modules/hosts/junior/configuration.nix`). The provisioner
name (`rancher.io/local-path`) and the node path (`/var/lib/rancher/k3s/storage`) stay the same, so volumes the addon
created keep working.
